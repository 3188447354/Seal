#import "BoxObjCBridge.h"
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <string.h>

// Only these system classes and exact, typed message signatures are exposed.
// Strong ownership and autorelease pools live here. Guest sees tokens only.
static const char *classes[]={"NSString","NSNumber","NSMutableArray","NSArray"};
static const char *selectors[]={"stringWithUTF8String:","length","isEqualToString:",
    "numberWithInteger:","numberWithBool:","integerValue","boolValue",
    "array","count","addObject:","objectAtIndex:"};
#define COUNT(a) (sizeof(a)/sizeof((a)[0]))
@interface BoxObjCSlot : NSObject
@property(nonatomic,weak) id weakObject;
@property(nonatomic,strong) id ownedObject;
@property(nonatomic) NSUInteger owned;
@end
@implementation BoxObjCSlot
@end
@interface BoxObjCContext : NSObject
@property(nonatomic,strong) NSMutableArray<BoxObjCSlot *> *objects;
@property(nonatomic,strong) NSMutableArray<NSMutableArray *> *pools;
@property(nonatomic,strong) NSMutableArray<NSNumber *> *poolTokens;
@property(nonatomic) uint64_t nextPool;
@property(nonatomic) NSUInteger pooled;
@end
@implementation BoxObjCContext
@end
void *BoxObjCCreate(void){
    BoxObjCContext *c=[BoxObjCContext new];
    c.objects=[NSMutableArray array];
    c.pools=[NSMutableArray arrayWithObject:[NSMutableArray array]];
    c.poolTokens=[NSMutableArray arrayWithObject:@0];
    return (__bridge_retained void *)c;
}
void BoxObjCDestroy(void *context){
    if(context){BoxObjCContext *c=(__bridge_transfer BoxObjCContext *)context;(void)c;}
}
uint64_t BoxObjCClass(const char *name){
    if(!name)return 0;
    for(size_t i=0;i<COUNT(classes);i++)
        if(!strcmp(name,classes[i])&&objc_lookUpClass(name))return BOX_OBJC_CLASS_BASE+i+1;
    return 0;
}
uint64_t BoxObjCSelector(const char *name){
    if(!name)return 0;
    for(size_t i=0;i<COUNT(selectors);i++)
        if(!strcmp(name,selectors[i])&&sel_registerName(name))return BOX_OBJC_SEL_BASE+i+1;
    return 0;
}
const char *BoxObjCSelectorName(uint64_t token){
    if(token<=BOX_OBJC_SEL_BASE||token-BOX_OBJC_SEL_BASE>COUNT(selectors))return NULL;
    return selectors[token-BOX_OBJC_SEL_BASE-1];
}
static int isClass(uint64_t token){
    return token>BOX_OBJC_CLASS_BASE&&token-BOX_OBJC_CLASS_BASE<=COUNT(classes);
}
static BoxObjCSlot *slot(BoxObjCContext *c,uint64_t token){
    if(token<=BOX_OBJC_OBJ_BASE||token-BOX_OBJC_OBJ_BASE>c.objects.count)return nil;
    return c.objects[(NSUInteger)(token-BOX_OBJC_OBJ_BASE-1)];
}
static id object(BoxObjCContext *c,uint64_t token){
    return slot(c,token).weakObject;
}
static int autoreleased(BoxObjCContext *c,id obj){
    if(c.pooled>=4096)return 0;
    [c.pools.lastObject addObject:obj];c.pooled++;return 1;
}
static int keep(BoxObjCContext *c,id obj,uint64_t *result){
    if(!obj){*result=0;return 1;}
    NSUInteger i=0;
    for(;i<c.objects.count;i++)if(c.objects[i].weakObject==obj)break;
    if(i==c.objects.count){
        if(i>=512)return 0;
        BoxObjCSlot *s=[BoxObjCSlot new];s.weakObject=obj;[c.objects addObject:s];
    }
    if(!autoreleased(c,obj))return 0;
    *result=BOX_OBJC_OBJ_BASE+i+1;return 1;
}
int BoxObjCValidObject(void *context,uint64_t token){
    BoxObjCContext *c=(__bridge BoxObjCContext *)context;
    return !token||isClass(token)||object(c,token)!=nil;
}
int BoxObjCRetain(void *context,uint64_t token){
    if(!token||isClass(token))return 1;
    BoxObjCContext *c=(__bridge BoxObjCContext *)context;
    BoxObjCSlot *s=slot(c,token);id obj=s.weakObject;
    if(!obj||s.owned>=4096)return 0;
    s.ownedObject=obj;s.owned++;return 1;
}
int BoxObjCRelease(void *context,uint64_t token,int autorelease){
    if(!token||isClass(token))return 1;
    BoxObjCContext *c=(__bridge BoxObjCContext *)context;
    BoxObjCSlot *s=slot(c,token);
    if(!s||!s.owned||!s.ownedObject)return 0;
    if(autorelease&&!autoreleased(c,s.ownedObject))return 0;
    s.owned--;
    if(!s.owned)s.ownedObject=nil;
    return 1;
}
uint64_t BoxObjCPoolPush(void *context){
    BoxObjCContext *c=(__bridge BoxObjCContext *)context;
    if(!c||c.pools.count>=64||c.nextPool>=4096)return 0;
    uint64_t token=0x710003000000ULL+(++c.nextPool);
    [c.pools addObject:[NSMutableArray array]];[c.poolTokens addObject:@(token)];
    return token;
}
int BoxObjCPoolPop(void *context,uint64_t token){
    BoxObjCContext *c=(__bridge BoxObjCContext *)context;
    if(c.pools.count<2||c.poolTokens.lastObject.unsignedLongLongValue!=token)return 0;
    c.pooled-=c.pools.lastObject.count;
    [c.pools removeLastObject];[c.poolTokens removeLastObject];return 1;
}
int BoxObjCLoadWeak(void *context,uint64_t token,int retained,uint64_t *out){
    BoxObjCContext *c=(__bridge BoxObjCContext *)context;
    *out=0;
    if(!token||isClass(token)){*out=token;return 1;}
    BoxObjCSlot *s=slot(c,token);
    if(!s)return 0;
    id obj=s.weakObject;
    if(!obj)return 1;
    if(retained){
        if(!BoxObjCRetain(context,token))return 0;
    }else if(!autoreleased(c,obj))return 0;
    *out=token;return 1;
}
int BoxObjCDispatch(void *context,uint64_t receiver,uint64_t selector,
                    uint64_t arg,const char *string,uint64_t *result){
    BoxObjCContext *c=(__bridge BoxObjCContext *)context;
    const char *name=BoxObjCSelectorName(selector);
    if(!name||!result||!c)return 0;
    *result=0;
    if(!receiver)return 1; // Objective-C integer/object return for nil.
    @autoreleasepool {
        @try {
            if(receiver>BOX_OBJC_CLASS_BASE&&receiver-BOX_OBJC_CLASS_BASE<=COUNT(classes)){
                switch(receiver-BOX_OBJC_CLASS_BASE){
                    case 1:
                        if(!strcmp(name,"stringWithUTF8String:")&&string)
                            return keep(c,[NSString stringWithUTF8String:string],result);
                        break;
                    case 2:
                        if(!strcmp(name,"numberWithInteger:"))
                            return keep(c,[NSNumber numberWithInteger:(NSInteger)arg],result);
                        if(!strcmp(name,"numberWithBool:"))
                            return keep(c,[NSNumber numberWithBool:(BOOL)(arg!=0)],result);
                        break;
                    case 3:
                        if(!strcmp(name,"array"))return keep(c,[NSMutableArray array],result);
                        break;
                    case 4:
                        if(!strcmp(name,"array"))return keep(c,[NSArray array],result);
                        break;
                }
                return 0;
            }
            id obj=object(c,receiver);
            if(!obj)return 0;
            if([obj isKindOfClass:NSString.class]){
                if(!strcmp(name,"length")){*result=[(NSString *)obj length];return 1;}
                if(!strcmp(name,"isEqualToString:")){
                    id other=object(c,arg);
                    if(![other isKindOfClass:NSString.class])return 0;
                    *result=[(NSString *)obj isEqualToString:other];return 1;
                }
            }else if([obj isKindOfClass:NSNumber.class]){
                if(!strcmp(name,"integerValue")){*result=(uint64_t)[(NSNumber *)obj integerValue];return 1;}
                if(!strcmp(name,"boolValue")){*result=[(NSNumber *)obj boolValue];return 1;}
            }else if([obj isKindOfClass:NSArray.class]){
                NSArray *array=obj;
                if(!strcmp(name,"count")){*result=array.count;return 1;}
                if(!strcmp(name,"objectAtIndex:")&&arg<array.count)
                    return keep(c,array[(NSUInteger)arg],result);
                if(!strcmp(name,"addObject:")&&[obj isKindOfClass:NSMutableArray.class]&&array.count<256){
                    id item=object(c,arg);
                    if(![item isKindOfClass:NSString.class]&&![item isKindOfClass:NSNumber.class])return 0;
                    [(NSMutableArray *)obj addObject:item];return 1;
                }
            }
        }@catch(NSException *exception){(void)exception;return 0;}
    }
    return 0;
}
