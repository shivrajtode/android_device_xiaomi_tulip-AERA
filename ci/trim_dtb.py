#!/usr/bin/env python3
"""Keep only the DTBs for the given Qualcomm msm-id(s) in an Image.gz-dtb (gzip stream + appended DTBs).
usage: trim_dtb.py <Image.gz-dtb> <msm-id> [<msm-id> ...]
The gzip part is copied byte-for-byte; the file is rewritten only if the layout is exactly what we expect
and a tulip (E7T) DTB is among the kept ones."""
import struct
import sys
import zlib


def fdt_root_props(b):
    (_magic, total, off_struct, off_strings, _rsv, _ver, _lastc, _boot, sz_str, _sz_struct) = struct.unpack_from('>10I', b, 0)
    strings = b[off_strings:off_strings + sz_str]
    p, depth, props = off_struct, 0, {}
    while True:
        tok = struct.unpack_from('>I', b, p)[0]
        p += 4
        if tok == 1:
            e = b.index(b'\0', p)
            p = (e + 1 + 3) & ~3
            depth += 1
        elif tok == 2:
            depth -= 1
        elif tok == 3:
            ln, name_off = struct.unpack_from('>II', b, p)
            p += 8
            val = b[p:p + ln]
            p = (p + ln + 3) & ~3
            if depth == 1:
                e = strings.index(b'\0', name_off)
                props[strings[name_off:e].decode()] = val
        elif tok == 9:
            break
    return total, props


def main():
    path = sys.argv[1]
    keep = {int(x) for x in sys.argv[2:]}
    data = open(path, 'rb').read()
    d = zlib.decompressobj(31)
    d.decompress(data)
    tail = d.unused_data
    gz = data[:len(data) - len(tail)]
    dtbs, pos = [], 0
    while pos < len(tail):
        if tail[pos:pos + 4] != b'\xd0\x0d\xfe\xed':
            raise SystemExit("unexpected layout after DTB #%d, leaving file untouched" % len(dtbs))
        total, props = fdt_root_props(tail[pos:])
        raw = props.get('qcom,msm-id', b'')
        ids = struct.unpack('>%dI' % (len(raw) // 4), raw)
        dtbs.append((tail[pos:pos + total], set(ids[0::2])))
        pos += total
    kept = [blob for blob, ids in dtbs if ids & keep]
    if not kept or not any(b'E7T' in blob for blob in kept):
        raise SystemExit("no tulip (E7T) DTB among the kept ones, leaving file untouched")
    new = gz + b''.join(kept)
    open(path, 'wb').write(new)
    print("Image.gz-dtb: kept %d of %d DTBs (msm-id %s); %d -> %d bytes (saved %d)"
          % (len(kept), len(dtbs), sorted(keep), len(data), len(new), len(data) - len(new)))


if __name__ == '__main__':
    main()
