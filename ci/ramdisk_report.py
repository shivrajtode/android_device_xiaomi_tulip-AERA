#!/usr/bin/env python3
"""Static sanity report of a recovery ramdisk directory (and optionally the boot image).
usage: ramdisk_report.py <ramdisk_root> [recovery.img]"""
import collections
import os
import re
import struct
import subprocess
import sys
import zlib

root = sys.argv[1]
idx = collections.defaultdict(list)
for dp, _, fns in os.walk(root):
    for f in fns:
        idx[f].append(os.path.join(dp, f))


def is_elf(p):
    try:
        with open(p, 'rb') as f:
            return f.read(4) == b'\x7fELF'
    except OSError:
        return False


def needed(p):
    out = subprocess.run(['readelf', '-d', p], capture_output=True, text=True).stdout
    return re.findall(r'NEEDED.*\[(.+?)\]', out)


print("=== MISSING SHARED LIBS (per executable, transitive) ===")
entries = []
for d in ('system/bin', 'vendor/bin', 'system/xbin'):
    for dp, _, fns in os.walk(os.path.join(root, d)):
        entries += [os.path.join(dp, f) for f in fns if is_elf(os.path.join(dp, f)) and not os.path.islink(os.path.join(dp, f))]
bad = 0
for e in sorted(entries):
    seen, stack, miss = set(), [e], set()
    while stack:
        p = stack.pop()
        if p in seen:
            continue
        seen.add(p)
        for n in needed(p):
            c = idx.get(n)
            if c:
                stack.append(c[0])
            else:
                miss.add(n)
    if miss:
        bad += 1
        print("  %-34s <- %s" % (os.path.relpath(e, root), ", ".join(sorted(miss))[:150]))
print("  executables checked: %d, with missing libs: %d" % (len(entries), bad))

print("=== SERVICES WHOSE BINARY IS MISSING ===")
miss_svc = 0
for dp, _, fns in os.walk(root):
    for f in fns:
        if f.endswith('.rc'):
            for line in open(os.path.join(dp, f), errors='replace'):
                m = re.match(r'\s*service\s+(\S+)\s+(/\S+)', line)
                if m and not os.path.exists(root + m.group(2)):
                    miss_svc += 1
                    print("  %-28s %-40s (%s)" % (m.group(1), m.group(2), f))
print("  missing: %d" % miss_svc)

print("=== KEY FILES ===")
for k in ('init', 'system/bin/init', 'system/bin/recovery', 'system/bin/aera', 'system/bin/adbd', 'system/etc/recovery.fstab',
          'system/etc/twrp.flags', 'prop.default', 'init.rc', 'init.recovery.qcom.rc', 'lib64/libincfs.so', 'system/lib64/libincfs.so'):
    p = os.path.join(root, k)
    print("  %-30s %s" % (k, ("%d bytes" % os.path.getsize(p)) if os.path.exists(p) else "MISSING"))
pp = os.path.join(root, 'prop.default')
if os.path.exists(pp):
    for line in open(pp, errors='replace'):
        if re.match(r'(ro\.build\.version\.(release|security_patch)|ro\.vendor\.build\.security_patch|ro\.boot\.dynamic|ro\.secure|ro\.hardware\.)', line):
            print("  " + line.strip())

if len(sys.argv) > 2 and os.path.exists(sys.argv[2]):
    img = open(sys.argv[2], 'rb').read()
    ksz, kaddr, rsz, raddr, _s, _sa, taddr, page, hv, osv = struct.unpack_from('<10I', img, 8)
    print("=== BOOT IMAGE ===")
    print("  size %d, page %d, header v%d, kernel %d, ramdisk %d, os %d.%d.%d patch %d-%02d" % (
        len(img), page, hv, ksz, rsz, (osv >> 25) & 0x7f, (osv >> 18) & 0x7f, (osv >> 11) & 0x7f, ((osv & 0x7ff) >> 4) + 2000, osv & 0xf))
    print("  cmdline: " + img[64:576].split(b'\0')[0].decode(errors='replace'))
    k = img[page:page + ksz]
    d = zlib.decompressobj(31)
    d.decompress(k)
    tail, n, pos, ids = d.unused_data, 0, 0, collections.Counter()
    while pos + 8 <= len(tail) and tail[pos:pos + 4] == b'\xd0\x0d\xfe\xed':
        pos += struct.unpack_from('>I', tail, pos + 4)[0]
        n += 1
    print("  kernel: gzip %d bytes + %d appended DTBs (%d bytes)" % (ksz - len(tail), n, len(tail)))
