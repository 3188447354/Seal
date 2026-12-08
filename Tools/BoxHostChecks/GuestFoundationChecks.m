#import <Foundation/Foundation.h>
#import "BoxEarlyMain.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 4);
        char error[512] = {0};
        assert(BoxInstallGuestFoundation(argv[1], argv[2], "org.seal.box.fixture", error, sizeof(error)) == 0);
        assert([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"org.seal.box.fixture"]);
        CFBundleRef explicitBundle = BoxCopyGuestCFBundle();
        assert(explicitBundle != NULL);
        assert(CFEqual(CFBundleGetIdentifier(explicitBundle), CFSTR("org.seal.box.fixture")));
        CFURLRef resource = CFBundleCopyResourceURL(explicitBundle, CFSTR("box-identity"), CFSTR("txt"), NULL);
        assert(resource != NULL);
        NSString *resourceText = [NSString stringWithContentsOfURL:(__bridge NSURL *)resource
            encoding:NSUTF8StringEncoding error:nil];
        assert([resourceText isEqualToString:@"guest-resource"]);
        CFRelease(resource);
        CFRelease(explicitBundle);
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        if (strcmp(argv[3], "write") == 0) {
            [defaults registerDefaults:@{@"transient": @7}];
            assert([defaults integerForKey:@"transient"] == 7);
            assert([[defaults persistentDomainNames] isEqualToArray:@[@"org.seal.box.fixture"]]);
            assert([[defaults volatileDomainNames] isEqualToArray:@[NSRegistrationDomain]]);
            assert([defaults volatileDomainForName:NSRegistrationDomain][@"transient"] != nil);
            [defaults removeVolatileDomainForName:NSRegistrationDomain];
            assert([defaults objectForKey:@"transient"] == nil);
            [defaults registerDefaults:@{@"transient": @7}];

            NSMutableArray *volatileValues = [NSMutableArray arrayWithObject:@"initial"];
            [defaults setVolatileDomain:@{@"replacement": volatileValues} forName:NSRegistrationDomain];
            [volatileValues addObject:@"mutation"];
            assert([defaults objectForKey:@"transient"] == nil);
            assert([[defaults arrayForKey:@"replacement"] isEqualToArray:@[@"initial"]]);
            BOOL rejected = NO;
            @try {
                [defaults setVolatileDomain:@{@"leak": @1} forName:@"unsupported.fixture"];
            } @catch (NSException *exception) {
                rejected = [exception.name isEqualToString:NSInvalidArgumentException];
            }
            assert(rejected);
            assert([defaults objectForKey:@"leak"] == nil);
            BOOL suiteRejected = NO;
            @try {
                [defaults addSuiteNamed:@"org.seal.box.unsupported-suite"];
            } @catch (NSException *exception) {
                suiteRejected = [exception.name isEqualToString:NSInvalidArgumentException];
            }
            assert(suiteRejected);
            [defaults removeSuiteNamed:@"org.seal.box.unsupported-suite"];
            assert(![defaults objectIsForcedForKey:@"counter"]);
            assert(![defaults objectIsForcedForKey:@"counter" inDomain:@"org.seal.box.fixture"]);
            assert([[defaults persistentDomainNames] isEqualToArray:@[@"org.seal.box.fixture"]]);
            [defaults registerDefaults:@{@"transient": @7}];
            [defaults setInteger:42 forKey:@"counter"];
            assert(BoxCopyGuestPreference(CFSTR("transient")) == NULL);
            assert(BoxSetGuestPreference(CFSTR("cf-value"), CFSTR("shared")));
            assert([[defaults stringForKey:@"cf-value"] isEqualToString:@"shared"]);
            CFPropertyListRef cfValue = BoxCopyGuestPreference(CFSTR("cf-value"));
            assert(cfValue && CFEqual(cfValue, CFSTR("shared")));
            CFRelease(cfValue);
            assert(BoxSetGuestPreference(CFSTR("cf-deleted"), CFSTR("remove")));
            assert(BoxSetGuestPreference(CFSTR("cf-deleted"), NULL));
            assert(BoxCopyGuestPreference(CFSTR("cf-deleted")) == NULL);
            assert(BoxSetGuestPreferences((__bridge CFDictionaryRef)@{@"batch": @42, @"discard": @1},
                (__bridge CFArrayRef)@[@"discard"]));
            assert([defaults integerForKey:@"batch"] == 42);
            assert([defaults objectForKey:@"discard"] == nil);
            assert(!BoxSetGuestPreferences((__bridge CFDictionaryRef)@{@"batch": @99},
                (__bridge CFArrayRef)@[@1]));
            assert([defaults integerForKey:@"batch"] == 42);
            [defaults setObject:@"persisted" forKey:@"text"];
            [defaults setObject:@"delete" forKey:@"removed"];
            [defaults removeObjectForKey:@"removed"];
            NSMutableArray *nested = [NSMutableArray arrayWithObject:@"original"];
            NSMutableDictionary *domain = [[defaults persistentDomainForName:@"org.seal.box.fixture"] mutableCopy];
            domain[@"nested"] = nested;
            [defaults setPersistentDomain:domain forName:@"org.seal.box.fixture"];
            assert([defaults synchronize]);
            [nested addObject:@"caller mutation"];
            assert([[defaults arrayForKey:@"nested"] isEqualToArray:@[@"original"]]);
            NSMutableArray *registered = [NSMutableArray arrayWithObject:@"volatile"];
            [defaults registerDefaults:@{@"registeredNested": registered}];
            [registered addObject:@"caller mutation"];
            assert([[defaults arrayForKey:@"registeredNested"] isEqualToArray:@[@"volatile"]]);
            // Force an actual filesystem write failure without changing the
            // saved domain. Restore the folder and verify a subsequent commit.
            NSString *preferences = [[NSString stringWithUTF8String:argv[2]]
                stringByAppendingPathComponent:@"Library/Preferences"];
            NSString *backup = [preferences stringByAppendingString:@".test-backup"];
            NSFileManager *fm = NSFileManager.defaultManager;
            assert([fm moveItemAtPath:preferences toPath:backup error:nil]);
            assert([fm createFileAtPath:preferences contents:[NSData data] attributes:nil]);
            assert(!BoxSetGuestPreferences((__bridge CFDictionaryRef)@{@"batch": @99},
                (__bridge CFArrayRef)@[@"cf-value"]));
            assert([defaults integerForKey:@"batch"] == 42);
            assert(!BoxSetGuestPreference(CFSTR("cf-value"), CFSTR("failed")));
            assert([[defaults stringForKey:@"cf-value"] isEqualToString:@"shared"]);
            [defaults setInteger:99 forKey:@"counter"];
            assert(![defaults synchronize]);
            assert([defaults integerForKey:@"counter"] == 42);
            assert([fm removeItemAtPath:preferences error:nil]);
            assert([fm moveItemAtPath:backup toPath:preferences error:nil]);
            [defaults setInteger:42 forKey:@"counter"];
            assert([defaults synchronize]);
        } else if (strcmp(argv[3], "migrate") == 0) {
            assert([defaults integerForKey:@"legacyCounter"] == 9);
            [defaults removeObjectForKey:@"legacyCounter"];
            assert([defaults synchronize]);
        } else if (strcmp(argv[3], "migrated") == 0) {
            assert([defaults objectForKey:@"legacyCounter"] == nil);
        } else if (strcmp(argv[3], "existing") == 0) {
            assert([defaults integerForKey:@"existingCounter"] == 12);
            assert([defaults objectForKey:@"legacyCounter"] == nil);
        } else if (strcmp(argv[3], "read") == 0) {
            assert([defaults integerForKey:@"batch"] == 42);
            assert([defaults objectForKey:@"discard"] == nil);
            CFPropertyListRef cfValue = BoxCopyGuestPreference(CFSTR("cf-value"));
            assert(cfValue && CFEqual(cfValue, CFSTR("shared")));
            CFRelease(cfValue);
            assert(BoxCopyGuestPreference(CFSTR("cf-deleted")) == NULL);
            assert([defaults integerForKey:@"counter"] == 42);
            assert([[defaults stringForKey:@"text"] isEqualToString:@"persisted"]);
            assert([defaults objectForKey:@"removed"] == nil);
            assert([defaults objectForKey:@"transient"] == nil);
            assert([[defaults arrayForKey:@"nested"] isEqualToArray:@[@"original"]]);
            assert([defaults objectForKey:@"registeredNested"] == nil);
            assert([defaults objectForKey:@"replacement"] == nil);
        } else {
            assert([defaults objectForKey:@"counter"] == nil);
            assert([defaults objectForKey:@"text"] == nil);
        }
        printf("Foundation mainBundle / persistent defaults check passed; CF main match: %d\n", BoxGuestCFMainBundleMatches());
    }
    return 0;
}
