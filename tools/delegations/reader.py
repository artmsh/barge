#!/usr/bin/env python3
"""reader.py PATH SECONDS: hold PATH open; every second read it through the held descriptor and through a fresh open, as cat would; print both"""
import os, sys, time
path, secs = sys.argv[1], int(sys.argv[2])
held = os.open(path, os.O_RDONLY); t0 = time.time()
def timed(f):
    s = time.time()
    try: r = f().decode().strip()
    except OSError as e: r = f'error: {e.strerror}'
    return time.time() - s, r
def fresh():
    fd = os.open(path, os.O_RDONLY)
    try: return os.read(fd, 64)
    finally: os.close(fd)
for i in range(secs):
    s = time.time()
    dh, rh = timed(lambda: os.pread(held, 64, 0))
    df, rf = timed(fresh)
    print(f'{s - t0:5.1f} s  held {dh:6.3f} s: {rh:15s} fresh {df:6.3f} s: {rf}', flush=True)
    time.sleep(max(0, 1 - (time.time() - s)))
os.close(held)
