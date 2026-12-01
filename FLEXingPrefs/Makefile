# The Settings app is an arm64e platform binary on A12+ devices. A
# PreferenceLoader bundle dlopen'ed into it MUST contain an arm64e slice,
# otherwise dlopen_preflight rejects it with:
#   mach-o file, but is an incompatible architecture (have 'arm64', need 'arm64e')
# The root make is invoked with ARCHS=arm64 (the injected dylib stays arm64) and
# that command-line value reaches this file via MAKEFLAGS. `override` is
# required: a plain `ARCHS = ...` here cannot outrank a command-line variable.
# Keep arm64 as well so the bundle also loads in arm64 processes.
override ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = FLEXingPrefs

# FLEXingConfig.m is compiled into both the tweak and this bundle so that the
# Settings pane and the injected dylib agree on the preference file layout.
# FLEXingPrefsConfig.m pulls the shared implementation in from ../Shared.
FLEXingPrefs_FILES = FLEXingPrefsController.m FLEXingAppEnumerator.m FLEXingPrefsConfig.m
FLEXingPrefs_INSTALL_PATH = /Library/PreferenceBundles
FLEXingPrefs_FRAMEWORKS = UIKit Foundation CoreFoundation
# clang 19 enables diagnostics that clang 11 did not have; theos adds -Werror,
# so keep new warnings non-fatal for this bundle (the tweak/libflex already use -w).
FLEXingPrefs_CFLAGS += -fobjc-arc -Wno-error -I../Shared

# ROOT_PATH_NS expands to jbroot() on roothide. That symbol comes in through the
# roothide clang module, which the tweak build already relies on, so the bundle
# inherits the same autolink settings and needs no extra -lroothide here.

include $(THEOS_MAKE_PATH)/bundle.mk
