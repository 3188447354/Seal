// Extracted from LiveContainer/LiveContainerSwiftUI/Models/LCAppInfo.m.
// Original LiveContainer contributors retain copyright. AGPL-3.0.
// See LICENSE and UPSTREAM.md. Accessors copied verbatim, wrapper adapted.
#import "SealLCMetadata.h"

@interface SealLCAppInfoMetadata : NSObject {
    NSDictionary *_infoPlist;
    NSDictionary *_info;
}
- (instancetype)initWithInfoPlist:(NSDictionary *)infoPlist;
- (BOOL)doUseLCBundleId;
@end

@implementation SealLCAppInfoMetadata
- (instancetype)initWithInfoPlist:(NSDictionary *)infoPlist {
    self = [super init];
    if (self) {
        _infoPlist = [infoPlist copy];
        _info = @{};
    }
    return self;
}
- (BOOL)doUseLCBundleId { return NO; }

- (NSMutableArray<NSString *>*)urlSchemes {
    // find all url schemes
    NSMutableArray* urlSchemes = [[NSMutableArray alloc] init];
    int nowSchemeCount = 0;
    if (_infoPlist[@"CFBundleURLTypes"]) {
        NSMutableArray* urlTypes = _infoPlist[@"CFBundleURLTypes"];

        for(int i = 0; i < [urlTypes count]; ++i) {
            NSMutableDictionary* nowUrlType = [urlTypes objectAtIndex:i];
            if (!nowUrlType[@"CFBundleURLSchemes"]){
                continue;
            }
            NSMutableArray *schemes = nowUrlType[@"CFBundleURLSchemes"];
            for(int j = 0; j < [schemes count]; ++j) {
                [urlSchemes insertObject:[schemes objectAtIndex:j] atIndex:nowSchemeCount];
                ++nowSchemeCount;
            }
        }
    }
    
    return urlSchemes;
}

- (NSString*)displayName {
    if (_infoPlist[@"CFBundleDisplayName"]) {
        return _infoPlist[@"CFBundleDisplayName"];
    } else if (_infoPlist[@"CFBundleName"]) {
        return _infoPlist[@"CFBundleName"];
    } else if (_infoPlist[@"CFBundleExecutable"]) {
        return _infoPlist[@"CFBundleExecutable"];
    } else {
        return @"App Corrupted, Please Reinstall This App";
    }
}

- (NSString*)version {
    NSString* version = _infoPlist[@"CFBundleShortVersionString"];
    if (!version) {
        version = _infoPlist[@"CFBundleVersion"];
    }
    if(version) {
        return version;
    } else {
        return @"Unknown";
    }
}

- (NSString*)bundleIdentifier {
    NSString* ans = nil;
    if([self doUseLCBundleId]) {
        ans = _info[@"LCOrignalBundleIdentifier"];
    } else {
        ans = _infoPlist[@"CFBundleIdentifier"];
    }
    if(ans) {
        return ans;
    } else {
        return @"Unknown";
    }
}

#if !__has_feature(objc_arc)
- (void)dealloc {
    [_infoPlist release];
    [super dealloc];
}
#endif
@end

NSDictionary<NSString *, id> *SealLCReadAppMetadata(NSDictionary<NSString *, id> *infoPlist) {
    SealLCAppInfoMetadata *reader = [[SealLCAppInfoMetadata alloc] initWithInfoPlist:infoPlist];
    NSMutableArray *schemes = [reader urlSchemes];
    NSDictionary *result = @{
        @"displayName": [reader displayName],
        @"version": [reader version],
        @"bundleIdentifier": [reader bundleIdentifier],
        @"urlSchemes": schemes
    };
#if !__has_feature(objc_arc)
    [schemes release];
    [reader release];
#endif
    return result;
}
