#!/usr/bin/env python3
"""Read one held macOS NFS descriptor across a separately controlled restart.

Use only a disposable mount/server. This process never restarts the server.
A hard-mounted read may block beyond --seconds; force-unmount the disposable
mount from another terminal to end a reproduced livelock. F_NOCACHE forces
data reads without changing the mount's attribute-cache settings.
"""
import argparse
import fcntl
import os
import sys
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("file")
parser.add_argument("--seconds", type=float, default=60)
args = parser.parse_args()
if sys.platform != "darwin":
    parser.error("requires macOS (Darwin F_NOCACHE)")
if args.seconds <= 0:
    parser.error("--seconds must be positive")

fd = os.open(args.file, os.O_RDONLY)
try:
    fcntl.fcntl(fd, 48, 1)  # Darwin F_NOCACHE
    start = time.monotonic()
    expected = None
    while time.monotonic() - start < args.seconds:
        before = time.monotonic()
        print(f"{before - start:.3f} read started", flush=True)
        data = os.pread(fd, 64, 0)
        elapsed = time.monotonic() - before
        if expected is None:
            expected = data
        if data != expected:
            raise RuntimeError(f"file content changed: {expected!r} -> {data!r}")
        print(f"{time.monotonic() - start:.3f} read completed in {elapsed:.3f}s: {data!r}", flush=True)
        time.sleep(1)
finally:
    os.close(fd)
