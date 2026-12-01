//
//  FLEXingPrefsController.h
//  FLEXingPrefs
//

#import <UIKit/UIKit.h>

/// Settings pane entry point referenced by entry.plist (isController = 1).
/// PreferenceLoader allocates it with initForContentSize: and drives it through
/// the informal PSDetailController protocol, which is implemented below.
@interface FLEXingPrefsController : UIViewController
@end
