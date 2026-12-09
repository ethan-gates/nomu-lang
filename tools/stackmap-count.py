#!/usr/bin/env python3
# Count the GC frame table's functions and stops (statepoints) in a Mach-O binary or object: its records
# section `__TEXT,__nomu_frmrec` holds one self-describing record per function (layout:
# src/llvmpasses/GCFrameTable.cpp). Usage: stackmap-count.py <binary or object>
import struct, subprocess, sys
path = sys.argv[1]
out = subprocess.run(["otool", "-l", path], capture_output=True, text=True).stdout.split("\n")
sizes = {}
for i, l in enumerate(out):
    p = l.split()
    if len(p) == 2 and p[0] == "sectname" and p[1] in ("__nomu_frmrec", "__nomu_frmdir"):
        sec = {}
        for j in range(i, i + 10):
            q = out[j].split()
            if q and q[0] in ("size", "offset"): sec[q[0]] = int(q[1], 16) if q[0] == "size" else int(q[1])
        sizes[p[1]] = sec
rec = sizes.get("__nomu_frmrec")
if not rec:
    print("no frame table"); sys.exit(0)
data = open(path, "rb").read()[rec["offset"]:rec["offset"] + rec["size"]]
pos, funcs, stops, locs = 0, 0, 0, 0
while pos + 16 <= len(data):
    n = struct.unpack_from("<H", data, pos + 14)[0]
    size = 16 + 8 * n
    for k in range(n):
        shaped, roots = struct.unpack_from("<HH", data, pos + 16 + 8 * k + 4)
        size += 8 * (shaped + roots); locs += shaped + roots
    funcs += 1; stops += n
    pos += (size + 3) & ~3
dirbytes = sizes.get("__nomu_frmdir", {}).get("size", 0)
print(f"functions={funcs} stops={stops} locations={locs} record_bytes={rec['size']} directory_bytes={dirbytes}")
