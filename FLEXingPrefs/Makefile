include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = FLEXingPrefs

# FLEXingConfig.m is compiled into both the tweak and this bundle so that the
# Settings pane and the injected dylib agree on the preference file layout.
# FLEXingPrefsConfig.m pulls the shared implementation in from ../Shared.
FLEXingPrefs_FILES = FLEXingPrefsController.m FLEXingAppEnumerator.m FLEXingPrefsConfig.m
FLEXingPrefs_INSTALL_PATH = /Library/PreferenceBundles
FLEXingPrefs_FRAMEWORKS = UIKit Foundation CoreFoundation
FLEXingPrefs_CFLAGS += -fobjc-arc -I../Shared

# ROOT_PATH_NS expands to jbroot() on roothide. That symbol comes in through the
# roothide clang module, which the tweak build already relies on, so the bundle
# inherits the same autolink settings and needs no extra -lroothide here.

include $(THEOS_MAKE_PATH)/bundle.mk
