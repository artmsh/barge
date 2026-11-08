#!/usr/bin/env python3
"""Read half a file, fall silent for PAUSE seconds, read the rest; print each phase's time and the whole file's md5."""
import sys, time, hashlib
path, pause = sys.argv[1], float(sys.argv[2])
h = hashlib.md5(); mib = 1 << 20
with open(path, 'rb', buffering=0) as f:
    t0 = time.time()
    for _ in range(128): h.update(f.read(mib))
    t1 = time.time(); print(f'first 128 MiB {t1 - t0:.2f} s, now silent for {pause:.0f} s', flush=True)
    time.sleep(pause)
    t2 = time.time(); h.update(f.read(mib)); t3 = time.time()
    print(f'first READ after the pause took {t3 - t2:.2f} s', flush=True)
    while True:
        chunk = f.read(mib)
        if not chunk: break
        h.update(chunk)
    t4 = time.time(); print(f'rest {t4 - t2:.2f} s, md5 {h.hexdigest()}')
