//
//  FLEXingPrefsController.m
//  FLEXingPrefs
//

#import "FLEXingPrefsController.h"
#import "FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
#import <CoreFoundation/CoreFoundation.h>

static NSString * const FLEXingShowSystemAppsKey = @"FLEXingPrefsShowSystemApps";

// These mirror the keys in Shared/FLEXingConfig.m. The Settings pane writes the
// exact same dictionary shape the injected tweak reads.
static NSString * const FLEXingApplicationsKey = @"Applications";
static NSString * const FLEXingEnabledKey = @"Enabled";
static NSString * const FLEXingAutoShowKey = @"AutoShow";
static NSString * const FLEXingAdjustmentsKey = @"Adjustments";
static NSString * const FLEXingUpdatedKey = @"Updated";
static NSString * const FLEXingAutoShowMigrationKey = @"AutoShowMigrationV2";

/// A switch that carries its own bundle identifier. Using indexPath.row as a
/// tag breaks as soon as a search filter changes the visible ordering, which is
/// what made toggles "occasionally fail to cancel" after searching.
@interface FLEXingAppSwitch : UISwitch
@property (nonatomic, copy) NSString *bundleIdentifier;
@end

@implementation FLEXingAppSwitch
@end

@interface FLEXingPrefsController () <UITableViewDataSource, UITableViewDelegate, UISearchResultsUpdating, UISearchBarDelegate>

@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, strong) UISwitch *systemSwitch;

@property (nonatomic, copy) NSString *query;
@property (nonatomic, assign) BOOL showSystemApps;
// "已启用应用" row toggles this filter: the pane then lists only enabled apps
// so they can be switched off without hunting through the full app list.
@property (nonatomic, assign) BOOL enabledOnlyMode;
@property (nonatomic, copy) NSArray<FLEXingAppInfo *> *allApplications;
@property (nonatomic, copy) NSArray<FLEXingAppInfo *> *visibleApplications;

// Main-thread-only in-memory copy of the preference plist. FLEXingIsBundleEnabled
// re-reads the plist from disk on every call; with a few hundred apps that turns
// one filter pass into hundreds of synchronous disk reads on the main thread,
// which froze and got the Settings app killed by the watchdog. All reads now go
// through this snapshot; disk I/O happens only on the serial queue below.
@property (nonatomic, copy) NSDictionary *preferencesSnapshot;
@property (nonatomic, strong) dispatch_queue_t preferencesQueue;
@property (nonatomic, assign) NSUInteger scanGeneration;
// Debounces deferred re-sorts: rapid toggles must not queue several reloadData
// calls that tear down an in-flight UISwitch animation.
@property (nonatomic, assign) NSUInteger reorderGeneration;
@property (nonatomic, assign) BOOL hasShownRestartNotice;

@end

@implementation FLEXingPrefsController

#pragma mark - PreferenceLoader entry points

- (instancetype)init {
    return [self initForContentSize:CGSizeZero];
}

- (instancetype)initForContentSize:(CGSize)size {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _query = @"";
        _showSystemApps = NO;
        _allApplications = @[];
        _visibleApplications = @[];
        _preferencesSnapshot = @{};
        _preferencesQueue = dispatch_queue_create("com.github.devnoname120.flexing.prefs", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

// Informal PSDetailController protocol. PreferenceLoader sends these; the pane
// does not need the specifier machinery because it builds its own table.
- (void)viewWillBecomeVisible:(id)specifier { }
- (void)handleURL:(NSURL *)url { }
- (void)setRootController:(id)controller { }
- (void)setParentController:(id)controller { }
- (void)setSpecifier:(id)specifier { }

#pragma mark - Lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"FLEX 4 Beta";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;

    self.showSystemApps = [NSUserDefaults.standardUserDefaults boolForKey:FLEXingShowSystemAppsKey];

    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    // Cells are built with UITableViewCellStyleSubtitle by hand. Registering the
    // class would make UIKit allocate StyleDefault cells with no detailTextLabel.
    [self.view addSubview:self.tableView];

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.searchController.searchBar.placeholder = @"搜索应用或 Bundle ID";
    // The results updater alone is not enough: the Cancel button can dismiss the
    // search bar without a text change notification, leaving a stale filter.
    self.searchController.searchBar.delegate = self;
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    // Render an empty pane immediately, then load the plist once on the serial
    // queue. The main thread never touches the filesystem from here on.
    self.allApplications = @[];
    [self applyFilter];

    __weak typeof(self) weakSelf = self;
    dispatch_async(self.preferencesQueue, ^{
        NSDictionary *snapshot = FLEXingLoadPreferences();
        NSDictionary *migrated = [FLEXingPrefsController migratedPreferences:snapshot];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) {
                return;
            }
            strongSelf.preferencesSnapshot = migrated ?: @{};
            if (migrated && ![migrated isEqualToDictionary:snapshot]) {
                [strongSelf persistPreferences];
            }
            [strongSelf reloadApplications];
        });
    });
}

#pragma mark - Preference snapshot

/// One-time upgrade for entries written by 1.0.2–1.0.4. The old pane wrote
/// AutoShow = NO on first selection, so FLEX loaded but never appeared. Any
/// enabled entry with AutoShow = NO came from that bug (the pane never exposed
/// an Auto Show switch), so it is safe to lift it to YES exactly once.
+ (NSDictionary *)migratedPreferences:(NSDictionary *)preferences {
    NSDictionary *source = preferences ?: @{};
    if ([source[FLEXingAutoShowMigrationKey] isKindOfClass:NSNumber.class]) {
        return source;
    }

    NSMutableDictionary *result = [source mutableCopy];
    NSDictionary *saved = source[FLEXingApplicationsKey];
    NSMutableDictionary *applications = [saved isKindOfClass:NSDictionary.class]
        ? [saved mutableCopy] : [NSMutableDictionary dictionary];

    for (NSString *bundleIdentifier in applications.allKeys) {
        NSDictionary *existing = applications[bundleIdentifier];
        if (![existing isKindOfClass:NSDictionary.class]) {
            continue;
        }
        NSNumber *enabled = existing[FLEXingEnabledKey];
        NSNumber *autoShow = existing[FLEXingAutoShowKey];
        BOOL wasEnabled = [enabled respondsToSelector:@selector(boolValue)] && enabled.boolValue;
        BOOL wasHidden = [autoShow respondsToSelector:@selector(boolValue)] && !autoShow.boolValue;
        if (wasEnabled && wasHidden) {
            NSMutableDictionary *settings = [existing mutableCopy];
            settings[FLEXingAutoShowKey] = @YES;
            applications[bundleIdentifier] = settings;
        }
    }

    result[FLEXingApplicationsKey] = applications;
    result[FLEXingAutoShowMigrationKey] = @YES;
    return result;
}

- (NSDictionary *)settingsForBundle:(NSString *)bundleIdentifier {
    NSDictionary *applications = self.preferencesSnapshot[FLEXingApplicationsKey];
    if (![applications isKindOfClass:NSDictionary.class]) {
        return @{};
    }
    NSDictionary *settings = applications[bundleIdentifier];
    return [settings isKindOfClass:NSDictionary.class] ? settings : @{};
}

- (BOOL)isBundleEnabled:(NSString *)bundleIdentifier {
    NSNumber *enabled = [self settingsForBundle:bundleIdentifier][FLEXingEnabledKey];
    return [enabled respondsToSelector:@selector(boolValue)] ? enabled.boolValue : NO;
}

- (BOOL)shouldAutoShowBundle:(NSString *)bundleIdentifier {
    NSNumber *autoShow = [self settingsForBundle:bundleIdentifier][FLEXingAutoShowKey];
    return [autoShow respondsToSelector:@selector(boolValue)] ? autoShow.boolValue : YES;
}

- (BOOL)hasSettingsForBundle:(NSString *)bundleIdentifier {
    return [self settingsForBundle:bundleIdentifier].count > 0;
}

- (NSString *)adjustmentsForBundle:(NSString *)bundleIdentifier {
    NSString *adjustments = [self settingsForBundle:bundleIdentifier][FLEXingAdjustmentsKey];
    return [adjustments isKindOfClass:NSString.class] ? adjustments : @"";
}

- (NSUInteger)enabledApplicationCount {
    NSUInteger count = 0;
    for (FLEXingAppInfo *application in self.allApplications) {
        if ([self isBundleEnabled:application.bundleIdentifier]) {
            count += 1;
        }
    }
    return count;
}

/// Update the in-memory snapshot on the main thread so the UI responds at once.
- (void)writeSnapshotForBundle:(NSString *)bundleIdentifier
                       enabled:(BOOL)enabled
                      autoShow:(BOOL)autoShow
                   adjustments:(NSString *)adjustments {
    NSMutableDictionary *preferences = [self.preferencesSnapshot mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *applications = [preferences[FLEXingApplicationsKey] mutableCopy] ?: [NSMutableDictionary dictionary];

    applications[bundleIdentifier] = @{
        FLEXingEnabledKey: @(enabled),
        FLEXingAutoShowKey: @(autoShow),
        FLEXingAdjustmentsKey: adjustments ?: @"",
        FLEXingUpdatedKey: @([[NSDate date] timeIntervalSince1970])
    };
    preferences[FLEXingApplicationsKey] = applications;
    self.preferencesSnapshot = preferences;
}

/// Persist the whole snapshot on the serial queue. Writing the snapshot directly
/// (instead of re-reading the plist in FLEXingSaveSettingsForBundle) keeps the
/// Settings pane and the tweak in step and avoids a read/write race.
- (void)persistPreferences {
    NSDictionary *snapshot = [self.preferencesSnapshot copy] ?: @{};
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.preferencesQueue, ^{
        NSString *path = FLEXingPreferencesPath();
        NSString *directory = [path stringByDeletingLastPathComponent];
        [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];

        BOOL saved = [snapshot writeToFile:path atomically:YES];
        if (saved) {
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 (__bridge CFStringRef)FLEXingPreferencesChangedNotification,
                                                 NULL, NULL, true);
        } else {
            NSLog(@"[FLEXingPrefs] 保存偏好失败: %@", path);
        }

        // Read back from disk so the snapshot matches exactly what the tweak sees.
        NSDictionary *fresh = FLEXingLoadPreferences();
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) {
                return;
            }
            strongSelf.preferencesSnapshot = fresh.count ? fresh : snapshot;
            if (!saved) {
                [strongSelf showSaveFailureNotice];
            }
        });
    });
}

- (void)removeBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) {
        return;
    }

    NSMutableDictionary *preferences = [self.preferencesSnapshot mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *applications = [preferences[FLEXingApplicationsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    [applications removeObjectForKey:bundleIdentifier];
    preferences[FLEXingApplicationsKey] = applications;
    self.preferencesSnapshot = preferences;

    NSMutableArray<FLEXingAppInfo *> *remaining = [self.allApplications mutableCopy];
    NSMutableIndexSet *discard = [NSMutableIndexSet indexSet];
    [self.allApplications enumerateObjectsUsingBlock:^(FLEXingAppInfo *application, NSUInteger index, BOOL *stop) {
        if ([application.bundleIdentifier isEqualToString:bundleIdentifier]) {
            [discard addIndex:index];
        }
    }];
    [remaining removeObjectsAtIndexes:discard];
    self.allApplications = remaining;

    [self applyFilter];
    [self persistPreferences];
}

- (void)setEnabled:(BOOL)enabled forBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) {
        return;
    }

    // A first-time selection used to be written with AutoShow = NO. FLEX was
    // loaded but never shown, and the legacy status-bar long-press gesture no
    // longer exists on iOS 15+, so users saw "nothing happened" after enabling.
    // Default to showing the FLEX toolbar automatically, matching the global
    // default the tweak uses when no per-app value has been saved.
    BOOL autoShow = [self hasSettingsForBundle:bundleIdentifier] ? [self shouldAutoShowBundle:bundleIdentifier] : YES;
    NSString *adjustments = [self adjustmentsForBundle:bundleIdentifier];

    [self writeSnapshotForBundle:bundleIdentifier enabled:enabled autoShow:autoShow adjustments:adjustments];
    [self persistPreferences];

    if (enabled) {
        [self maybeShowRestartNotice];
    }
}

#pragma mark - Data

// Pure data collection, safe to run off the main thread. The filesystem scan
// reads hundreds of Info.plist files and the private LSApplicationWorkspace
// fallback can be slow; blocking the Settings main thread on it can trip the
// watchdog and kill the whole app.
+ (NSArray<FLEXingAppInfo *> *)collectApplicationsWithPreferences:(NSDictionary *)preferences {
    NSMutableArray<FLEXingAppInfo *> *applications = [NSMutableArray arrayWithArray:[FLEXingAppEnumerator installedApplications] ?: @[]];

    // Bundle identifiers that already own a saved entry stay listed even when the
    // scan cannot see their bundle, so a hand-typed or uninstalled app can be
    // turned back off. They are marked userAdded so they can be swipe-deleted.
    NSDictionary *saved = preferences[FLEXingApplicationsKey];
    if ([saved isKindOfClass:NSDictionary.class]) {
        NSMutableSet<NSString *> *known = [NSMutableSet set];
        for (FLEXingAppInfo *application in applications) {
            [known addObject:application.bundleIdentifier];
        }

        for (NSString *bundleIdentifier in saved) {
            if (![bundleIdentifier isKindOfClass:NSString.class] || bundleIdentifier.length == 0) {
                continue;
            }
            if ([known containsObject:bundleIdentifier]) {
                continue;
            }

            FLEXingAppInfo *application = [FLEXingAppInfo new];
            application.displayName = bundleIdentifier;
            application.bundleIdentifier = bundleIdentifier;
            application.systemApplication = [bundleIdentifier hasPrefix:@"com.apple."];
            application.userAdded = YES;
            [applications addObject:application];
        }
    }

    return applications;
}

- (void)reloadApplications {
    NSUInteger generation = ++self.scanGeneration;
    NSDictionary *preferences = [self.preferencesSnapshot copy] ?: @{};
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray<FLEXingAppInfo *> *applications = [FLEXingPrefsController collectApplicationsWithPreferences:preferences];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || generation != strongSelf.scanGeneration) {
                return;
            }
            strongSelf.allApplications = applications;
            [strongSelf applyFilter];
        });
    });
}

- (void)applyFilter {
    NSString *needle = [self.query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;

    NSMutableArray<FLEXingAppInfo *> *filtered = [NSMutableArray arrayWithCapacity:self.allApplications.count];
    for (FLEXingAppInfo *application in self.allApplications) {
        BOOL enabled = [self isBundleEnabled:application.bundleIdentifier];

        // Hidden system apps stay visible while they are enabled, otherwise a
        // selection made with "Show System Apps" on could not be undone later.
        if (!self.showSystemApps && application.isSystemApplication && !enabled) {
            continue;
        }

        // "已启用应用" drill-down view: only enabled apps remain, so a switch
        // can be turned off without hunting through the full list. Search is
        // still applied on top of this view.
        if (self.enabledOnlyMode && !enabled) {
            continue;
        }

        if (needle.length > 0) {
            NSString *haystack = [NSString stringWithFormat:@"%@ %@", application.displayName ?: @"", application.bundleIdentifier ?: @""].lowercaseString;
            if (![haystack containsString:needle]) {
                continue;
            }
        }

        [filtered addObject:application];
    }

    // Precompute the ranking once per pass. A comparator runs O(n log n) times,
    // so resolving the snapshot inside each comparison would repeat dictionary
    // work hundreds of times. Everything here is the in-memory snapshot: no
    // filesystem access, which is what froze the Settings app in older builds.
    NSMutableDictionary<NSString *, NSNumber *> *enabledByIdentifier = [NSMutableDictionary dictionaryWithCapacity:filtered.count];
    NSMutableDictionary<NSString *, NSNumber *> *updatedByIdentifier = [NSMutableDictionary dictionaryWithCapacity:filtered.count];
    for (FLEXingAppInfo *application in filtered) {
        NSString *identifier = application.bundleIdentifier ?: @"";
        NSDictionary *settings = [self settingsForBundle:identifier];
        NSNumber *enabled = settings[FLEXingEnabledKey];
        NSNumber *updated = settings[FLEXingUpdatedKey];
        enabledByIdentifier[identifier] = @([enabled respondsToSelector:@selector(boolValue)] ? enabled.boolValue : NO);
        updatedByIdentifier[identifier] = @([updated respondsToSelector:@selector(doubleValue)] ? updated.doubleValue : 0.0);
    }

    // Order: enabled first, then most recently touched (the tweak and the pane
    // both stamp "Updated" on every change), then name. So the apps a user just
    // enabled or disabled stay at the top of their group.
    NSArray<FLEXingAppInfo *> *sorted = [filtered sortedArrayUsingComparator:^NSComparisonResult(FLEXingAppInfo *left, FLEXingAppInfo *right) {
        NSString *leftIdentifier = left.bundleIdentifier ?: @"";
        NSString *rightIdentifier = right.bundleIdentifier ?: @"";
        BOOL leftEnabled = [enabledByIdentifier[leftIdentifier] boolValue];
        BOOL rightEnabled = [enabledByIdentifier[rightIdentifier] boolValue];
        if (leftEnabled != rightEnabled) {
            return leftEnabled ? NSOrderedAscending : NSOrderedDescending;
        }

        double leftUpdated = [updatedByIdentifier[leftIdentifier] doubleValue];
        double rightUpdated = [updatedByIdentifier[rightIdentifier] doubleValue];
        if (leftUpdated != rightUpdated) {
            return leftUpdated > rightUpdated ? NSOrderedAscending : NSOrderedDescending;
        }

        return [(left.displayName ?: leftIdentifier) caseInsensitiveCompare:(right.displayName ?: rightIdentifier)];
    }];

    self.visibleApplications = sorted;
    [self.tableView reloadData];
}

- (void)updateQuery:(NSString *)query {
    NSString *next = query ?: @"";
    if ([self.query isEqualToString:next]) {
        return;  // both UISearchResultsUpdating and UISearchBarDelegate can fire
    }
    self.query = next;
    [self applyFilter];
}

/// Refresh only the "已启用应用" summary row so the counter changes instantly
/// without tearing down the switch the user just tapped.
- (void)refreshSummaryRow {
    if (self.tableView.numberOfSections < 1 || [self.tableView numberOfRowsInSection:0] < 1) {
        return;
    }
    NSIndexPath *summary = [NSIndexPath indexPathForRow:0 inSection:0];
    [self.tableView reloadRowsAtIndexPaths:@[summary] withRowAnimation:UITableViewRowAnimationNone];
}

/// Re-sort after the switch animation has finished. A generation counter keeps
/// a burst of rapid toggles from queuing several reloadData calls, which used to
/// make rows jump around while a switch was still animating.
- (void)scheduleReorder {
    NSUInteger generation = ++self.reorderGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf.reorderGeneration) {
            return;
        }
        [strongSelf applyFilter];
    });
}

#pragma mark - Actions

- (void)systemSwitchChanged:(UISwitch *)sender {
    self.showSystemApps = sender.isOn;
    [NSUserDefaults.standardUserDefaults setBool:sender.isOn forKey:FLEXingShowSystemAppsKey];
    [self applyFilter];
}

- (void)appSwitchChanged:(FLEXingAppSwitch *)sender {
    NSString *bundleIdentifier = sender.bundleIdentifier;
    if (bundleIdentifier.length == 0) {
        return;
    }

    [self setEnabled:sender.isOn forBundleIdentifier:bundleIdentifier];

    // Update the counter at once, then re-sort after the switch animation: the
    // enabled group moves to the top, and a disabled system app disappears when
    // "Show System Apps" is off.
    [self refreshSummaryRow];
    [self scheduleReorder];
}

- (void)promptForBundleIdentifier {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加应用"
                                                                   message:@"输入需要加载 FLEX 的应用 Bundle ID。"
                                                            preferredStyle:UIAlertControllerStyleAlert];

    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"com.example.app";
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.keyboardType = UIKeyboardTypeURL;
    }];

    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *bundleIdentifier = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (bundleIdentifier.length == 0) {
            return;
        }

        [self setEnabled:YES forBundleIdentifier:bundleIdentifier];

        // Insert directly instead of re-running a full filesystem scan, which
        // used to freeze the pane for a moment each time an app was added.
        FLEXingAppInfo *application = [FLEXingAppInfo new];
        application.displayName = bundleIdentifier;
        application.bundleIdentifier = bundleIdentifier;
        application.systemApplication = [bundleIdentifier hasPrefix:@"com.apple."];
        application.userAdded = YES;

        NSMutableArray<FLEXingAppInfo *> *applications = [self.allApplications mutableCopy];
        __block BOOL exists = NO;
        [applications enumerateObjectsUsingBlock:^(FLEXingAppInfo *existing, NSUInteger index, BOOL *stop) {
            if ([existing.bundleIdentifier isEqualToString:bundleIdentifier]) {
                exists = YES;
                *stop = YES;
            }
        }];
        if (!exists) {
            [applications addObject:application];
            self.allApplications = applications;
        }
        [self applyFilter];
    }]];

    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmDisableAll {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"关闭所有应用"
                                                                   message:@"FLEX 将停止在所有应用中加载，直到你重新勾选为止。"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    [alert addAction:[UIAlertAction actionWithTitle:@"全部关闭" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        // Build one snapshot update instead of N separate write cycles.
        NSMutableDictionary *preferences = [self.preferencesSnapshot mutableCopy] ?: [NSMutableDictionary dictionary];
        NSMutableDictionary *applications = [preferences[FLEXingApplicationsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
        // Iterate a copied key list: mutating a dictionary during fast
        // enumeration raises NSGenericException and would crash Settings.
        for (NSString *bundleIdentifier in applications.allKeys) {
            NSMutableDictionary *settings = [applications[bundleIdentifier] mutableCopy] ?: [NSMutableDictionary dictionary];
            settings[FLEXingEnabledKey] = @NO;
            applications[bundleIdentifier] = settings;
        }
        preferences[FLEXingApplicationsKey] = applications;
        self.preferencesSnapshot = preferences;
        [self applyFilter];
        [self persistPreferences];
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    alert.popoverPresentationController.sourceView = self.view;
    alert.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)maybeShowRestartNotice {
    if (self.hasShownRestartNotice) {
        return;
    }
    self.hasShownRestartNotice = YES;

    __weak typeof(self) weakSelf = self;
    // "Add App" dismisses its own alert in the same run loop. Presenting a
    // second alert immediately triggers "presentation is in progress" and the
    // notice silently disappears, so defer until the dismissal has finished.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.view.window) {
            return;
        }
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"需要重启应用"
                                                                       message:@"请从后台上划彻底退出目标应用，再重新打开，设置才会生效。仅切回前台不会重新加载 FLEX。\n\n重新打开后 FLEX 工具栏会自动显示；若未显示，可三指长按屏幕约 0.5 秒呼出。"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
        [strongSelf presentViewController:alert animated:YES completion:nil];
    });
}

- (void)showSaveFailureNotice {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"保存失败"
                                                                   message:@"无法写入偏好文件，设置不会生效。请确认越狱环境的偏好目录可写后重试。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - UISearchResultsUpdating / UISearchBarDelegate

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [self updateQuery:searchController.searchBar.text];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self updateQuery:searchText];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    [self updateQuery:@""];
    [searchBar resignFirstResponder];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 4 : (NSInteger)self.visibleApplications.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) {
        return @"FLEX 4 Beta";
    }
    return self.enabledOnlyMode ? @"已启用应用" : @"选择应用";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"仅在你勾选的应用中加载 FLEX。勾选后请从后台上划彻底退出目标应用并重新打开，仅切回前台不会生效。";
    }
    if (self.enabledOnlyMode) {
        if (self.visibleApplications.count == 0) {
            if (self.query.length > 0) {
                return @"搜索词没有匹配到任何已启用的应用。清空搜索词，或点顶部「返回全部应用」。";
            }
            return @"当前没有已启用的应用。点顶部「返回全部应用」去勾选。";
        }
        return @"这里只列出已启用的应用，直接关闭开关即可取消。列表按「已启用 → 最近操作」排序，刚改过的排在最前。";
    }
    if (self.visibleApplications.count == 0) {
        return @"没有匹配的应用。可点“添加应用”直接输入 Bundle ID。";
    }
    return @"已启用与最近操作的应用自动排在最前。开启后，目标应用启动时会自动显示 FLEX 工具栏；若未显示，可三指长按屏幕约 0.5 秒呼出。左滑可删除手动添加的条目。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        return [self infoCellForRow:indexPath.row];
    }

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"FLEXingAppCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"FLEXingAppCell"];
    }
    FLEXingAppInfo *application = self.visibleApplications[(NSUInteger)indexPath.row];

    cell.textLabel.text = application.displayName;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.text = application.bundleIdentifier;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 1;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    FLEXingAppSwitch *toggle = [[FLEXingAppSwitch alloc] init];
    toggle.bundleIdentifier = application.bundleIdentifier;
    toggle.on = [self isBundleEnabled:application.bundleIdentifier];
    [toggle addTarget:self action:@selector(appSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;

    return cell;
}

- (UITableViewCell *)infoCellForRow:(NSInteger)row {
    UITableViewCell *cell = [self.tableView dequeueReusableCellWithIdentifier:@"FLEXingInfoCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"FLEXingInfoCell"];
    }

    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;

    if (row == 0) {
        NSUInteger enabled = [self enabledApplicationCount];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.textLabel.textColor = UIColor.labelColor;
        if (self.enabledOnlyMode) {
            cell.textLabel.text = @"返回全部应用";
            cell.detailTextLabel.text = [NSString stringWithFormat:@"仅显示已启用的 %lu 个应用 · 关闭开关即可取消",
                                         (unsigned long)enabled];
        } else {
            cell.textLabel.text = @"已启用应用";
            cell.detailTextLabel.text = [NSString stringWithFormat:@"共 %lu 个应用 · 已启用 %lu 个 · 点开可快速取消",
                                         (unsigned long)self.allApplications.count, (unsigned long)enabled];
        }
        return cell;
    }

    if (row == 1) {
        cell.textLabel.text = @"显示系统应用";
        cell.detailTextLabel.text = @"包含 SpringBoard 与系统内置应用";
        if (!self.systemSwitch) {
            self.systemSwitch = [[UISwitch alloc] init];
            [self.systemSwitch addTarget:self action:@selector(systemSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        }
        self.systemSwitch.on = self.showSystemApps;
        cell.accessoryView = self.systemSwitch;
        return cell;
    }

    if (row == 2) {
        cell.textLabel.text = @"添加应用";
        cell.detailTextLabel.text = @"手动输入 Bundle ID";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    cell.textLabel.text = @"全部关闭";
    cell.detailTextLabel.text = @"在所有应用中停用 FLEX";
    cell.textLabel.textColor = UIColor.systemRedColor;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

#pragma mark - UITableViewDelegate

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            // "已启用应用" drill-down, and its "返回全部应用" way back.
            self.enabledOnlyMode = !self.enabledOnlyMode;
            [self applyFilter];
        } else if (indexPath.row == 2) {
            [self promptForBundleIdentifier];
        } else if (indexPath.row == 3) {
            [self confirmDisableAll];
        }
        return;
    }

    if (indexPath.row >= (NSInteger)self.visibleApplications.count) {
        return;
    }
    FLEXingAppInfo *application = self.visibleApplications[(NSUInteger)indexPath.row];
    BOOL nextEnabled = ![self isBundleEnabled:application.bundleIdentifier];
    [self setEnabled:nextEnabled forBundleIdentifier:application.bundleIdentifier];

    // Tapping the row (outside the accessory switch) must animate the switch
    // too, otherwise the visible control lags behind the snapshot for the
    // 0.35 s before the deferred re-sort rebuilds the cell.
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    FLEXingAppSwitch *toggle = (FLEXingAppSwitch *)cell.accessoryView;
    if ([toggle isKindOfClass:FLEXingAppSwitch.class]) {
        [toggle setOn:nextEnabled animated:YES];
    }

    [self refreshSummaryRow];
    [self scheduleReorder];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != 1 || indexPath.row >= (NSInteger)self.visibleApplications.count) {
        return NO;
    }
    return self.visibleApplications[(NSUInteger)indexPath.row].userAdded;
}

- (NSString *)tableView:(UITableView *)tableView titleForDeleteConfirmationButtonForRowAtIndexPath:(NSIndexPath *)indexPath {
    return @"删除";
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete || indexPath.section != 1) {
        return;
    }
    if (indexPath.row >= (NSInteger)self.visibleApplications.count) {
        return;
    }
    FLEXingAppInfo *application = self.visibleApplications[(NSUInteger)indexPath.row];
    [self removeBundleIdentifier:application.bundleIdentifier];
}

@end
