#!/usr/bin/env python3
"""hvsparse packer/unpacker — cross-platform replacement for build/hvsparse.

The iOS app only accepts its own "HVSPARSE" container in
Documents/Machines/Win11.  This script builds one on Windows / macOS / Linux
without compiling the repo:

  pack:   python3 hvsparse.py pack windows11.img windows11.hvsparse
  unpack: python3 hvsparse.py unpack windows11.hvsparse windows11.img

Format (little-endian):
  "HVSPARSE" | u64 logical_size | { u64 offset, u64 length, data }* | u64 0, u64 0
Zero 8 MiB chunks are dropped, so a 32 GB disk whose Windows partition uses
~12 GB packs to roughly that size.
"""
import os
import struct
import sys

MAGIC = b"HVSPARSE"
CHUNK = 8 << 20


def pack(src, dst):
    size = os.path.getsize(src)
    written = 0
    with open(src, "rb") as f, open(dst, "wb") as out:
        out.write(MAGIC)
        out.write(struct.pack("<Q", size))
        off = 0
        while off < size:
            f.seek(off)
            data = f.read(min(CHUNK, size - off))
            if not data:
                break
            if data.count(0) != len(data):
                out.write(struct.pack("<QQ", off, len(data)))
                out.write(data)
                written += len(data)
            off += len(data)
        out.write(struct.pack("<QQ", 0, 0))
    return written


def unpack(src, dst):
    with open(src, "rb") as f:
        if f.read(8) != MAGIC:
            raise SystemExit("not an HVSPARSE file")
        (size,) = struct.unpack("<Q", f.read(8))
        with open(dst, "wb") as out:
            out.truncate(size)          # holes stay holes
            while True:
                rec = f.read(16)
                if len(rec) < 16:
                    raise SystemExit("truncated container")
                off, length = struct.unpack("<QQ", rec)
                if length == 0:
                    break
                if length > CHUNK or off + length > size:
                    raise SystemExit("corrupt record")
                out.seek(off)
                out.write(f.read(length))
            out.flush()
            os.fsync(out.fileno())


def main():
    if len(sys.argv) != 4 or sys.argv[1] not in ("pack", "unpack"):
        print(__doc__)
        raise SystemExit(2)
    cmd, a, b = sys.argv[1:]
    if cmd == "pack":
        n = pack(a, b)
        print(f"packed {n/1e9:.2f} GB of data -> {b} ({os.path.getsize(b)/1e9:.2f} GB file)")
    else:
        unpack(a, b)
        print(f"unpacked -> {b} ({os.path.getsize(b)/1e9:.2f} GB)")


if __name__ == "__main__":
    main()
