//
//  FLEXingAppEnumerator.m
//  FLEXingPrefs
//

#import "FLEXingAppEnumerator.h"

#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>

@implementation FLEXingAppInfo

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@: %@>", self.displayName, self.bundleIdentifier];
}

@end

@implementation FLEXingAppEnumerator

#pragma mark - Public

+ (NSArray<FLEXingAppInfo *> *)installedApplications {
    NSMutableDictionary<NSString *, FLEXingAppInfo *> *byIdentifier = [NSMutableDictionary dictionary];
    NSFileManager *fileManager = NSFileManager.defaultManager;

    // Everything below touches jailbreak paths and private API. An uncaught
    // exception here propagates into the Settings run loop and kills the whole
    // Settings app, so partial results are always preferable to a crash.
    @try {
        for (NSDictionary<NSString *, id> *root in [self searchRoots]) {
            NSString *path = root[@"path"];
            NSNumber *depth = root[@"depth"];
            if (![path isKindOfClass:NSString.class] || path.length == 0) {
                continue;
            }
            if (![depth isKindOfClass:NSNumber.class]) {
                continue;
            }

            [self scanDirectory:path
                 remainingDepth:depth.integerValue
                        results:byIdentifier
                    fileManager:fileManager];
        }

        [self mergeWorkspaceApplicationsInto:byIdentifier];
    } @catch (NSException *exception) {
        NSLog(@"[FLEXingPrefs] application enumeration aborted: %@", exception.reason);
    }

    NSArray<FLEXingAppInfo *> *applications = byIdentifier.allValues;
    return [applications sortedArrayUsingComparator:^NSComparisonResult(FLEXingAppInfo *first, FLEXingAppInfo *second) {
        return [first.displayName localizedCaseInsensitiveCompare:second.displayName];
    }];
}

#pragma mark - Search roots

+ (NSArray<NSDictionary<NSString *, id> *> *)searchRoots {
    NSMutableArray<NSDictionary<NSString *, id> *> *roots = [NSMutableArray array];

    void (^addRoot)(NSString *, NSInteger) = ^(NSString *path, NSInteger depth) {
        if (path.length == 0) {
            return;
        }
        [roots addObject:@{ @"path": path, @"depth": @(depth) }];
    };

    // App Store and system locations. These live outside jbroot.
    addRoot(@"/var/containers/Bundle/Application", 2);
    addRoot(@"/private/var/containers/Bundle/Application", 2);
    addRoot(@"/System/Applications", 0);
    // SpringBoard.app lives here, so the status bar host can be whitelisted too.
    addRoot(@"/System/Library/CoreServices", 0);

    // Jailbreak-installed applications. On roothide this resolves through jbroot()
    // to the randomized jailbreak root; on rootless it becomes /var/jb/Applications.
    addRoot(ROOT_PATH_NS(@"/Applications"), 0);
    addRoot(ROOT_PATH_NS(@"/var/containers/Bundle/Application"), 2);

    return roots;
}

#pragma mark - Filesystem scan

+ (void)scanDirectory:(NSString *)directory
       remainingDepth:(NSInteger)remainingDepth
              results:(NSMutableDictionary<NSString *, FLEXingAppInfo *> *)results
          fileManager:(NSFileManager *)fileManager {
    NSArray<NSString *> *children = [fileManager contentsOfDirectoryAtPath:directory error:nil];
    for (NSString *child in children) {
        NSString *path = [directory stringByAppendingPathComponent:child];
        BOOL isDirectory = NO;
        if (![fileManager fileExistsAtPath:path isDirectory:&isDirectory] || !isDirectory) {
            continue;
        }

        if ([path.pathExtension.lowercaseString isEqualToString:@"app"]) {
            FLEXingAppInfo *application = [self applicationAtPath:path];
            if (application && results[application.bundleIdentifier] == nil) {
                results[application.bundleIdentifier] = application;
            }
            continue;
        }

        if (remainingDepth > 0) {
            [self scanDirectory:path
                 remainingDepth:remainingDepth - 1
                        results:results
                    fileManager:fileManager];
        }
    }
}

+ (FLEXingAppInfo *)applicationAtPath:(NSString *)path {
    NSString *infoPath = [path stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    if (![info isKindOfClass:NSDictionary.class]) {
        return nil;
    }

    NSString *bundleIdentifier = info[@"CFBundleIdentifier"];
    if (![bundleIdentifier isKindOfClass:NSString.class] || bundleIdentifier.length == 0) {
        return nil;
    }

    NSString *displayName = info[@"CFBundleDisplayName"];
    if (![displayName isKindOfClass:NSString.class] || displayName.length == 0) {
        displayName = info[@"CFBundleName"];
    }
    if (![displayName isKindOfClass:NSString.class] || displayName.length == 0) {
        displayName = path.lastPathComponent.stringByDeletingPathExtension;
    }

    FLEXingAppInfo *application = [FLEXingAppInfo new];
    application.displayName = displayName;
    application.bundleIdentifier = bundleIdentifier;
    application.systemApplication = [bundleIdentifier hasPrefix:@"com.apple."];
    return application;
}

#pragma mark - LSApplicationWorkspace fallback

// These selectors are resolved at runtime. ARC cannot prove ownership of their
// return values and the project builds with -Werror, so silence that one
// diagnostic around this method.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"

+ (void)mergeWorkspaceApplicationsInto:(NSMutableDictionary<NSString *, FLEXingAppInfo *> *)results {
    // LSApplicationWorkspace needs entitlements the Settings process may not
    // grant to a preference bundle. Any exception must stay contained here.
    @try {
        // Resolved at runtime so this bundle carries no link-time dependency on
        // the private MobileCoreServices class.
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        if (!workspaceClass) {
            return;
        }

        id workspace = [workspaceClass performSelector:@selector(defaultWorkspace)];
        if (!workspace) {
            return;
        }

        SEL listSelector = NSSelectorFromString(@"allInstalledApplications");
        if (![workspace respondsToSelector:listSelector]) {
            return;
        }

        NSArray *proxies = [workspace performSelector:listSelector];
        if (![proxies isKindOfClass:NSArray.class]) {
            return;
        }

        for (id proxy in proxies) {
            NSString *(^stringValue)(NSString *) = ^NSString *(NSString *key) {
                SEL selector = NSSelectorFromString(key);
                if (![proxy respondsToSelector:selector]) {
                    return nil;
                }
                id value = [proxy performSelector:selector];
                return [value isKindOfClass:NSString.class] ? value : nil;
            };

            NSString *bundleIdentifier = stringValue(@"applicationIdentifier");
            if (bundleIdentifier.length == 0 || results[bundleIdentifier] != nil) {
                continue;
            }

            NSString *displayName = stringValue(@"localizedName");
            NSString *applicationType = stringValue(@"applicationType");

            FLEXingAppInfo *application = [FLEXingAppInfo new];
            application.displayName = displayName.length > 0 ? displayName : bundleIdentifier;
            application.bundleIdentifier = bundleIdentifier;
            application.systemApplication = [applicationType isEqualToString:@"System"] || [bundleIdentifier hasPrefix:@"com.apple."];
            results[bundleIdentifier] = application;
        }
    } @catch (NSException *exception) {
        NSLog(@"[FLEXingPrefs] LSApplicationWorkspace fallback skipped: %@", exception.reason);
    }
}

#pragma clang diagnostic pop

@end
