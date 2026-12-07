#include "BoxInterpreter.h"
#include "BoxObjCBridge.h"
#include <unicorn/unicorn.h>
#include <unicorn/arm64.h>
#include <mach-o/loader.h>
#include <mach/machine.h>
#include <mach/vm_prot.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <stdarg.h>
#include <time.h>

#define MAX_IMAGES 32
#define MAX_SEGS 64
#define MAX_MEMORY (128ULL*1024*1024)
#define MAX_LINKEDIT (16U*1024*1024)
#define MAX_FIXUPS 262144U
#define MAX_INIT_SECTIONS 32U
#define MAX_INIT_CALLS 128U
#define MAX_HEAP_BLOCKS 4096U
#define HEAP 0x700003000000ULL
#define HEAP_SIZE (8ULL*1024*1024)
#define MAX_ALLOC (1024ULL*1024)
#define STACK 0x700000000000ULL
#define STACK_SIZE (1024ULL*1024)
#define STOP 0x700001000000ULL
#define BRIDGE 0x700002000000ULL
#define MAX_BRIDGE_BYTES (1024U*1024)
#define MAX_BRIDGE_CALLS 4096
#define IMAGE_BASE 0x100000000ULL
#define IMAGE_STRIDE 0x20000000ULL

typedef struct {
    uint64_t preferredAddress, size;
    unsigned width;
} InitSection;
typedef struct {
    uint64_t address, size;
    unsigned live;
} HeapBlock;
typedef struct {
    struct segment_command_64 seg[MAX_SEGS];
    size_t nseg;
    uint64_t preferred, base, entry;
    uint32_t fixoff, fixsize, exportoff, exportsize;
    struct dyld_info_command legacy;
    unsigned hasLegacy;
    InitSection initializers[MAX_INIT_SECTIONS];
    size_t initializerCount;
    unsigned initState;
    unsigned char *exports;
    const BoxImageInput *input;
    int fd;
} Image;
typedef struct {
    uc_engine *uc;
    Image *images;
    size_t count, page;
    uint64_t mapped, exportBytes;
    char *error;
    size_t cap;
    int failed, interrupted;
    unsigned bridgeCalls, fixups;
    uint64_t bridgeBytes, deadline, argv, envp;
    unsigned initCalls;
    HeapBlock heap[MAX_HEAP_BLOCKS];
    size_t heapCount;
    uint64_t heapUsed;
    void *objc;
    struct { uint64_t address, token; } weakSlots[1024];
    size_t weakCount;
} VM;
static int fail(VM *v, const char *fmt, ...) {
    va_list a; va_start(a,fmt); vsnprintf(v->error,v->cap,fmt,a); va_end(a);
    v->failed=1; return 0;
}
static int ok(VM *v, uc_err e, const char *what) {
    return e==UC_ERR_OK || fail(v,"%s: %s",what,uc_strerror(e));
}
#define U(x) if (!ok(v,(x),#x)) return 0
static int range(uint64_t off,uint64_t len,uint64_t size) { return off<=size && len<=size-off; }
static int read_image(Image *im, void *buf,size_t n,uint64_t off) {
    if (!range(off,n,im->input->sliceSize)) return 0;
    unsigned char *p=buf; off+=im->input->sliceOffset;
    while(n) { ssize_t r=pread(im->fd,p,n,(off_t)off);
        if(r<=0)return 0; n-=(size_t)r; p+=r; off+=(uint64_t)r; }
    return 1;
}
static uint32_t u32(const void *p) { uint32_t x; memcpy(&x,p,4); return x; }
static uint64_t u64(const void *p) { uint64_t x; memcpy(&x,p,8); return x; }
static int64_t signext(uint64_t x,unsigned bits) {
    uint64_t mask=(1ULL<<bits)-1, sign=1ULL<<(bits-1);
    x &= mask; return (int64_t)(x^sign)-(int64_t)sign;
}
static int leb(const unsigned char **p,const unsigned char *end,uint64_t *out) {
    uint64_t n=0;
    for(unsigned shift=0;shift<64;shift+=7) {
        if(*p>=end)return 0;
        unsigned b=*(*p)++;
        if(shift==63 && (b&0x7e))return 0;
        n|=(uint64_t)(b&127)<<shift;
        if(!(b&128)){*out=n;return 1;}
    } return 0;
}
static int segment_address(Image *im,uint64_t addr,uint64_t len,uint64_t *out) {
    if(addr<im->preferred)return 0;
    for(size_t i=0;i<im->nseg;i++){
        struct segment_command_64 *s=&im->seg[i];
        if(!strncmp(s->segname,"__PAGEZERO",16))continue;
        if(addr>=s->vmaddr && range(addr-s->vmaddr,len,s->vmsize)){
            *out=im->base+(addr-im->preferred);return 1;
        }
    }return 0;
}
static int parse(VM *v,Image *im,size_t index) {
    struct stat st; struct mach_header_64 h;
    im->fd=open(im->input->path,O_RDONLY|O_NOFOLLOW);
    if(im->fd<0||fstat(im->fd,&st)||!S_ISREG(st.st_mode)||st.st_size<0||
       !range(im->input->sliceOffset,im->input->sliceSize,(uint64_t)st.st_size)||
       !read_image(im,&h,sizeof h,0))return fail(v,"Unreadable image %zu",index);
    if(h.magic!=MH_MAGIC_64||h.cputype!=CPU_TYPE_ARM64||
       ((uint32_t)h.cpusubtype&0x00ffffffU)>1||h.filetype!=(index?MH_DYLIB:MH_EXECUTE)||
       h.sizeofcmds>8*1024*1024||h.ncmds>h.sizeofcmds/8||
       !range(sizeof h,h.sizeofcmds,im->input->sliceSize))
        return fail(v,"Unsupported image header %zu",index);
    unsigned char *cmds=malloc(h.sizeofcmds?h.sizeofcmds:1);
    if(!cmds)return fail(v,"Command allocation failed");
    int success=0; size_t pos=0,deps=0; unsigned mainCount=0,headers=0;
    uint64_t entryoff=0;
#define PFAIL(...) do{fail(v,__VA_ARGS__);goto done;}while(0)
    if(!read_image(im,cmds,h.sizeofcmds,sizeof h))PFAIL("Truncated commands");
    for(uint32_t i=0;i<h.ncmds;i++){
        if(!range(pos,8,h.sizeofcmds))PFAIL("Invalid command");
        const unsigned char *p=cmds+pos; uint32_t cmd=u32(p),size=u32(p+4);
        if(size<8||size%4||!range(pos,size,h.sizeofcmds))PFAIL("Invalid command length");
        if(cmd==LC_SEGMENT_64){
            if(size<sizeof(struct segment_command_64)||im->nseg==MAX_SEGS)PFAIL("Too many or invalid segments");
            struct segment_command_64 *s=&im->seg[im->nseg++]; memcpy(s,p,sizeof *s);
            if(s->nsects>(size-sizeof *s)/sizeof(struct section_64)||
               s->filesize>s->vmsize||!range(s->fileoff,s->filesize,im->input->sliceSize)||
               s->vmaddr>UINT64_MAX-s->vmsize)PFAIL("Invalid segment range");
            if(s->fileoff==0&&s->filesize>=sizeof h&&!strncmp(s->segname,"__TEXT",16)){
                im->preferred=s->vmaddr;headers++;
            }
            for(uint32_t k=0;k<s->nsects;k++){
                struct section_64 sec; memcpy(&sec,p+sizeof *s+k*sizeof sec,sizeof sec);
                uint32_t type=sec.flags&SECTION_TYPE;
                if(type==S_MOD_TERM_FUNC_POINTERS||
                   (type>=S_THREAD_LOCAL_REGULAR&&type<=S_THREAD_LOCAL_INIT_FUNCTION_POINTERS))
                    PFAIL("Guest termination functions or TLS require a runtime bridge");
                if(type==S_MOD_INIT_FUNC_POINTERS||type==0x16 /* S_INIT_FUNC_OFFSETS */){
                    unsigned width=type==S_MOD_INIT_FUNC_POINTERS?8:4;
                    if(sec.size%width||sec.size/width>MAX_INIT_CALLS||sec.addr%width||
                       sec.addr<s->vmaddr||!range(sec.addr-s->vmaddr,sec.size,s->filesize)||
                       (s->initprot&VM_PROT_EXECUTE)||!(s->initprot&VM_PROT_READ)||
                       im->initializerCount==MAX_INIT_SECTIONS)
                        PFAIL("Invalid initialization section");
                    im->initializers[im->initializerCount++]=(InitSection){sec.addr,sec.size,width};
                }
                if(!strncmp(sec.sectname,"__swift5_",9))
                    PFAIL("Swift metadata registration not implemented");
                if(!strncmp(sec.sectname,"__objc_",7)&&
                   strncmp(sec.sectname,"__objc_selrefs",16)&&
                   strncmp(sec.sectname,"__objc_classrefs",16)&&
                   strncmp(sec.sectname,"__objc_methname",16)&&
                   strncmp(sec.sectname,"__objc_classname",16)&&
                   strncmp(sec.sectname,"__objc_methtype",16)&&
                   strncmp(sec.sectname,"__objc_imageinfo",16))
                    PFAIL("Guest Objective-C class/category metadata unsupported");
                if(!strncmp(sec.sectname,"__cfstring",16))
                    PFAIL("Guest constant NSString objects unsupported");
            }
        }else if(cmd==LC_MAIN){
            struct entry_point_command m;
            if(size<sizeof m||index)PFAIL("Invalid LC_MAIN");
            memcpy(&m,p,sizeof m);entryoff=m.entryoff;mainCount++;
            if(m.stacksize>STACK_SIZE)PFAIL("Stack exceeds limit");
        }else if(cmd==LC_LOAD_DYLIB||cmd==LC_LOAD_WEAK_DYLIB){deps++;
        }else if(cmd==LC_REEXPORT_DYLIB||cmd==LC_LOAD_UPWARD_DYLIB||cmd==LC_LAZY_LOAD_DYLIB||
                 cmd==LC_THREAD||cmd==LC_UNIXTHREAD||cmd==LC_ROUTINES_64){
            PFAIL("Unsupported dependency or entry mode");
        }else if(cmd==LC_DYLD_CHAINED_FIXUPS||cmd==LC_DYLD_EXPORTS_TRIE){
            if(size<16)PFAIL("Invalid linkedit command");
            uint32_t a=u32(p+8),b=u32(p+12);
            if(b>MAX_LINKEDIT||!range(a,b,im->input->sliceSize))PFAIL("Invalid linkedit range");
            if(cmd==LC_DYLD_CHAINED_FIXUPS){if(im->fixsize)PFAIL("Duplicate fixups");im->fixoff=a;im->fixsize=b;}
            else{if(im->exportsize)PFAIL("Duplicate exports");im->exportoff=a;im->exportsize=b;}
        }else if(cmd==LC_DYLD_INFO||cmd==LC_DYLD_INFO_ONLY){
            struct dyld_info_command d;
            if(size<sizeof d)PFAIL("Invalid legacy dyld info");
            memcpy(&d,p,sizeof d);
            if(im->hasLegacy)PFAIL("Duplicate dyld info");
            im->hasLegacy=1;im->legacy=d;
            uint32_t spans[][2]={{d.rebase_off,d.rebase_size},{d.bind_off,d.bind_size},
                                 {d.weak_bind_off,d.weak_bind_size},{d.lazy_bind_off,d.lazy_bind_size}};
            for(size_t k=0;k<4;k++){
                if(spans[k][1]>MAX_LINKEDIT||!range(spans[k][0],spans[k][1],im->input->sliceSize))
                    PFAIL("Invalid dyld opcode range");
            }
            if(d.weak_bind_size)PFAIL("Legacy weak coalescing not yet supported");
            if(d.export_size){
                if(im->exportsize||d.export_size>MAX_LINKEDIT||
                   !range(d.export_off,d.export_size,im->input->sliceSize))PFAIL("Invalid legacy exports");
                im->exportoff=d.export_off;im->exportsize=d.export_size;
            }
        }else if(cmd==LC_ENCRYPTION_INFO||cmd==LC_ENCRYPTION_INFO_64){
            if(size<20||u32(p+16))PFAIL("Encrypted or invalid image");
        }
        pos+=size;
    }
    if(pos!=h.sizeofcmds||headers!=1||deps!=im->input->dependencyCount||
       mainCount!=(index?0U:1U))PFAIL("Incomplete image or dependency list");
    if(im->fixsize&&(im->legacy.rebase_size||im->legacy.bind_size||im->legacy.lazy_bind_size))
        PFAIL("Conflicting legacy and chained fixups");
    im->base=IMAGE_BASE+index*IMAGE_STRIDE;
    if(!index&&im->base!=im->preferred&&!(h.flags&MH_PIE))PFAIL("Non-PIE main image requires preferred address");
    // If the executable was linked at a fixed preferred base, its relative
    // addresses remain correct at this guest base after chained rebases.
    unsigned found=0;
    for(size_t k=0;k<im->nseg;k++){
        struct segment_command_64 *s=&im->seg[k];
        if(!strncmp(s->segname,"__PAGEZERO",16)){if(s->filesize)PFAIL("Invalid PAGEZERO");continue;}
        if(!s->vmsize)continue;
        if(s->vmaddr<im->preferred||s->vmaddr-im->preferred>=IMAGE_STRIDE||
           s->vmsize>IMAGE_STRIDE-(s->vmaddr-im->preferred))PFAIL("Image address span too large");
        if(!index&&(s->initprot&VM_PROT_EXECUTE)&&entryoff>=s->fileoff&&entryoff-s->fileoff<s->filesize){
            im->entry=im->base+(s->vmaddr-im->preferred)+(entryoff-s->fileoff);found++;
        }
    }
    if(!index&&(found!=1||im->entry%4))PFAIL("Invalid executable entry");
    if(im->exportsize){
        if(im->exportsize>32ULL*1024*1024-v->exportBytes)PFAIL("Export trie memory budget exceeded");
        v->exportBytes+=im->exportsize;
        im->exports=malloc(im->exportsize);
        if(!im->exports||!read_image(im,im->exports,im->exportsize,im->exportoff))PFAIL("Unreadable export trie");
    }
    success=1;
done: free(cmds);return success;
#undef PFAIL
}
static int map_image(VM *v,Image *im){
    unsigned char chunk[16384];
    for(size_t k=0;k<im->nseg;k++){
        struct segment_command_64 *s=&im->seg[k];
        if(!s->vmsize||!strncmp(s->segname,"__PAGEZERO",16))continue;
        uint64_t a=im->base+s->vmaddr-im->preferred;
        uint64_t n=(s->vmsize+v->page-1)&~((uint64_t)v->page-1);
        if(a%v->page||n>MAX_MEMORY-v->mapped||n>im->base+IMAGE_STRIDE-a||
           (s->initprot&~7)||((s->initprot&VM_PROT_WRITE)&&(s->initprot&VM_PROT_EXECUTE)))
            return fail(v,"Invalid guest segment permissions or memory budget");
        U(uc_mem_map(v->uc,a,n,UC_PROT_READ|UC_PROT_WRITE));
        v->mapped+=n;
        for(uint64_t copied=0;copied<s->filesize;){
            size_t len=(size_t)(s->filesize-copied>sizeof chunk?sizeof chunk:s->filesize-copied);
            if(!read_image(im,chunk,len,s->fileoff+copied))return fail(v,"Segment read failed");
            U(uc_mem_write(v->uc,a+copied,chunk,len));copied+=len;
        }
    }return 1;
}
static int protect_image(VM *v,Image *im){
    for(size_t k=0;k<im->nseg;k++){
        struct segment_command_64 *s=&im->seg[k];
        if(!s->vmsize||!strncmp(s->segname,"__PAGEZERO",16))continue;
        uint32_t p=0;if(s->initprot&VM_PROT_READ)p|=UC_PROT_READ;
        if(s->initprot&VM_PROT_WRITE)p|=UC_PROT_WRITE;
        if(s->initprot&VM_PROT_EXECUTE)p|=UC_PROT_EXEC;
        U(uc_mem_protect(v->uc,im->base+s->vmaddr-im->preferred,
                         (s->vmsize+v->page-1)&~((uint64_t)v->page-1),p));
    }return 1;
}
static int lookup_export(Image *im,const char *name,uint64_t *out){
    if(!im->exports)return 0;
    const unsigned char *base=im->exports,*end=base+im->exportsize;
    uint64_t offset=0;size_t left=strlen(name);
    for(unsigned depth=0;depth<256;depth++){
        if(offset>=im->exportsize)return 0;
        const unsigned char *p=base+offset;uint64_t terminal;
        if(!leb(&p,end,&terminal)||terminal>(uint64_t)(end-p))return 0;
        const unsigned char *children=p+terminal;
        if(!left&&terminal){
            uint64_t flags,value;
            if(!leb(&p,children,&flags)||flags&~4ULL||!leb(&p,children,&value)||
               value>UINT64_MAX-im->preferred)return 0;
            return segment_address(im,im->preferred+value,1,out);
        }
        p=children;if(p==end)return 0;unsigned count=*p++;int found=0;
        for(unsigned i=0;i<count;i++){
            const unsigned char *z=memchr(p,0,(size_t)(end-p));
            if(!z)return 0;size_t n=(size_t)(z-p);const unsigned char *edge=p;p=z+1;
            uint64_t child;if(!leb(&p,end,&child))return 0;
            if(n&&n<=left&&!memcmp(edge,name,n)){offset=child;name+=n;left-=n;found=1;break;}
        }if(!found)return 0;
    }return 0;
}
static const char *bridgeNames[]={"_strlen","_memcpy","_memmove","_memset","_memcmp",
    "_malloc","_calloc","_free","_realloc","_malloc_size",
    "_objc_getClass","_objc_lookUpClass","_sel_registerName","_sel_getUid","_objc_msgSend",
    "_objc_retain","_objc_release","_objc_retainAutoreleasedReturnValue",
    "_objc_autoreleaseReturnValue","_objc_autorelease","_objc_claimAutoreleasedReturnValue",
    "_objc_msgSend$stringWithUTF8String:","_objc_msgSend$length","_objc_msgSend$isEqualToString:",
    "_objc_msgSend$numberWithInteger:","_objc_msgSend$numberWithBool:","_objc_msgSend$integerValue",
    "_objc_msgSend$boolValue","_objc_msgSend$array","_objc_msgSend$count",
    "_objc_msgSend$addObject:","_objc_msgSend$objectAtIndex:",
    "_objc_autoreleasePoolPush","_objc_autoreleasePoolPop","_objc_storeStrong",
    "_objc_initWeak","_objc_storeWeak","_objc_loadWeak","_objc_loadWeakRetained",
    "_objc_destroyWeak","_objc_copyWeak","_objc_moveWeak",
    "_objc_retainAutorelease","_objc_retainAutoreleaseReturnValue",
    "_objc_unsafeClaimAutoreleasedReturnValue"};
#define BRIDGE_COUNT (sizeof bridgeNames/sizeof bridgeNames[0])
static int resolve(VM *v,Image *im,int64_t ordinal,const char *name,int weak,uint64_t *out){
    if(ordinal==0){if(lookup_export(im,name,out))return 1;}
    else if(ordinal==-1){if(lookup_export(&v->images[0],name,out))return 1;}
    else if(ordinal>0&&(uint64_t)ordinal<=im->input->dependencyCount){
        int32_t target=im->input->dependencies[ordinal-1];
        if(target>=0&&(size_t)target<v->count){
            if(lookup_export(&v->images[target],name,out))return 1;
        }else if(target==-1||target==-3){
            size_t first=target==-1?0:10,last=target==-1?10:BRIDGE_COUNT;
            for(size_t i=first;i<last;i++)if(!strcmp(name,bridgeNames[i])){
                *out=BRIDGE+4*i;return 1;
            }
            if(target==-3&&!strncmp(name,"_OBJC_CLASS_$_",14)){
                uint64_t token=BoxObjCClass(name+14);
                if(token){*out=token;return 1;}
            }
        }else if(target==-2&&weak){*out=0;return 1;}
    }else return fail(v,"Unsupported library ordinal %lld",(long long)ordinal);
    if(weak){*out=0;return 1;}
    return fail(v,"Unresolved guest symbol %.160s",name);
}
static int fix_chain(VM *v,Image *im,const unsigned char *data,size_t len,
                     uint32_t imports,uint32_t symbols,uint32_t count,uint32_t format,
                     uint16_t ptrformat,uint64_t addr,uint64_t end){
    uint32_t stride=format==1?4:format==2?8:format==3?16:0;
    if(!stride||!range(imports,(uint64_t)count*stride,len)||symbols>len)
        return fail(v,"Invalid chained import table");
    for(size_t steps=0;steps<65536;steps++){
        if(++v->fixups>MAX_FIXUPS)return fail(v,"Global fixup budget exceeded");
        if(addr>end||end-addr<8)return fail(v,"Fixup outside segment page");
        uint64_t raw=0,value=0;
        U(uc_mem_read(v->uc,addr,&raw,8));
        uint64_t next=(raw>>51)&0xfff;
        if(raw>>63){
            uint32_t index=(uint32_t)(raw&0xffffff);
            if(index>=count||((raw>>32)&0x7ffff))return fail(v,"Invalid chained bind");
            const unsigned char *item=data+imports+(size_t)index*stride;
            int64_t ordinal,addend=0;uint64_t nameoff;int weak;
            if(format==3){
                uint64_t info=u64(item);ordinal=signext(info&0xffff,16);weak=(info>>16)&1;
                if((info>>17)&0x7fff)return fail(v,"Invalid import reserved bits");
                nameoff=info>>32;addend=(int64_t)u64(item+8);
            }else{
                uint32_t info=u32(item);ordinal=signext(info&255,8);weak=(info>>8)&1;nameoff=info>>9;
                if(format==2)addend=(int32_t)u32(item+4);
            }
            if(nameoff>=len-symbols)return fail(v,"Invalid symbol offset");
            const char *name=(const char *)data+symbols+nameoff;
            if(!memchr(name,0,len-symbols-nameoff))return fail(v,"Unterminated symbol");
            if(!resolve(v,im,ordinal,name,weak,&value))return 0;
            int64_t small=signext((raw>>24)&255,8),combined;
            if(__builtin_add_overflow(addend,small,&combined))return fail(v,"Bind addend overflow");
            if(value){
                if(combined>=0){if((uint64_t)combined>UINT64_MAX-value)return fail(v,"Bind overflow");value+=(uint64_t)combined;}
                else {uint64_t mag=0-(uint64_t)combined;if(mag>value)return fail(v,"Bind underflow");value-=mag;}
            }
        }else{
            if((raw>>36)&0x7fff)return fail(v,"Tagged or reserved rebase pointer unsupported");
            uint64_t target=raw&0xfffffffffULL;
            if(ptrformat==6){if(target>UINT64_MAX-im->preferred)return fail(v,"Rebase overflow");target+=im->preferred;}
            if(!segment_address(im,target,1,&value))return fail(v,"Rebase target outside guest image");
        }
        U(uc_mem_write(v->uc,addr,&value,8));
        if(!next)return 1;
        if(next<2)return fail(v,"Overlapping chained pointers");
        addr+=next*4;
    }return fail(v,"Chained fixup budget exhausted");
}
// Interpret dyld's classic pointer rebase and bind bytecode against guest
// addresses. No host address is accepted and no native code is executed.
static int sleb(const unsigned char **p,const unsigned char *end,int64_t *out){
    uint64_t n=0;
    for(unsigned shift=0;shift<64;shift+=7){
        if(*p>=end)return 0;
        unsigned b=*(*p)++;
        if(shift==63 && (b!=0 && b!=127))return 0;
        n|=(uint64_t)(b&127)<<shift;
        if(!(b&128)){
            if(shift+7<64&&(b&64))n|=UINT64_MAX<<(shift+7);
            *out=(int64_t)n;return 1;
        }
    }return 0;
}
static int advance(VM *v,uint64_t *offset,uint64_t delta){
    if(delta>UINT64_MAX-*offset)return fail(v,"Dyld offset overflow");
    *offset+=delta;return 1;
}
static int classic_pointer(VM *v,Image *im,size_t seg,uint64_t offset,
                           int type,int binding,int64_t ordinal,const char *name,
                           int weak,int64_t addend){
    if(++v->fixups>MAX_FIXUPS)return fail(v,"Global fixup budget exceeded");
    if(type!=1||seg>=im->nseg)return fail(v,"Unsupported dyld pointer type/segment");
    struct segment_command_64 *s=&im->seg[seg];
    if(s->vmaddr<im->preferred||!s->vmsize||(s->initprot&VM_PROT_EXECUTE)||
       !strncmp(s->segname,"__PAGEZERO",16)||!range(offset,8,s->filesize))
        return fail(v,"Dyld pointer outside guest data");
    uint64_t addr=im->base+(s->vmaddr-im->preferred)+offset,value=0;
    if(binding){
        if(!name)return fail(v,"Missing dyld bind symbol");
        if(!resolve(v,im,ordinal,name,weak,&value))return 0;
        if(value){
            if(addend>=0){if((uint64_t)addend>UINT64_MAX-value)return fail(v,"Bind overflow");value+=(uint64_t)addend;}
            else{uint64_t mag=0-(uint64_t)addend;if(mag>value)return fail(v,"Bind underflow");value-=mag;}
        }
    }else{
        uint64_t target=0;
        U(uc_mem_read(v->uc,addr,&target,8));
        if(!segment_address(im,target,1,&value))return fail(v,"Legacy rebase outside image");
    }
    U(uc_mem_write(v->uc,addr,&value,8));return 1;
}
static int classic_stream(VM *v,Image *im,uint32_t off,uint32_t len,int binding,int lazy){
    if(!len)return 1;
    unsigned char *buf=malloc(len);
    if(!buf)return fail(v,"Dyld stream allocation failed");
    int result=0;
    if(!read_image(im,buf,len,off)){fail(v,"Unreadable dyld stream");goto done;}
    const unsigned char *p=buf,*end=buf+len;
    size_t seg=SIZE_MAX;uint64_t offset=0;
    int type=lazy?1:0,weak=0,terminated=0,entryBound=0;
    int64_t ordinal=0,addend=0;const char *name=NULL;
    unsigned ops=0;
#define CFAIL(...) do{fail(v,__VA_ARGS__);goto done;}while(0)
#define GET(x) do{if(!leb(&p,end,&(x)))CFAIL("Malformed dyld ULEB");}while(0)
#define ADV(x) do{if(!advance(v,&offset,(x)))goto done;}while(0)
    while(p<end){
        if(++ops>MAX_FIXUPS)CFAIL("Dyld opcode budget exceeded");
        unsigned byte=*p++,op=byte&0xf0,imm=byte&15;
        uint64_t n=0,skip=0;
        if(op==0){
            if(imm)CFAIL("Invalid dyld DONE");
            terminated=1;
            if(!lazy){
                while(p<end)if(*p++)CFAIL("Trailing dyld opcodes");
                break;
            }
            if(!entryBound){
                while(p<end)if(*p++)CFAIL("Empty lazy bind record");
                break;
            }
            seg=SIZE_MAX;offset=0;type=1;weak=0;ordinal=0;addend=0;name=NULL;entryBound=0;
            continue;
        }
        terminated=0;
        if(!binding){
            switch(op){
                case 0x10:type=imm;continue;
                case 0x20:seg=imm;GET(offset);continue;
                case 0x30:GET(n);ADV(n);continue;
                case 0x40:ADV((uint64_t)imm*8);continue;
                case 0x50:n=imm;break;
                case 0x60:GET(n);break;
                case 0x70:n=1;GET(skip);break;
                case 0x80:GET(n);GET(skip);break;
                default:CFAIL("Unsupported rebase opcode 0x%x",op);
            }
        }else{
            switch(op){
                case 0x10:ordinal=imm;continue;
                case 0x20:GET(n);if(n>INT64_MAX)CFAIL("Invalid dylib ordinal");ordinal=(int64_t)n;continue;
                case 0x30:ordinal=imm?signext(imm,4):0;continue;
                case 0x40:{
                    if(imm&~1U)CFAIL("Unsupported symbol flags");
                    const unsigned char *z=memchr(p,0,(size_t)(end-p));
                    if(!z||z==p)CFAIL("Invalid bind symbol");
                    weak=imm&1;name=(const char *)p;p=z+1;continue;
                }
                case 0x50:type=imm;continue;
                case 0x60:if(!sleb(&p,end,&addend))CFAIL("Malformed dyld SLEB");continue;
                case 0x70:seg=imm;GET(offset);continue;
                case 0x80:GET(n);ADV(n);continue;
                case 0x90:n=1;break;
                case 0xa0:n=1;GET(skip);break;
                case 0xb0:n=1;skip=(uint64_t)imm*8;break;
                case 0xc0:GET(n);GET(skip);break;
                default:CFAIL("Unsupported bind opcode 0x%x",op);
            }
        }
        if(n>MAX_FIXUPS-v->fixups||skip>UINT64_MAX-8)CFAIL("Dyld pointer budget exceeded");
        for(uint64_t k=0;k<n;k++){
            if(!classic_pointer(v,im,seg,offset,type,binding,ordinal,name,weak,addend))goto done;
            ADV(8+skip);entryBound=1;
        }
    }
    if(!terminated)CFAIL("Unterminated dyld stream");
    result=1;
done:free(buf);return result;
#undef ADV
#undef GET
#undef CFAIL
}
static int classic_link(VM *v,Image *im){
    struct dyld_info_command *d=&im->legacy;
    return classic_stream(v,im,d->rebase_off,d->rebase_size,0,0)&&
           classic_stream(v,im,d->bind_off,d->bind_size,1,0)&&
           classic_stream(v,im,d->lazy_bind_off,d->lazy_bind_size,1,1);
}
static int link_image(VM *v,Image *im){
    if(!im->fixsize)return classic_link(v,im);
    size_t len=im->fixsize;unsigned char *d=malloc(len);
    if(!d)return fail(v,"Fixup allocation failed");
    int result=0;
#define LFAIL(...) do{fail(v,__VA_ARGS__);goto done;}while(0)
    if(len<28||!read_image(im,d,len,im->fixoff)||u32(d)!=0||u32(d+24)!=0)
        LFAIL("Unsupported chained fixup header or compressed symbols");
    uint32_t starts=u32(d+4),imports=u32(d+8),symbols=u32(d+12),count=u32(d+16),format=u32(d+20);
    if(!range(starts,4,len))LFAIL("Missing chained starts");
    uint32_t segcount=u32(d+starts);
    if(segcount>im->nseg||!range((uint64_t)starts+4,(uint64_t)segcount*4,len))LFAIL("Invalid chained segments");
    for(uint32_t s=0;s<segcount;s++){
        uint32_t off=u32(d+starts+4+s*4);
        if(!off)continue;
        uint64_t pos=(uint64_t)starts+off;
        if(!range(pos,22,len))LFAIL("Invalid chained segment");
        const unsigned char *p=d+pos;
        uint32_t sz=u32(p);uint16_t pg,fmt,pages;memcpy(&pg,p+4,2);memcpy(&fmt,p+6,2);memcpy(&pages,p+20,2);
        uint64_t segOff=u64(p+8);
        struct segment_command_64 *seg=&im->seg[s];
        if(sz<22||!range(pos,sz,len)||pages>(sz-22)/2||(pg!=4096&&pg!=16384)||(fmt!=2&&fmt!=6)||
           seg->vmaddr<im->preferred||segOff!=seg->vmaddr-im->preferred||
           (seg->initprot&VM_PROT_EXECUTE)||!seg->vmsize||
           (uint64_t)pages*pg>seg->vmsize+pg-1)LFAIL("Unsupported chained pointer format or segment");
        for(uint16_t page=0;page<pages;page++){
            uint16_t start;memcpy(&start,p+22+page*2,2);
            if(start==0xffff)continue;
            uint64_t pageoff=(uint64_t)page*pg;
            if(pageoff>=seg->filesize)LFAIL("Invalid chained page");
            uint64_t a=im->base+segOff+pageoff;
            uint64_t extent=seg->filesize-pageoff<pg?seg->filesize-pageoff:pg;
            size_t entries=(sz-22)/2,overflow=start&0x7fff;
            int multi=(start&0x8000)!=0,last=!multi;
            do{
                if(multi){
                    if(overflow<pages||overflow>=entries)LFAIL("Invalid overflow chain index");
                    uint16_t next;memcpy(&next,p+22+overflow*2,2);overflow++;
                    start=next&0x7fff;last=(next&0x8000)!=0;
                }
                if(start>=pg||start%4||!range(start,8,extent))LFAIL("Invalid chained page start");
                if(!fix_chain(v,im,d,len,imports,symbols,count,format,fmt,a+start,a+extent))goto done;
            }while(!last);
        }
    }
    result=1;
done:free(d);return result;
#undef LFAIL
}
static HeapBlock *heap_find(VM *v,uint64_t address){
    for(size_t i=0;i<v->heapCount;i++)if(v->heap[i].live&&v->heap[i].address==address)return &v->heap[i];
    return NULL;
}
static int guest_access(VM *v,uint64_t addr,size_t n,int write){
    if(addr>=HEAP&&addr-HEAP<HEAP_SIZE){
        for(size_t i=0;i<v->heapCount;i++){
            HeapBlock *b=&v->heap[i];
            if(b->live&&addr>=b->address&&range(addr-b->address,n,b->size))return 1;
        }
        return fail(v,"Heap access outside live allocation");
    }
    if(range(addr>=STACK?addr-STACK:UINT64_MAX,n,STACK_SIZE))return 1;
    for(size_t i=0;i<v->count;i++){
        Image *im=&v->images[i];
        for(size_t k=0;k<im->nseg;k++){
            struct segment_command_64 *s=&im->seg[k];
            if(!s->vmsize||s->vmaddr<im->preferred)continue;
            uint64_t a=im->base+s->vmaddr-im->preferred;
            if(addr>=a&&range(addr-a,n,s->vmsize)&&
               (s->initprot&(write?VM_PROT_WRITE:VM_PROT_READ)))return 1;
        }
    }return fail(v,"System bridge invalid guest buffer");
}
static int zero_guest(VM *v,uint64_t a,uint64_t n){
    unsigned char zero[4096]={0};
    for(uint64_t i=0;i<n;){
        size_t len=(size_t)(n-i>sizeof zero?sizeof zero:n-i);
        U(uc_mem_write(v->uc,a+i,zero,len));i+=len;
    }return 1;
}
static int heap_alloc(VM *v,uint64_t n,int clear,uint64_t *out){
    *out=0;if(n>MAX_ALLOC)return 1;
    n=(n?n:1);n=(n+15)&~15ULL;
    HeapBlock *block=NULL;
    for(size_t i=0;i<v->heapCount;i++){
        HeapBlock *b=&v->heap[i];
        if(!b->live&&b->size>=n&&(!block||b->size<block->size))block=b;
    }
    if(!block){
        if(v->heapCount==MAX_HEAP_BLOCKS||n>HEAP_SIZE-v->heapUsed)return 1;
        block=&v->heap[v->heapCount++];
        *block=(HeapBlock){HEAP+v->heapUsed,n,0};v->heapUsed+=n;
    }
    if(clear&&!zero_guest(v,block->address,block->size))return 0;
    block->live=1;*out=block->address;return 1;
}
static int heap_bridge(VM *v,unsigned id,uint64_t a,uint64_t b,uint64_t *out){
    *out=0;
    if(id==5)return heap_alloc(v,a,0,out);
    if(id==6){
        if(b&&a>MAX_ALLOC/b)return 1;
        return heap_alloc(v,a*b,1,out);
    }
    if(id==7){
        if(!a)return 1;
        HeapBlock *block=heap_find(v,a);
        if(!block)return fail(v,"Invalid guest free");
        if(!zero_guest(v,block->address,block->size))return 0;
        block->live=0;return 1;
    }
    if(id==9){
        HeapBlock *block=heap_find(v,a);
        *out=block?block->size:0;return 1;
    }
    if(id!=8)return fail(v,"Unknown allocation bridge");
    if(!a)return heap_alloc(v,b,0,out);
    HeapBlock *old=heap_find(v,a);
    if(!old)return fail(v,"Invalid guest realloc");
    if(!b)return heap_bridge(v,7,a,0,out);
    if(b<=old->size){*out=a;return 1;}
    if(!heap_alloc(v,b,0,out)||!*out)return !v->failed;
    unsigned char chunk[4096];
    for(uint64_t i=0;i<old->size;){
        size_t len=(size_t)(old->size-i>sizeof chunk?sizeof chunk:old->size-i);
        U(uc_mem_read(v->uc,old->address+i,chunk,len));
        U(uc_mem_write(v->uc,*out+i,chunk,len));i+=len;
    }
    if(!zero_guest(v,old->address,old->size))return 0;
    old->live=0;return 1;
}
static void interrupt(uc_engine *uc,uint32_t number,void *context){
    (void)number;VM *v=context;v->interrupted=1;uc_emu_stop(uc);
}
static int guest_string(VM *v,uint64_t addr,char *buf,size_t cap){
    if(!addr)return fail(v,"Null Guest string");
    for(size_t i=0;i<cap;i++){
        if(addr>UINT64_MAX-i||++v->bridgeBytes>4*MAX_BRIDGE_BYTES||
           !guest_access(v,addr+i,1,0))return fail(v,"Invalid Guest string buffer");
        U(uc_mem_read(v->uc,addr+i,buf+i,1));
        if(!buf[i])return 1;
    }
    return fail(v,"Guest string exceeds bridge limit");
}
static int objc_slot_access(VM *v,uint64_t address){
    if(!address||(address&7))return fail(v,"Invalid Objective-C storage address");
    return guest_access(v,address,8,1)&&guest_access(v,address,8,0);
}
static size_t weak_find(VM *v,uint64_t address){
    for(size_t i=0;i<v->weakCount;i++)if(v->weakSlots[i].address==address)return i;
    return SIZE_MAX;
}
static int weak_create(VM *v,uint64_t address,uint64_t token){
    if(!objc_slot_access(v,address)||weak_find(v,address)!=SIZE_MAX||
       v->weakCount==1024||!BoxObjCValidObject(v->objc,token))
        return fail(v,"Invalid weak initialization");
    U(uc_mem_write(v->uc,address,&token,8));
    v->weakSlots[v->weakCount].address=address;
    v->weakSlots[v->weakCount++].token=token;return 1;
}
static int weak_remove(VM *v,uint64_t address){
    size_t i=weak_find(v,address);uint64_t zero=0;
    if(i==SIZE_MAX||!objc_slot_access(v,address))return fail(v,"Invalid weak destruction");
    U(uc_mem_write(v->uc,address,&zero,8));
    v->weakSlots[i]=v->weakSlots[--v->weakCount];return 1;
}
static int arc_bridge(VM *v,const char *name,uint64_t a,uint64_t b,uint64_t *out){
    *out=0;
    if(!strcmp(name,"_objc_autoreleasePoolPush")){
        *out=BoxObjCPoolPush(v->objc);
        if(!*out)return fail(v,"Autorelease pool limit exceeded");
        return 1;
    }
    if(!strcmp(name,"_objc_autoreleasePoolPop")){
        if(!BoxObjCPoolPop(v->objc,a))return fail(v,"Invalid autorelease pool");
        return 1;
    }
    if(!strcmp(name,"_objc_storeStrong")){
        uint64_t old=0;
        if(!objc_slot_access(v,a)||weak_find(v,a)!=SIZE_MAX)return fail(v,"Invalid strong storage");
        U(uc_mem_read(v->uc,a,&old,8));
        if(old==b)return BoxObjCValidObject(v->objc,b)||fail(v,"Invalid strong object");
        if(!BoxObjCRetain(v->objc,b)||!BoxObjCRelease(v->objc,old,0))
            return fail(v,"Invalid strong ownership");
        U(uc_mem_write(v->uc,a,&b,8));return 1;
    }
    if(!strcmp(name,"_objc_retainAutorelease")||!strcmp(name,"_objc_retainAutoreleaseReturnValue")){
        if(!BoxObjCRetain(v->objc,a)||!BoxObjCRelease(v->objc,a,1))return fail(v,"Invalid retain/autorelease");
        *out=a;return 1;
    }
    if(!strcmp(name,"_objc_unsafeClaimAutoreleasedReturnValue")){
        if(!BoxObjCValidObject(v->objc,a))return fail(v,"Invalid autoreleased value");
        *out=a;return 1;
    }
    if(!strcmp(name,"_objc_initWeak")){
        if(!weak_create(v,a,b))return 0;
        *out=b;return 1;
    }
    if(!strcmp(name,"_objc_copyWeak")||!strcmp(name,"_objc_moveWeak")){
        size_t i=weak_find(v,b);uint64_t token=0;
        if(i==SIZE_MAX||!objc_slot_access(v,b)||!BoxObjCLoadWeak(v->objc,v->weakSlots[i].token,0,&token))
            return fail(v,"Invalid weak source");
        if(!weak_create(v,a,token))return 0;
        return strcmp(name,"_objc_moveWeak")?1:weak_remove(v,b);
    }
    if(!strcmp(name,"_objc_destroyWeak"))return weak_remove(v,a);
    size_t i=weak_find(v,a);
    if(i==SIZE_MAX||!objc_slot_access(v,a))return fail(v,"Invalid weak storage");
    if(!strcmp(name,"_objc_storeWeak")){
        if(!BoxObjCValidObject(v->objc,b))return fail(v,"Invalid weak object");
        U(uc_mem_write(v->uc,a,&b,8));v->weakSlots[i].token=b;*out=b;return 1;
    }
    if(!strcmp(name,"_objc_loadWeak")||!strcmp(name,"_objc_loadWeakRetained")){
        if(!BoxObjCLoadWeak(v->objc,v->weakSlots[i].token,!strcmp(name,"_objc_loadWeakRetained"),out))
            return fail(v,"Invalid weak object");
        if(!*out){uint64_t zero=0;U(uc_mem_write(v->uc,a,&zero,8));v->weakSlots[i].token=0;}
        return 1;
    }
    return fail(v,"Unknown ARC entry");
}
static int objc_bridge(VM *v,unsigned id,uint64_t a,uint64_t b,uint64_t n,uint64_t *out){
    char str[4096];*out=0;
    if(id<=13){
        if(!guest_string(v,a,str,sizeof str))return 0;
        *out=id<=11?BoxObjCClass(str):BoxObjCSelector(str);
        return 1;
    }
    if(id>=15&&id<=20){
        int ok=0;
        if(id==16||id==18||id==19)ok=BoxObjCRelease(v->objc,a,id!=16);
        else ok=BoxObjCRetain(v->objc,a);
        if(!ok)return fail(v,"Invalid Objective-C ownership operation");
        *out=id==16?0:a;return 1;
    }
    if(id>=21&&strncmp(bridgeNames[id],"_objc_msgSend$",14))
        return arc_bridge(v,bridgeNames[id],a,b,out);
    uint64_t sel=b;
    if(id>=21){
        const char *stub=bridgeNames[id]+strlen("_objc_msgSend$");
        sel=BoxObjCSelector(stub);
        // x2 already holds the first explicit Objective-C argument.
    }else if(!BoxObjCSelectorName(sel)){
        if(!guest_string(v,b,str,sizeof str))return 0;
        sel=BoxObjCSelector(str);
    }
    const char *name=BoxObjCSelectorName(sel);
    if(!name)return fail(v,"Unsupported Objective-C selector");
    const char *input=NULL;
    if(a&&!strcmp(name,"stringWithUTF8String:")){
        if(!guest_string(v,n,str,sizeof str))return 0;
        input=str;
    }
    if(!BoxObjCDispatch(v->objc,a,sel,n,input,out))
        return fail(v,"Unsupported Objective-C receiver/message: %.120s",name);
    return 1;
}
static void bridge_call(uc_engine *uc,uint64_t address,uint32_t size,void *context){
    (void)size;VM *v=context;uint64_t a=0,b=0,n=0,result=0;
    unsigned id=(unsigned)((address-BRIDGE)/4);
#define B(x) if(!ok(v,(x),#x))goto stop
    if(address<BRIDGE||address>=BRIDGE+BRIDGE_COUNT*4||address%4||++v->bridgeCalls>MAX_BRIDGE_CALLS){
        fail(v,"Invalid or excessive bridge calls");goto stop;
    }
    B(uc_reg_read(uc,UC_ARM64_REG_X0,&a));B(uc_reg_read(uc,UC_ARM64_REG_X1,&b));B(uc_reg_read(uc,UC_ARM64_REG_X2,&n));
    if(id>=10){
        if(!objc_bridge(v,id,a,b,n,&result))goto stop;
    }else if(id>=5){
        if(!heap_bridge(v,id,a,b,&result))goto stop;
    }else if(id==0){
        for(n=0;n<MAX_BRIDGE_BYTES;n++){
            unsigned char ch;
            if(++v->bridgeBytes>4*MAX_BRIDGE_BYTES||a>UINT64_MAX-n||!guest_access(v,a+n,1,0)){fail(v,"strlen budget or address exceeded");goto stop;}
            B(uc_mem_read(uc,a+n,&ch,1));if(!ch)break;
        }if(n==MAX_BRIDGE_BYTES){fail(v,"Unterminated guest string");goto stop;}result=n;
    }else{
        if(n>MAX_BRIDGE_BYTES||n>4*MAX_BRIDGE_BYTES-v->bridgeBytes){fail(v,"Bridge byte budget exceeded");goto stop;}
        v->bridgeBytes+=n;
        result=a;
        if(n){
            if(id==3){
                if(!guest_access(v,a,(size_t)n,1))goto stop;
                unsigned char chunk[4096];memset(chunk,(int)b,sizeof chunk);
                for(uint64_t i=0;i<n;){size_t len=(size_t)(n-i>sizeof chunk?sizeof chunk:n-i);B(uc_mem_write(uc,a+i,chunk,len));i+=len;}
            }else{
                if(!guest_access(v,a,(size_t)n,id!=4)||!guest_access(v,b,(size_t)n,0))goto stop;
                unsigned char *buf=malloc((size_t)n),*other=id==4?malloc((size_t)n):NULL;
                if(!buf||(id==4&&!other)){free(buf);free(other);fail(v,"Bridge allocation failed");goto stop;}
                int success=ok(v,uc_mem_read(uc,b,buf,(size_t)n),"guest source read");
                if(success&&id==4){success=ok(v,uc_mem_read(uc,a,other,(size_t)n),"guest compare read");if(success)result=(uint32_t)memcmp(other,buf,(size_t)n);}
                else if(success)success=ok(v,uc_mem_write(uc,a,buf,(size_t)n),"guest destination write");
                free(other);free(buf);if(!success)goto stop;
            }
        }else if(id==4)result=0;
    }
    B(uc_reg_write(uc,UC_ARM64_REG_X0,&result));
    // The next guest instruction is a real ARM64 RET, not a host function pointer.
    return;
stop:uc_emu_stop(uc);
#undef B
}
static uint64_t monotonic_us(void){
    struct timespec t;
    if(clock_gettime(CLOCK_MONOTONIC,&t))return 0;
    return (uint64_t)t.tv_sec*1000000+(uint64_t)t.tv_nsec/1000;
}
static int executable_address(Image *im,uint64_t address){
    for(size_t i=0;i<im->nseg;i++){
        struct segment_command_64 *s=&im->seg[i];
        if(!(s->initprot&VM_PROT_EXECUTE)||s->vmaddr<im->preferred)continue;
        uint64_t base=im->base+s->vmaddr-im->preferred;
        if(address>=base&&range(address-base,4,s->filesize)&&!(address&3))return 1;
    }return 0;
}
static int run_entry(VM *v,uint64_t entry,uint64_t instructions,uint64_t *value){
    uint64_t now=monotonic_us();
    if(!now||now>=v->deadline)return fail(v,"Guest time budget exhausted");
    uint64_t sp=STACK+STACK_SIZE-256,lr=STOP,argc=1,zero=0;
    U(uc_reg_write(v->uc,UC_ARM64_REG_SP,&sp));
    U(uc_reg_write(v->uc,UC_ARM64_REG_X30,&lr));
    U(uc_reg_write(v->uc,UC_ARM64_REG_X0,&argc));
    U(uc_reg_write(v->uc,UC_ARM64_REG_X1,&v->argv));
    U(uc_reg_write(v->uc,UC_ARM64_REG_X2,&v->envp));
    U(uc_reg_write(v->uc,UC_ARM64_REG_X3,&v->envp));
    U(uc_reg_write(v->uc,UC_ARM64_REG_X4,&zero));
    uc_err e=uc_emu_start(v->uc,entry,STOP,v->deadline-now,(size_t)instructions);
    if(v->failed)return 0;
    if(v->interrupted)return fail(v,"Guest syscall/interrupt unsupported");
    if(!ok(v,e,"Guest execution"))return 0;
    uint64_t pc=0;U(uc_reg_read(v->uc,UC_ARM64_REG_PC,&pc));
    if(pc!=STOP)return fail(v,"Guest instruction/time budget exhausted");
    if(value){U(uc_reg_read(v->uc,UC_ARM64_REG_X0,value));}
    return 1;
}
static int initialize_image(VM *v,size_t index){
    Image *im=&v->images[index];
    if(im->initState==2)return 1;
    // Reject cycles rather than make unsupported initializer ordering claims.
    if(im->initState==1)return fail(v,"Cyclic guest initialization dependency");
    im->initState=1;
    for(size_t i=0;i<im->input->dependencyCount;i++){
        int32_t dep=im->input->dependencies[i];
        if(dep>=0){
            if((size_t)dep>=v->count)return fail(v,"Invalid initialization dependency");
            if(!initialize_image(v,(size_t)dep))return 0;
        }
    }
    for(size_t i=0;i<im->initializerCount;i++){
        InitSection *s=&im->initializers[i];uint64_t section=0;
        if(!s->size)continue;
        if(!segment_address(im,s->preferredAddress,s->size,&section))return fail(v,"Initializer section outside image");
        for(uint64_t offset=0;offset<s->size;offset+=s->width){
            uint64_t target=0;
            if(++v->initCalls>MAX_INIT_CALLS)return fail(v,"Guest initializer budget exceeded");
            if(s->width==8){U(uc_mem_read(v->uc,section+offset,&target,8));}
            else{
                uint32_t relative=0;U(uc_mem_read(v->uc,section+offset,&relative,4));
                target=im->base+relative;
            }
            if(!executable_address(im,target))return fail(v,"Initializer target outside guest text");
            if(!run_entry(v,target,100000,NULL))return 0;
        }
    }
    im->initState=2;return 1;
}
static int execute(VM *v,uint64_t *value){
    U(uc_open(UC_ARCH_ARM64,UC_MODE_ARM,&v->uc));
    U(uc_query(v->uc,UC_QUERY_PAGE_SIZE,&v->page));
    if(!v->page||(v->page&(v->page-1)))return fail(v,"Invalid emulator page size");
    for(size_t i=0;i<v->count;i++)if(!parse(v,&v->images[i],i)||!map_image(v,&v->images[i]))return 0;
    for(size_t i=0;i<v->count;i++)if(!link_image(v,&v->images[i])||!protect_image(v,&v->images[i]))return 0;
    U(uc_mem_map(v->uc,STACK,STACK_SIZE,UC_PROT_READ|UC_PROT_WRITE));
    U(uc_mem_map(v->uc,HEAP,HEAP_SIZE,UC_PROT_READ|UC_PROT_WRITE));
    U(uc_mem_map(v->uc,BRIDGE,v->page,UC_PROT_READ|UC_PROT_WRITE));
    uint32_t ret=0xd65f03c0;
    for(size_t i=0;i<BRIDGE_COUNT;i++){U(uc_mem_write(v->uc,BRIDGE+4*i,&ret,4));}
    U(uc_mem_protect(v->uc,BRIDGE,v->page,UC_PROT_READ|UC_PROT_EXEC));
    uc_hook ih=0,bh=0;
    U(uc_hook_add(v->uc,&ih,UC_HOOK_INTR,(void *)interrupt,v,1,0));
    U(uc_hook_add(v->uc,&bh,UC_HOOK_CODE,(void *)bridge_call,v,BRIDGE,BRIDGE+BRIDGE_COUNT*4-1));
    // Build a guest-only argc/argv/environment. Never expose the extension's
    // environment, paths, account state or signing credentials.
    uint64_t name=STACK+STACK_SIZE-64,argv[2]={name,0},zero=0;
    const char guestName[]="Guest";
    v->argv=STACK+STACK_SIZE-128;v->envp=STACK+STACK_SIZE-96;
    U(uc_mem_write(v->uc,name,guestName,sizeof guestName));
    U(uc_mem_write(v->uc,v->argv,argv,sizeof argv));
    U(uc_mem_write(v->uc,v->envp,&zero,sizeof zero));
    uint64_t now=monotonic_us();
    if(!now)return fail(v,"Unable to establish guest deadline");
    v->deadline=now+1000000;
    if(!initialize_image(v,0))return 0;
    for(size_t i=1;i<v->count;i++)if(v->images[i].initState!=2)return fail(v,"Unreachable guest image");
    return run_entry(v,v->images[0].entry,2000000,value);
}
int BoxInterpretImages(const BoxImageInput *images,size_t count,uint64_t *value,char *error,size_t cap){
    if(!error||!cap||!value)return -1;
    if(!images||!count||count>MAX_IMAGES){snprintf(error,cap,"Invalid image list");return -1;}
    VM v={.count=count,.error=error,.cap=cap};
    v.images=calloc(count,sizeof(Image));
    if(!v.images){fail(&v,"Image allocation failed");return -1;}
    for(size_t i=0;i<count;i++){
        v.images[i].fd=-1;v.images[i].input=&images[i];
        if(!images[i].path||images[i].dependencyCount>4096||
           (images[i].dependencyCount&&!images[i].dependencies)){
            free(v.images);snprintf(error,cap,"Invalid image input");return -1;
        }
    }
    v.objc=BoxObjCCreate();
    int success=v.objc?execute(&v,value):fail(&v,"Objective-C context allocation failed");
    if(v.uc)uc_close(v.uc);
    BoxObjCDestroy(v.objc);
    for(size_t i=0;i<count;i++){if(v.images[i].fd>=0)close(v.images[i].fd);free(v.images[i].exports);}
    free(v.images);
    if(success)error[0]=0;
    return success?0:-1;
}
