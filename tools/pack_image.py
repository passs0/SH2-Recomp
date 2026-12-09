#!/usr/bin/env python3
"""Pack a Win64 PE into a compact RIMG blob (PE header + non-.text sections, zlib-compressed)."""
import struct
import sys
import zlib


def main():
    if len(sys.argv) != 3:
        raise SystemExit(f"usage: {sys.argv[0]} INPUT.exe OUTPUT.rimg")
    raw_exe = open(sys.argv[1], "rb").read()
    pe_off = struct.unpack_from("<I", raw_exe, 0x3C)[0]
    nsec = struct.unpack_from("<H", raw_exe, pe_off + 6)[0]
    opt_sz = struct.unpack_from("<H", raw_exe, pe_off + 20)[0]
    image_base = struct.unpack_from("<Q", raw_exe, pe_off + 24 + 24)[0]
    sec_off = pe_off + 24 + opt_sz

    header_len = 0x1000
    payload = bytearray(raw_exe[:header_len])
    entries = []
    for i in range(nsec):
        name_b, vs, va, fs, fo, _, _, _, _ = struct.unpack_from("<8sIIIIIIHI", raw_exe, sec_off + 40 * i)
        name = name_b.rstrip(b"\0").decode("ascii", "ignore")
        if name == ".text":
            continue
        n = min(fs, vs)
        if n == 0:
            continue
        off = len(payload)
        payload.extend(raw_exe[fo:fo + n])
        entries.append((image_base + va, n, off))

    comp = zlib.compress(bytes(payload), 6)
    with open(sys.argv[2], "wb") as out:
        out.write(b"RIMG")
        out.write(struct.pack("<IIII", header_len, len(payload), len(comp), len(entries)))
        for va, size, off in entries:
            out.write(struct.pack("<QII", va, size, off))
        out.write(comp)
    print(f"packed {sys.argv[1]} ({len(raw_exe) >> 20} MB) -> {sys.argv[2]} ({len(comp) / (1 << 20):.1f} MB)")


if __name__ == "__main__":
    main()
