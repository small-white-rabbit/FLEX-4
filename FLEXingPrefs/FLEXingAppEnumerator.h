//
//  FLEXingAppEnumerator.h
//  FLEXingPrefs
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAppInfo : NSObject
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, assign, getter=isSystemApplication) BOOL systemApplication;
/// True for entries that only exist because they were hand-typed in "Add App"
/// (or are already saved but no longer installed). These can be swipe-deleted.
@property (nonatomic, assign) BOOL userAdded;
@end

/// Lists installed application bundles for the Settings pane.
///
/// Primary path is a filesystem scan of the standard bundle directories, which
/// needs no entitlements and works in the Settings process. LSApplicationWorkspace
/// is merged in as a fallback for bundles the scan cannot reach, and the pane also
/// accepts a hand-typed bundle identifier.
@interface FLEXingAppEnumerator : NSObject
+ (NSArray<FLEXingAppInfo *> *)installedApplications;
@end

NS_ASSUME_NONNULL_END
