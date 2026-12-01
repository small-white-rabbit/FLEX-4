#import <Foundation/Foundation.h>
#include <TargetConditionals.h>

// clang lowers @available(iOS 26, *) to a call to __isOSVersionAtLeast when
// the deployment target is lower than the checked version. Theos' patched iOS
// SDKs do not export that symbol at link time (FLEXTool/FLEX#696), so linking
// libFLEX.dylib on the Linux toolchain fails with:
//   Undefined symbols for architecture arm64: "___isOSVersionAtLeast"
// Provide the check locally. macOS/Xcode SDKs already supply it, so skip the
// definition there to avoid shadowing libSystem.
#if !TARGET_OS_OSX
// Weak so a newer toolchain that links compiler-rt's own implementation wins
// instead of producing a duplicate-symbol error.
__attribute__((weak))
int __isOSVersionAtLeast(int major, int minor, int patch) {
    NSOperatingSystemVersion version;
    version.majorVersion = major;
    version.minorVersion = minor;
    version.patchVersion = patch;
    return [NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:version];
}
#endif
