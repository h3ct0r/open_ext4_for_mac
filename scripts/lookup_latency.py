#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""How long a lookup waits while large writes are in flight.

Makes a fresh ext4 image, lets the installed extension mount it, and times
lookups of names that do not exist -- each one reaches the extension, since
there is nothing for the kernel to have cached -- first on the idle volume,
then while WRITERS threads each write SIZE_MIB in 1 MiB calls.

    python3 scripts/lookup_latency.py [writers] [size_mib] [--other]

--other times the lookups on a second, idle volume instead. Slow there too
means the wait is outside this volume's executor; fast there means it is the
executor (docs/ARCHITECTURE.md, Serialisation). Needs mke2fs on PATH.
"""
import os
import subprocess
import sys
import tempfile
import threading
import time

args = [a for a in sys.argv[1:] if not a.startswith("--")]
writers = int(args[0]) if args else 4
size_mib = int(args[1]) if len(args) > 1 else 256
use_other = "--other" in sys.argv

work = tempfile.mkdtemp(prefix="lookup-latency.")
attached = []


def attach(name, mib):
    img = f"{work}/{name}.img"
    subprocess.run(["dd", "if=/dev/zero", f"of={img}", "bs=1048576", "count=0",
                    f"seek={mib}"], check=True, stderr=subprocess.DEVNULL)
    subprocess.run(["mke2fs", "-q", "-F", "-t", "ext4", "-L", f"{name}{os.getpid()}", img],
                   check=True)
    out = subprocess.run(["hdiutil", "attach", "-imagekey",
                          "diskimage-class=CRawDiskImage", img],
                         check=True, capture_output=True, text=True).stdout
    dev, mnt = out.split()[0], out.strip().split("\t")[-1].strip()
    attached.append(dev)
    if not mnt.startswith("/Volumes/"):
        sys.exit(f"{name}: the extension did not mount it:\n{out}")
    return mnt


def probe(where, tag, seconds, stop=None):
    lat, i = [], 0
    end = time.monotonic() + seconds
    while time.monotonic() < end and not (stop and stop.is_set()):
        t = time.monotonic()
        try:
            os.stat(f"{where}/absent-{tag}-{i}")
        except FileNotFoundError:
            pass
        lat.append((time.monotonic() - t) * 1000)
        i += 1
        time.sleep(0.01)
    return sorted(lat)


def report(tag, lat):
    q = lambda f: lat[min(len(lat) - 1, int(f * len(lat)))]
    print(f"{tag:5s} n={len(lat):5d}  p50={q(.5):7.1f} ms  p90={q(.9):7.1f} ms  "
          f"p99={q(.99):7.1f} ms  max={lat[-1]:7.1f} ms", flush=True)


def write(mnt, k):
    chunk = os.urandom(1 << 20)
    with open(f"{mnt}/big{k}.bin", "wb", buffering=0) as f:
        for _ in range(size_mib):
            f.write(chunk)
        os.fsync(f.fileno())


try:
    busy = attach("busy", writers * size_mib + 512)
    where = attach("idle", 64) if use_other else busy
    time.sleep(1)
    report("idle", probe(where, "idle", 5))

    threads = [threading.Thread(target=write, args=(busy, k)) for k in range(writers)]
    stop = threading.Event()
    t0 = time.monotonic()
    for t in threads:
        t.start()
    threading.Thread(target=lambda: ([t.join() for t in threads], stop.set())).start()
    report("busy", probe(where, "busy", 3600, stop))
    secs = time.monotonic() - t0
    print(f"wrote {writers * size_mib} MiB in {secs:.1f} s "
          f"({writers * size_mib / secs:.1f} MiB/s)")
finally:
    for dev in attached:
        subprocess.run(["hdiutil", "detach", dev], capture_output=True)
    subprocess.run(["rm", "-rf", work])
