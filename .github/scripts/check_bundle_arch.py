#!/usr/bin/env python3
"""Verify that a PreferenceLoader bundle contains a usable arm64e slice.

Settings is an arm64e platform binary on A12+ devices. dlopen_preflight()
rejects a bundle that only has an arm64 slice with:

    mach-o file, but is an incompatible architecture (have 'arm64', need 'arm64e')

On iOS 14+ the Settings process uses the *versioned* ptrauth arm64e ABI. An
arm64e slice built by clang 11 uses the old ABI (no CPU_SUBTYPE_PTRAUTH_ABI).
dlopen_preflight accepts it, but loading it into a versioned-ABI process can
abort the whole Settings app. Pass --require-versioned-abi to make that a hard
build failure instead of a warning.

This script reads the Mach-O headers directly so it works on Linux runners
without relying on lipo/otool being installed.
"""

import struct
import sys

CPU_TYPE_ARM64 = 0x0100000C
CPU_SUBTYPE_ARM64E = 2
CPU_SUBTYPE_MASK = 0x00FFFFFF
CPU_SUBTYPE_PTRAUTH_ABI = 0x80000000

FAT_MAGIC = b"\xca\xfe\xba\xbe"
FAT_MAGIC_64 = b"\xca\xfe\xba\xbf"
MH_MAGIC_64 = b"\xcf\xfa\xed\xfe"
MH_CIGAM_64 = b"\xce\xfa\xed\xfe"


def read_slices(data):
    result = []
    if data[:4] in (FAT_MAGIC, FAT_MAGIC_64):
        count = struct.unpack_from(">I", data, 4)[0]
        fat64 = data[:4] == FAT_MAGIC_64
        for index in range(count):
            off = 8 + index * (32 if fat64 else 20)
            cputype, cpusubtype = struct.unpack_from(">II", data, off)
            if fat64:
                offset = struct.unpack_from(">Q", data, off + 8)[0]
            else:
                offset = struct.unpack_from(">I", data, off + 8)[0]
            result.append((
                cputype,
                cpusubtype & CPU_SUBTYPE_MASK,
                bool(cpusubtype & CPU_SUBTYPE_PTRAUTH_ABI),
                offset,
            ))
    elif data[:4] in (MH_MAGIC_64, MH_CIGAM_64):
        cputype, cpusubtype = struct.unpack_from("<II", data, 4)
        result.append((
            cputype,
            cpusubtype & CPU_SUBTYPE_MASK,
            bool(cpusubtype & CPU_SUBTYPE_PTRAUTH_ABI),
            0,
        ))
    else:
        sys.exit("::error::unrecognized Mach-O magic: " + data[:4].hex())
    return result


def main(path, require_versioned_abi):
    with open(path, "rb") as handle:
        data = handle.read()

    found = read_slices(data)
    for cputype, subtype, versioned, offset in found:
        print("slice: cputype=%#x subtype=%d ptrauth_abi=%s offset=%d"
              % (cputype, subtype, versioned, offset))

    arm64e = [item for item in found
              if item[0] == CPU_TYPE_ARM64 and item[1] == CPU_SUBTYPE_ARM64E]
    if not arm64e:
        sys.exit("::error::%s has no arm64e slice; Settings (arm64e) will refuse "
                 "to load it" % path)

    if not any(item[2] for item in arm64e):
        if require_versioned_abi:
            sys.exit("::error::%s has an arm64e slice but it uses the OLD ptrauth "
                     "ABI (CPU_SUBTYPE_PTRAUTH_ABI missing). iOS 14+ Settings is a "
                     "versioned-ABI arm64e process; dlopen of this slice can abort "
                     "the whole Settings app. Build with Xcode clang / clang 12+ "
                     "(macOS runner) instead of Linux clang 11." % path)
        print("::warning::arm64e slice lacks CPU_SUBTYPE_PTRAUTH_ABI; "
              "verify on a real device")
        return

    print("OK: arm64e slice uses the versioned ptrauth ABI (iOS 14+)")


if __name__ == "__main__":
    args = sys.argv[1:]
    require_versioned_abi = "--require-versioned-abi" in args
    paths = [arg for arg in args if not arg.startswith("--")]
    if len(paths) != 1:
        sys.exit("usage: check_bundle_arch.py [--require-versioned-abi] <Mach-O binary>")
    main(paths[0], require_versioned_abi)
