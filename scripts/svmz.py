#!/usr/bin/env python3
"""Pack / unpack SwiftVM sparse compressed disk images (.svmz).

Format (little endian):
  "SVMZ0001" | u64 total_size | u32 chunk_size | u32 chunk_count
  chunk_count x (u64 data_offset | u32 data_length | u32 flags)
  data...
A chunk with data_length 0 is all zeros. flags bit 0 = stored uncompressed,
otherwise the chunk is raw DEFLATE (RFC 1951).
"""
import struct
import sys
import zlib

CHUNK = 1 << 20


def pack(src, dst):
    with open(src, 'rb') as f:
        f.seek(0, 2)
        total = f.tell()
        f.seek(0)
        count = (total + CHUNK - 1) // CHUNK
        entries = []
        blobs = []
        zero = bytes(CHUNK)
        for i in range(count):
            data = f.read(CHUNK)
            if len(data) < CHUNK:
                data = data + bytes(CHUNK - len(data))
            if data == zero:
                entries.append((0, 0, 0))
                blobs.append(b'')
                continue
            c = zlib.compressobj(9, zlib.DEFLATED, -15, 9)
            comp = c.compress(data) + c.flush()
            if len(comp) >= len(data):
                entries.append((0, len(data), 1))
                blobs.append(data)
            else:
                entries.append((0, len(comp), 0))
                blobs.append(comp)
    header = 8 + 8 + 4 + 4 + 16 * count
    off = header
    fixed = []
    for (o, ln, fl), b in zip(entries, blobs):
        fixed.append((off if ln else 0, ln, fl))
        off += ln
    with open(dst, 'wb') as out:
        out.write(b'SVMZ0001')
        out.write(struct.pack('<QII', total, CHUNK, count))
        for e in fixed:
            out.write(struct.pack('<QII', *e))
        for b in blobs:
            out.write(b)
    used = sum(1 for e in fixed if e[1])
    print(f'{src}: {total} bytes, {used}/{count} non-zero chunks -> {off} bytes')


def unpack(src, dst):
    with open(src, 'rb') as f:
        assert f.read(8) == b'SVMZ0001'
        total, chunk, count = struct.unpack('<QII', f.read(16))
        entries = [struct.unpack('<QII', f.read(16)) for _ in range(count)]
        with open(dst, 'wb') as out:
            out.truncate(total)
            for i, (o, ln, fl) in enumerate(entries):
                if ln == 0:
                    continue
                f.seek(o)
                data = f.read(ln)
                if not (fl & 1):
                    data = zlib.decompress(data, -15)
                out.seek(i * chunk)
                out.write(data[:max(0, min(chunk, total - i * chunk))])


if __name__ == '__main__':
    {'pack': pack, 'unpack': unpack}[sys.argv[1]](sys.argv[2], sys.argv[3])
