#ifndef BOX_OBJC_BRIDGE_H
#define BOX_OBJC_BRIDGE_H
#include <stdint.h>
#include <stddef.h>
#define BOX_OBJC_CLASS_BASE 0x710000000000ULL
#define BOX_OBJC_SEL_BASE   0x710001000000ULL
#define BOX_OBJC_OBJ_BASE   0x710002000000ULL
void *BoxObjCCreate(void);
void BoxObjCDestroy(void *context);
uint64_t BoxObjCClass(const char *name);
uint64_t BoxObjCSelector(const char *name);
const char *BoxObjCSelectorName(uint64_t token);
int BoxObjCDispatch(void *context, uint64_t receiver, uint64_t selector,
                    uint64_t arg, const char *string, uint64_t *result);
int BoxObjCValidObject(void *context, uint64_t token);
int BoxObjCRetain(void *context, uint64_t token);
int BoxObjCRelease(void *context, uint64_t token, int autorelease);
uint64_t BoxObjCPoolPush(void *context);
int BoxObjCPoolPop(void *context, uint64_t token);
int BoxObjCLoadWeak(void *context, uint64_t token, int retained, uint64_t *out);
#endif
