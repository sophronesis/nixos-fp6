#!/usr/bin/env python3
"""extract the FP6 abl's UEFI application (LinuxLoader.efi) from abl.elf.

usage: extract_abl.py abl.elf LinuxLoader.efi

abl.elf (factory zip: images/abl.elf) is a 32-bit ARM ELF whose single LOAD
segment holds a UEFI firmware volume (_FVH). inside it, a GUID-defined section
is LZMA-compressed ("lzma alone": props 0x5d, 16 MiB dictionary, 8-byte
size). decompressed, it is a second firmware volume whose only PE32+ image
(AArch64) is LinuxLoader - qualcomm's abl, built by T2M for the FP6.

checked on 16.115 (FP6.QREL.16.115.0, factory zip of 2026-10-09):
  abl.elf          sha256 370c5e27ffd744fb66c0165a14d037bc45d8e03b0d59aed82f2a2f78af643ffe
  LinuxLoader.efi  sha256 d9632a9aaad39c06a85f22d82614003d1a3789243370ffb830faf4046739c84d
"""

import hashlib
import lzma
import struct
import sys


def main():
    src, dst = sys.argv[1], sys.argv[2]
    data = open(src, "rb").read()
    fvh = data.find(b"_FVH")
    if fvh < 0:
        sys.exit("no firmware volume (_FVH) in the input")
    # the lzma stream: first "props 0x5d + 16 MiB dictionary" after the volume header
    lz = data.find(b"\x5d\x00\x00\x00\x01", fvh)
    if lz < 0:
        sys.exit("no lzma stream after the firmware volume header")
    inner = lzma.LZMADecompressor(format=lzma.FORMAT_ALONE).decompress(data[lz:])
    # the PE image: an MZ header whose e_lfanew points at "PE\0\0" with machine AArch64
    pos = 0
    while True:
        mz = inner.find(b"MZ", pos)
        if mz < 0:
            sys.exit("no AArch64 PE image in the decompressed volume")
        pos = mz + 1
        lf = struct.unpack_from("<I", inner, mz + 0x3C)[0]
        if 0 < lf < 0x1000 and inner[mz + lf:mz + lf + 4] == b"PE\0\0" and \
           struct.unpack_from("<H", inner, mz + lf + 4)[0] == 0xAA64:
            break
    pe = mz + lf
    nsec = struct.unpack_from("<H", inner, pe + 6)[0]
    sec = pe + 24 + struct.unpack_from("<H", inner, pe + 20)[0]
    end = 0
    for k in range(nsec):
        rsize, rptr = struct.unpack_from("<II", inner, sec + 40 * k + 16)
        end = max(end, rptr + rsize)
    img = inner[mz:mz + end]
    open(dst, "wb").write(img)
    print(f"{src}: sha256 {hashlib.sha256(data).hexdigest()}")
    print(f"{dst}: {len(img)} bytes, sha256 {hashlib.sha256(img).hexdigest()}")


if __name__ == "__main__":
    main()
