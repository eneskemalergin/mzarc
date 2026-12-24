"""Prints how many bytes of a file are arrays: Base64 text in an mzML, chunks in an archive.

    python3 -I bench/arrays.py FILE

The rest of an mzML is its text and numbers, and the rest of an archive what those became. The records of
an archive are read here without mzarc's code, from their layout alone.
"""

import mmap
import struct
import sys

HEADER = 32
BLOCK = 0x80


def in_mzml(data):
    total, start = 0, data.find(b"<binary>")
    while start >= 0:
        end = data.find(b"<", start + 8)
        total += end - start - 8
        start = data.find(b"<binary>", end)
    return total


def in_archive(data):
    total, at = 0, HEADER
    while data[at] != 0:
        if data[at] == BLOCK:
            at += 21 + struct.unpack_from("<I", data, at + 17)[0]
        else:
            size = 10 + struct.unpack_from("<I", data, at + 6)[0]
            total, at = total + size, at + size
    if at + 1 != len(data):
        raise SystemExit("error: the records do not end where the archive does")
    return total


if __name__ == "__main__":
    with open(sys.argv[1], "rb") as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as data:
        print(in_archive(data) if data[:4] == b"MZAR" else in_mzml(data))
