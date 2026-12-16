// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// adapted to Seal's BoxV2 layout and classic-mode-only phase 1.
#import <Foundation/Foundation.h>
#import "Tweaks.h"
#import <objc/runtime.h>

@implementation NSString(LiveContainer)
- (NSString *)lc_realpath {
    // stringByResolvingSymlinksInPath does not fully resolve symlink, and some apps will crash without /private prefix
    char result[PATH_MAX];
    if(!realpath(self.fileSystemRepresentation, result)) {
        return self;
    }
    return [NSString stringWithUTF8String:result];
}
@end
@implementation NSBundle(LiveContainer)
// Built-in initWith* will strip out the /private prefix, which could crash certain apps
// This initializer replicates +[NSBundle mainBundle] to solve this issue
- (instancetype)initWithPathForMainBundle:(NSString *)path {
    if(!path.length) return nil;
    CFURLRef url = (__bridge CFURLRef)[NSURL fileURLWithPath:path.lc_realpath];
    CFBundleRef cfBundle = CFBundleCreate(NULL, url);
    if(!cfBundle) return nil;
    self = [self initWithPath:path];
    if(!self) {
        CFRelease(cfBundle);
        return nil;
    }
    Ivar cfBundleIvar = class_getInstanceVariable(self.class, "_cfBundle");
    if(cfBundleIvar) {
        id oldCFBundle = object_getIvar(self, cfBundleIvar);
        // object_setIvar does not retain; ownership of the +1 CFBundle
        // transfers to the ivar, and the previous value is released.
        object_setIvar(self, cfBundleIvar, (__bridge id)cfBundle);
        if(oldCFBundle) {
            CFRelease((__bridge CFTypeRef)oldCFBundle);
        }
    } else {
        CFRelease(cfBundle);
    }
    return self;
}
@end
