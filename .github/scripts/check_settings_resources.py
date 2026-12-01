#!/usr/bin/env python3
"""Validate the FLEXingPrefs Settings bundle resources.

iOS Settings / PreferenceLoader icons are 29x29 points: 29 px @1x, 58 px @2x,
87 px @3x. Home-screen app icons (60/120/180) are roughly twice as large and
make the Settings row oversized. This script reads the PNG directly so it needs
no image library on either Linux or macOS runners.

The icons must also be RGBA with baked-in rounded corners. iOS Settings does
not apply an icon mask to a custom PreferenceLoader `icon` value, so a square
opaque PNG shows hard 90-degree corners. We decode the IDAT ourselves and
assert the four corner pixels are transparent and the centre is opaque.

It also checks Info.plist, which NSBundle/PSBundleController needs to resolve
CFBundleExecutable and NSPrincipalClass, and (when given as a second argument)
the PreferenceLoader entry plist, whose label must be exactly "FLEX 4 Beta" —
the trailing word "设置" is not part of the Settings row name.
"""

import os
import plistlib
import struct
import sys
import zlib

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
    "CFBundleDisplayName": "FLEX 4 Beta",
    "CFBundleExecutable": "FLEXingPrefs",
    "CFBundleIdentifier": "com.github.devnoname120.flexing.prefs",
    "CFBundlePackageType": "BNDL",
    "NSPrincipalClass": "FLEXingPrefsController",
}

EXPECTED_ENTRY_LABEL = "FLEX 4 Beta"


def png_properties(path):
    with open(path, "rb") as handle:
        header = handle.read(26)
    if len(header) < 24 or header[:8] != PNG_SIGNATURE:
        sys.exit("::error::%s is not a valid PNG" % path)
    width, height = struct.unpack_from(">II", header, 16)
    bit_depth, color_type = struct.unpack_from(">BB", header, 24)
    return width, height, bit_depth, color_type


def _paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def decode_rgba_pixels(path):
    """Return (width, height, rows) for an 8-bit RGB or RGBA non-interlaced PNG.

    Each row is a bytearray; pixel (x, y) starts at rows[y][x * bpp].
    Only the standard PNG filters 0..4 are accepted.
    """
    with open(path, "rb") as handle:
        data = handle.read()
    if data[:8] != PNG_SIGNATURE:
        sys.exit("::error::%s is not a valid PNG" % path)

    pos = 8
    idat = bytearray()
    width = height = bit_depth = color_type = interlace = None
    while pos + 12 <= len(data):
        length = struct.unpack_from(">I", data, pos)[0]
        tag = data[pos + 4:pos + 8]
        payload = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if tag == b"IHDR":
            width, height, bit_depth, color_type, _comp, _filt, interlace = \
                struct.unpack_from(">IIBBBBB", payload, 0)
        elif tag == b"IDAT":
            idat.extend(payload)
        elif tag == b"IEND":
            break

    if bit_depth != 8 or color_type not in (2, 6) or interlace != 0:
        sys.exit("::error::%s must be a non-interlaced 8-bit RGB/RGBA PNG "
                 "(bit_depth=%s color_type=%s interlace=%s)"
                 % (path, bit_depth, color_type, interlace))

    bpp = 4 if color_type == 6 else 3
    stride = width * bpp
    raw = zlib.decompress(bytes(idat))
    if len(raw) < height * (stride + 1):
        sys.exit("::error::%s has a truncated IDAT stream" % path)

    rows = []
    previous = bytearray(stride)
    offset = 0
    for _ in range(height):
        filter_type = raw[offset]
        offset += 1
        line = bytearray(raw[offset:offset + stride])
        offset += stride
        for x in range(stride):
            left = line[x - bpp] if x >= bpp else 0
            up = previous[x]
            upper_left = previous[x - bpp] if x >= bpp else 0
            if filter_type == 0:
                delta = 0
            elif filter_type == 1:
                delta = left
            elif filter_type == 2:
                delta = up
            elif filter_type == 3:
                delta = (left + up) // 2
            elif filter_type == 4:
                delta = _paeth(left, up, upper_left)
            else:
                sys.exit("::error::%s uses unsupported PNG filter %d"
                         % (path, filter_type))
            line[x] = (line[x] + delta) & 0xFF
        rows.append(line)
        previous = line

    return width, height, bpp, rows


def alpha_at(rows, bpp, x, y):
    if bpp != 4:
        return 255  # RGB PNGs have no alpha channel; corner check will fail below
    return rows[y][x * 4 + 3]


def check_corner_rounding(path):
    width, height, bpp, rows = decode_rgba_pixels(path)
    if bpp != 4:
        sys.exit("::error::%s is RGB, not RGBA. Rounded Settings icons need a "
                 "transparent alpha channel (PNG color type 6)." % path)

    corners = {
        "top-left": (0, 0),
        "top-right": (width - 1, 0),
        "bottom-left": (0, height - 1),
        "bottom-right": (width - 1, height - 1),
    }
    for label, (x, y) in corners.items():
        alpha = alpha_at(rows, bpp, x, y)
        print("  corner %-13s alpha=%d" % (label, alpha))
        if alpha > 8:
            sys.exit("::error::%s has a square %s corner (alpha=%d). The rounded "
                     "silhouette must be baked into the PNG with transparent "
                     "corners." % (path, label, alpha))

    centre = alpha_at(rows, bpp, width // 2, height // 2)
    print("  centre alpha=%d" % centre)
    if centre < 250:
        sys.exit("::error::%s centre is not opaque (alpha=%d)" % (path, centre))
    print("OK: %s has transparent rounded corners and an opaque centre" % path)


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
        if bit_depth != 8 or color_type != 6:
            sys.exit("::error::%s must be an 8-bit RGBA PNG "
                     "(got bit_depth=%d color_type=%d). Rounded corners require "
                     "an alpha channel." % (name, bit_depth, color_type))
        check_corner_rounding(path)
        print("OK: %s is a %dx%d rounded Settings icon" % (name, expected, expected))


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


def check_entry_plist(path):
    """The Settings root list shows entry.label; it must not say "FLEX 4 Beta 设置"."""
    if not os.path.isfile(path):
        sys.exit("::error::PreferenceLoader entry plist is missing: %s" % path)
    with open(path, "rb") as handle:
        entry = plistlib.load(handle)
    specifier = entry.get("entry") if isinstance(entry, dict) else None
    if not isinstance(specifier, dict):
        sys.exit("::error::%s has no 'entry' dictionary" % path)
    label = specifier.get("label")
    if not isinstance(label, str) or "设置" in label:
        sys.exit("::error::entry.plist label %r must not contain 「设置」" % (label,))
    if label != EXPECTED_ENTRY_LABEL:
        sys.exit("::error::entry.plist label is %r, expected %r"
                 % (label, EXPECTED_ENTRY_LABEL))
    print("OK: entry.plist label = %s (no 「设置」 suffix)" % label)


def main(bundle_dir, entry_plist=None):
    if not os.path.isdir(bundle_dir):
        sys.exit("::error::bundle directory does not exist: %s" % bundle_dir)
    check_icons(bundle_dir)
    check_info_plist(bundle_dir)
    if entry_plist:
        check_entry_plist(entry_plist)


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit("usage: check_settings_resources.py <FLEXingPrefs.bundle dir> [entry.plist]")
    main(sys.argv[1], sys.argv[2] if len(sys.argv) == 3 else None)
