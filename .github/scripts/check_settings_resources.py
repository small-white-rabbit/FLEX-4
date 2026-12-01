#!/usr/bin/env python3
"""Validate the FLEXingPrefs Settings bundle resources.

iOS Settings / PreferenceLoader icons are 29x29 points: 29 px @1x, 58 px @2x,
87 px @3x. Home-screen app icons (60/120/180) are roughly twice as large and
make the Settings row oversized. This script reads the PNG IHDR directly so it
needs no image library on either Linux or macOS runners.

It also checks Info.plist, which NSBundle/PSBundleController needs to resolve
CFBundleExecutable and NSPrincipalClass.
"""

import os
import plistlib
import struct
import sys

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"

# (filename, expected square size in px). The extensionless "icon" is the
# fallback for PreferenceLoader builds that treat the entry.plist icon value
# as a literal filename; the @2x/@3x variants cover scale-aware resolution.
EXPECTED_ICONS = [
    ("icon", 29),
    ("icon.png", 29),
    ("icon@2x.png", 58),
    ("icon@3x.png", 87),
]

REQUIRED_INFO_PLIST = {
    "CFBundleExecutable": "FLEXingPrefs",
    "CFBundleIdentifier": "com.github.devnoname120.flexing.prefs",
    "CFBundlePackageType": "BNDL",
    "NSPrincipalClass": "FLEXingPrefsController",
}


def png_properties(path):
    with open(path, "rb") as handle:
        header = handle.read(26)
    if len(header) < 24 or header[:8] != PNG_SIGNATURE:
        sys.exit("::error::%s is not a valid PNG" % path)
    width, height = struct.unpack_from(">II", header, 16)
    bit_depth, color_type = struct.unpack_from(">BB", header, 24)
    return width, height, bit_depth, color_type


def check_icons(bundle_dir):
    for name, expected in EXPECTED_ICONS:
        path = os.path.join(bundle_dir, name)
        if not os.path.isfile(path):
            sys.exit("::error::settings icon missing from bundle: %s" % name)
        width, height, bit_depth, color_type = png_properties(path)
        print("icon %-14s %dx%d bit_depth=%d color_type=%d"
              % (name, width, height, bit_depth, color_type))
        if (width, height) != (expected, expected):
            sys.exit("::error::%s is %dx%d, expected %dx%d. iOS Settings icons "
                     "are 29pt (29/58/87 px); 60/120/180 are home-screen app "
                     "icons and render oversized." % (name, width, height, expected, expected))
        if bit_depth != 8 or color_type not in (2, 6):
            sys.exit("::error::%s must be an 8-bit RGB or RGBA PNG "
                     "(got bit_depth=%d color_type=%d)" % (name, bit_depth, color_type))
        print("OK: %s is a %dx%d Settings icon" % (name, expected, expected))


def check_info_plist(bundle_dir):
    path = os.path.join(bundle_dir, "Info.plist")
    if not os.path.isfile(path):
        sys.exit("::error::FLEXingPrefs.bundle/Info.plist is missing; NSBundle "
                 "cannot resolve CFBundleExecutable / NSPrincipalClass")
    with open(path, "rb") as handle:
        info = plistlib.load(handle)
    if not isinstance(info, dict):
        sys.exit("::error::Info.plist root must be a dictionary")
    for key, expected in REQUIRED_INFO_PLIST.items():
        actual = info.get(key)
        if actual != expected:
            sys.exit("::error::Info.plist %s is %r, expected %r"
                     % (key, actual, expected))
        print("OK: Info.plist %s = %s" % (key, expected))


def main(bundle_dir):
    if not os.path.isdir(bundle_dir):
        sys.exit("::error::bundle directory does not exist: %s" % bundle_dir)
    check_icons(bundle_dir)
    check_info_plist(bundle_dir)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: check_settings_resources.py <FLEXingPrefs.bundle dir>")
    main(sys.argv[1])
