// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// adapted to Seal's BoxV2 layout and classic-mode-only phase 1.
//
//  IDFV.m
//  LiveContainer
//
//  Created by s s on 2026/4/25.
//
@import Foundation;
@import ObjectiveC;

NSUUID* idForVendorUUID = nil;

NSUUID* getIDFV_hook(NSObject* cur, SEL _cmd) {
    return idForVendorUUID;
}

void IDFVHookInit(NSUUID* uuid) {
    if(!uuid) {
        NSLog(@"[Box] IDFV hook not installed: nil UUID");
        return;
    }
    idForVendorUUID = uuid;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class workspaceClass = objc_getClass("LSApplicationWorkspace");
        Method getIDFVOrig = workspaceClass
            ? class_getInstanceMethod(workspaceClass, @selector(deviceIdentifierForVendor)) : NULL;
        if(!getIDFVOrig) {
            NSLog(@"[Box] IDFV hook not installed: LSApplicationWorkspace method not found");
            return;
        }
        method_setImplementation(getIDFVOrig, (IMP)getIDFV_hook);
    });
}
