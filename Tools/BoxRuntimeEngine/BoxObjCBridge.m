#import "BoxObjCBridge.h"
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <string.h>

// Only these system classes and exact, typed message signatures are exposed.
// Objects remain owned by this execution's ARC context, never by Guest memory.
static const char *classes[]={"NSString","NSNumber","NSMutableArray","NSArray"};
static const char *selectors[]={"stringWithUTF8String:","length","isEqualToString:",
    "numberWithInteger:","numberWithBool:","integerValue","boolValue",
    "array","count","addObject:","objectAtIndex:"};
#define COUNT(a) (sizeof(a)/sizeof((a)[0]))
@interface BoxObjCContext : NSObject
@property(nonatomic,strong) NSMutableArray *objects;
@end
@implementation BoxObjCContext
@end
void *BoxObjCCreate(void){
    BoxObjCContext *c=[BoxObjCContext new];c.objects=[NSMutableArray array];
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
static id object(BoxObjCContext *c,uint64_t token){
    if(token<=BOX_OBJC_OBJ_BASE||token-BOX_OBJC_OBJ_BASE>c.objects.count)return nil;
    return c.objects[(NSUInteger)(token-BOX_OBJC_OBJ_BASE-1)];
}
static int keep(BoxObjCContext *c,id obj,uint64_t *result){
    if(!obj){*result=0;return 1;}
    NSUInteger i=[c.objects indexOfObjectIdenticalTo:obj];
    if(i!=NSNotFound){*result=BOX_OBJC_OBJ_BASE+i+1;return 1;}
    if(c.objects.count>=512)return 0;
    [c.objects addObject:obj];*result=BOX_OBJC_OBJ_BASE+c.objects.count;return 1;
}
int BoxObjCValidObject(void *context,uint64_t token){
    BoxObjCContext *c=(__bridge BoxObjCContext *)context;
    return !token||(token>BOX_OBJC_CLASS_BASE&&token-BOX_OBJC_CLASS_BASE<=COUNT(classes))||object(c,token)!=nil;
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
