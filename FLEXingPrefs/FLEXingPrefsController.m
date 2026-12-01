//
//  FLEXingPrefsController.m
//  FLEXingPrefs
//

#import "FLEXingPrefsController.h"
#import "FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"

static NSString * const FLEXingShowSystemAppsKey = @"FLEXingPrefsShowSystemApps";

@interface FLEXingPrefsController () <UITableViewDataSource, UITableViewDelegate, UISearchResultsUpdating>

@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, strong) UISwitch *systemSwitch;

@property (nonatomic, copy) NSString *query;
@property (nonatomic, assign) BOOL showSystemApps;
@property (nonatomic, copy) NSArray<FLEXingAppInfo *> *allApplications;
@property (nonatomic, copy) NSArray<FLEXingAppInfo *> *visibleApplications;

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
    [self.view addSubview:self.tableView];

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    self.searchController.searchBar.placeholder = @"Search apps";
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    // Render the empty pane immediately. The filesystem scan runs in the
    // background and fills the table in on the main thread when it finishes;
    // doing it synchronously here can trip the Settings watchdog.
    self.allApplications = @[];
    [self applyFilter];
    [self reloadApplications];
}

#pragma mark - Data

// Pure data collection, safe to run off the main thread. The filesystem scan
// reads hundreds of Info.plist files and the private LSApplicationWorkspace
// fallback can be slow; blocking the Settings main thread on it can trip the
// watchdog and kill the whole app.
+ (NSArray<FLEXingAppInfo *> *)collectApplications {
    NSMutableArray<FLEXingAppInfo *> *applications = [NSMutableArray arrayWithArray:[FLEXingAppEnumerator installedApplications] ?: @[]];

    // Bundle identifiers that already own a saved entry stay listed even when the
    // scan cannot see their bundle, so a hand-typed or uninstalled app can always
    // be turned back off.
    NSDictionary *saved = FLEXingLoadPreferences()[@"Applications"];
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
            [applications addObject:application];
        }
    }

    return applications;
}

- (void)reloadApplications {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray<FLEXingAppInfo *> *applications = [FLEXingPrefsController collectApplications];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) {
                return;
            }
            strongSelf.allApplications = applications;
            [strongSelf applyFilter];
        });
    });
}

- (void)applyFilter {
    NSString *trimmed = [self.query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *needle = trimmed.lowercaseString;

    NSMutableArray<FLEXingAppInfo *> *filtered = [NSMutableArray array];
    for (FLEXingAppInfo *application in self.allApplications) {
        BOOL enabled = FLEXingIsBundleEnabled(application.bundleIdentifier);

        // Hidden system apps stay visible while they are enabled, otherwise a
        // selection made with "Show System Apps" on could not be undone later.
        if (!self.showSystemApps && application.isSystemApplication && !enabled) {
            continue;
        }

        if (needle.length > 0) {
            NSString *haystack = [NSString stringWithFormat:@"%@ %@", application.displayName, application.bundleIdentifier].lowercaseString;
            if (![haystack containsString:needle]) {
                continue;
            }
        }

        [filtered addObject:application];
    }

    self.visibleApplications = filtered;
    [self.tableView reloadData];
}

- (NSUInteger)enabledApplicationCount {
    NSUInteger count = 0;
    for (FLEXingAppInfo *application in self.allApplications) {
        if (FLEXingIsBundleEnabled(application.bundleIdentifier)) {
            count += 1;
        }
    }
    return count;
}

- (BOOL)setEnabled:(BOOL)enabled forBundleIdentifier:(NSString *)bundleIdentifier {
    // First-time selections default Auto Show to off so selecting an app installs
    // the gestures without popping the FLEX browser on every launch.
    BOOL autoShow = FLEXingHasSettingsForBundle(bundleIdentifier) ? FLEXingShouldAutoShowBundle(bundleIdentifier) : NO;
    NSString *adjustments = FLEXingAdjustmentsForBundle(bundleIdentifier);
    return FLEXingSaveSettingsForBundle(bundleIdentifier, enabled, autoShow, adjustments);
}

#pragma mark - Actions

- (void)systemSwitchChanged:(UISwitch *)sender {
    self.showSystemApps = sender.isOn;
    [NSUserDefaults.standardUserDefaults setBool:sender.isOn forKey:FLEXingShowSystemAppsKey];
    [self applyFilter];
}

- (void)appSwitchChanged:(UISwitch *)sender {
    NSInteger row = sender.tag;
    if (row < 0 || row >= (NSInteger)self.visibleApplications.count) {
        return;
    }

    FLEXingAppInfo *application = self.visibleApplications[(NSUInteger)row];
    [self setEnabled:sender.isOn forBundleIdentifier:application.bundleIdentifier];

    // Refresh the counter in the first section without losing the switch animation.
    NSIndexSet *headerSection = [NSIndexSet indexSetWithIndex:0];
    [self.tableView reloadSections:headerSection withRowAnimation:UITableViewRowAnimationNone];
}

- (void)promptForBundleIdentifier {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Add App"
                                                                   message:@"Enter the bundle identifier of the app that should load FLEX."
                                                            preferredStyle:UIAlertControllerStyleAlert];

    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"com.example.app";
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.keyboardType = UIKeyboardTypeURL;
    }];

    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Add" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *bundleIdentifier = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (bundleIdentifier.length == 0) {
            return;
        }

        [self setEnabled:YES forBundleIdentifier:bundleIdentifier];
        [self reloadApplications];
        [self showRestartNotice];
    }]];

    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmDisableAll {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Disable All Apps"
                                                                   message:@"FLEX will stop loading in every app until you select one again."
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    [alert addAction:[UIAlertAction actionWithTitle:@"Disable All" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        for (FLEXingAppInfo *application in self.allApplications) {
            if (FLEXingIsBundleEnabled(application.bundleIdentifier)) {
                [self setEnabled:NO forBundleIdentifier:application.bundleIdentifier];
            }
        }
        [self applyFilter];
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];

    alert.popoverPresentationController.sourceView = self.view;
    alert.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showRestartNotice {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Restart Required"
                                                                   message:@"Quit and reopen the target app for this change to take effect."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - UISearchResultsUpdating

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    self.query = searchController.searchBar.text ?: @"";
    [self applyFilter];
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 4 : (NSInteger)self.visibleApplications.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"FLEX 4 Beta" : @"Applications";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"FLEX loads only in the apps you select. Changes apply the next time an app is launched.";
    }
    if (self.visibleApplications.count == 0) {
        return @"No matching apps. Use \"Add App\" to enter a bundle identifier directly.";
    }
    return @"Toggle an app to let FLEX load inside it.";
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
    cell.detailTextLabel.text = application.bundleIdentifier;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = FLEXingIsBundleEnabled(application.bundleIdentifier);
    toggle.tag = indexPath.row;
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

    if (row == 0) {
        NSUInteger enabled = [self enabledApplicationCount];
        cell.textLabel.text = @"Enabled Apps";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu of %lu", (unsigned long)enabled, (unsigned long)self.allApplications.count];
        return cell;
    }

    if (row == 1) {
        cell.textLabel.text = @"Show System Apps";
        cell.detailTextLabel.text = @"Includes SpringBoard and built-in apps";
        if (!self.systemSwitch) {
            self.systemSwitch = [[UISwitch alloc] init];
            [self.systemSwitch addTarget:self action:@selector(systemSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        }
        self.systemSwitch.on = self.showSystemApps;
        cell.accessoryView = self.systemSwitch;
        return cell;
    }

    if (row == 2) {
        cell.textLabel.text = @"Add App";
        cell.detailTextLabel.text = @"Enter a bundle identifier";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    cell.textLabel.text = @"Disable All";
    cell.detailTextLabel.text = @"Turn FLEX off everywhere";
    cell.textLabel.textColor = UIColor.systemRedColor;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

#pragma mark - UITableViewDelegate

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0) {
        if (indexPath.row == 2) {
            [self promptForBundleIdentifier];
        } else if (indexPath.row == 3) {
            [self confirmDisableAll];
        }
        return;
    }

    FLEXingAppInfo *application = self.visibleApplications[(NSUInteger)indexPath.row];
    BOOL nextEnabled = !FLEXingIsBundleEnabled(application.bundleIdentifier);
    [self setEnabled:nextEnabled forBundleIdentifier:application.bundleIdentifier];
    [self applyFilter];
}

@end
