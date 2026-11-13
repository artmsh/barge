#!/usr/bin/env python3
"""Client-side workloads for run.py, on the Mac (mount_nfs, NFSv4.1) or a Linux client as root (NFSv4.2).

cli.py mount HOST PORT MNT         mount HOST:/ on MNT (rsize 1 MiB, soft); JSON: the rsize/wsize granted
cli.py umount MNT
cli.py rtt HOST PORT               median TCP connect time over 20 connects
cli.py netlisten PORT              accept one connection (from srv.py push), receive until EOF; MB/s
cli.py seq MNT FILE                read FILE whole in 1 MiB reads
cli.py sha MNT FILE                read FILE whole and hash it
cli.py head MNT FILE BYTES         open FILE and read its first BYTES: latency
cli.py rand MNT FILE SECS QD       4 KiB random reads, uncached (F_NOCACHE on macOS, O_DIRECT on Linux), QD threads
cli.py ls MNT DIR                  list DIR and lstat every entry
cli.py readall MNT DIR             open, read and close every file in DIR
cli.py write MNT FILE MIB          write MIB MiB, fsync, close; then unlink (timed apart)
cli.py create MNT DIR N            create N 16 KiB files in a new DIR; then remove them and DIR (timed apart)
cli.py resident MNT FILE           fraction of FILE in this client's page cache (Linux)

Every workload prints one JSON object: its timing, plus the client's NFS counter deltas over the
workload (`ops`: per-op counts; Linux also `rx`: READ reply bytes from mountstats; macOS `ifrx`: en0
received bytes, which includes any other traffic). macOS counters are global to all NFS mounts.
"""
import json, mmap, os, platform, random, re, socket, statistics, subprocess, sys, threading, time, hashlib

MIB = 1 << 20
MAC = platform.system() == "Darwin"
F_NOCACHE = 48


def counters(mnt):
    if MAC:
        out = subprocess.run(["nfsstat", "-c"], capture_output=True, text=True).stdout
        sect = out.split("NFSv4 Operation Counts:", 1)[1].splitlines()
        ops, names = {}, None
        for line in sect:
            f = line.split()
            if not f:
                continue
            if line.rstrip().endswith(":"):  # the next table: keep the 4.0, 4.1 and callback operation counts only
                if "Operation Counts" not in line:
                    break
                continue
            if all(x.isdigit() for x in f) and names:
                ops.update(zip(names, map(int, f)))
                names = None
            elif not any(x.isdigit() for x in f):
                names = f
        ib = subprocess.run(["netstat", "-ibn", "-I", "en0"], capture_output=True, text=True).stdout.splitlines()
        hdr = ib[0].split()
        row = next(l.split() for l in ib[1:] if "<Link#" in l)
        return {"ops": ops, "ifrx": int(row[hdr.index("Ibytes")])}
    with open("/proc/self/mountstats") as f:
        text = f.read()
    sect = None
    for block in text.split("device ")[1:]:
        if f" mounted on {mnt} with fstype nfs" in block.splitlines()[0]:
            sect = block
    ops, rx = {}, 0
    if sect:
        on = False
        for line in sect.splitlines():
            line = line.strip()
            if line.startswith("per-op statistics"):
                on = True
                continue
            if on and ":" in line:
                name, vals = line.split(":", 1)
                v = vals.split()
                if len(v) >= 5 and v[0].isdigit():
                    ops[name] = int(v[0])
                    if name in ("READ", "READ_PLUS"):
                        rx += int(v[4])
    return {"ops": ops, "rx": rx}


def delta(a, b):
    d = {k: b["ops"].get(k, 0) - a["ops"].get(k, 0) for k in b["ops"]}
    out = {"ops": {k: v for k, v in d.items() if v}}
    for k in ("ifrx", "rx"):
        if k in a:
            out[k] = b[k] - a[k]
    return out


def measured(mnt, fn):
    a = counters(mnt)
    r = fn()
    r.update(delta(a, counters(mnt)))
    return r


def mount(host, port, mnt):
    os.makedirs(mnt, exist_ok=True)
    if MAC:
        # namedattr as on the production Macs: the xattr every new file gets (com.apple.provenance) is a named
        # attribute, not a ._ AppleDouble file (66 against 116 ms per created file over Wi-Fi)
        cmd = ["mount_nfs", "-o", f"vers=4.1,port={port},rsize=1048576,wsize=1048576,soft,namedattr", f"{host}:/", mnt]
    else:
        cmd = ["mount", "-t", "nfs", "-o", f"vers=4.2,port={port},rsize=1048576,wsize=1048576,soft,timeo=100,retrans=3", f"{host}:/", mnt]
    t = time.perf_counter()
    subprocess.run(cmd, check=True, timeout=60)
    secs = time.perf_counter() - t
    if MAC:
        m = subprocess.run(["nfsstat", "-m", mnt], capture_output=True, text=True).stdout
    else:
        m = next(l for l in open("/proc/self/mounts") if f" {mnt} " in l)
    sizes = dict(re.findall(r"\b([rw]size)=(\d+)", m))
    return {"secs": secs, **{k: int(v) for k, v in sizes.items()}}


def umount(mnt):
    r = subprocess.run(["umount", mnt], capture_output=True, text=True, timeout=120)
    if r.returncode:
        subprocess.run(["umount", "-f", mnt], capture_output=True, timeout=120)
    return {"rc": r.returncode, "err": r.stderr.strip()}


def rtt(host, port):
    ts = []
    for _ in range(20):
        t = time.perf_counter()
        s = socket.create_connection((host, port), timeout=5)
        ts.append(time.perf_counter() - t)
        s.close()
        time.sleep(0.02)
    return {"rtt_ms": 1e3 * statistics.median(ts), "rtt_min_ms": 1e3 * min(ts)}


def netlisten(port):
    """The server connects out to us, so a firewall in front of the server needs no hole for the baseline."""
    ls_ = socket.socket()
    ls_.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls_.bind(("0.0.0.0", port))
    ls_.listen(1)
    ls_.settimeout(60)
    print("listening", flush=True)
    s, _ = ls_.accept()
    s.settimeout(60)
    n, t = 0, time.perf_counter()
    while b := s.recv(MIB):
        n += len(b)
    secs = time.perf_counter() - t
    s.close()
    return {"bytes": n, "secs": secs, "MBps": n / 1e6 / secs}


def seq(path):
    n, t = 0, time.perf_counter()
    with open(path, "rb", buffering=0) as f:
        while b := f.read(MIB):
            n += len(b)
    secs = time.perf_counter() - t
    return {"bytes": n, "secs": secs, "MBps": n / 1e6 / secs}


def sha(path):
    h, n, t = hashlib.sha256(), 0, time.perf_counter()
    with open(path, "rb", buffering=0) as f:
        while b := f.read(MIB):
            h.update(b)
            n += len(b)
    return {"bytes": n, "secs": time.perf_counter() - t, "sha": h.hexdigest()}


def head(path, nbytes):
    t = time.perf_counter()
    with open(path, "rb", buffering=0) as f:
        b = f.read(nbytes)
    return {"secs": time.perf_counter() - t, "bytes": len(b)}


def rand(path, secs, qd):
    size = os.path.getsize(path)
    lats, lock = [], threading.Lock()
    end = time.perf_counter() + secs

    def worker(seed):
        if MAC:
            import fcntl
            fd = os.open(path, os.O_RDONLY)
            fcntl.fcntl(fd, F_NOCACHE, 1)
        else:
            fd = os.open(path, os.O_RDONLY | os.O_DIRECT)
        buf = mmap.mmap(-1, 4096)
        rng, mine = random.Random(seed), []
        while (t0 := time.perf_counter()) < end:
            os.preadv(fd, [buf], rng.randrange(size // 4096) * 4096)
            mine.append(time.perf_counter() - t0)
        os.close(fd)
        with lock:
            lats.extend(mine)

    th = [threading.Thread(target=worker, args=(i + 1,)) for i in range(qd)]
    t = time.perf_counter()
    for x in th:
        x.start()
    for x in th:
        x.join()
    wall = time.perf_counter() - t
    lats.sort()
    return {"secs": wall, "n": len(lats), "iops": len(lats) / wall,
            "p50_ms": 1e3 * lats[len(lats) // 2], "p99_ms": 1e3 * lats[int(len(lats) * 0.99)]}


def ls(d):
    t = time.perf_counter()
    names = os.listdir(d)
    for n in names:
        os.lstat(os.path.join(d, n))
    secs = time.perf_counter() - t
    return {"secs": secs, "n": len(names), "per_ms": 1e3 * secs / len(names)}


def readall(d):
    names = sorted(os.listdir(d))
    n, t = 0, time.perf_counter()
    for name in names:
        with open(os.path.join(d, name), "rb", buffering=0) as f:
            while b := f.read(MIB):
                n += len(b)
    secs = time.perf_counter() - t
    return {"secs": secs, "n": len(names), "bytes": n, "per_ms": 1e3 * secs / len(names), "MBps": n / 1e6 / secs}


def write(path, mib):
    block = os.urandom(MIB)
    t = time.perf_counter()
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    for i in range(mib):
        os.write(fd, block[i % 256:] + block[: i % 256])
    os.fsync(fd)
    os.close(fd)
    secs = time.perf_counter() - t
    t = time.perf_counter()
    os.unlink(path)
    return {"secs": secs, "MBps": mib * MIB / 1e6 / secs, "unlink_s": time.perf_counter() - t}


def create(d, n):
    block = os.urandom(16 * 1024)
    t = time.perf_counter()
    os.mkdir(d)
    for i in range(n):
        fd = os.open(os.path.join(d, f"c{i:04d}"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
        os.write(fd, block)
        os.close(fd)
    secs = time.perf_counter() - t
    t = time.perf_counter()
    for i in range(n):
        os.unlink(os.path.join(d, f"c{i:04d}"))
    os.rmdir(d)
    rm = time.perf_counter() - t
    return {"secs": secs, "n": n, "per_ms": 1e3 * secs / n, "rm_s": rm, "rm_per_ms": 1e3 * rm / n}


def resident(path):
    import ctypes
    libc = ctypes.CDLL(None, use_errno=True)
    libc.mmap.restype = ctypes.c_void_p
    libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_long]
    libc.mincore.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_char_p]
    size = os.path.getsize(path)
    fd = os.open(path, os.O_RDONLY)
    addr = libc.mmap(None, size, mmap.PROT_READ, mmap.MAP_SHARED, fd, 0)
    n = (size + 4095) // 4096
    vec = ctypes.create_string_buffer(n)
    libc.mincore(addr, size, vec)
    os.close(fd)
    return {"resident": sum(b & 1 for b in vec.raw) / n}


def main():
    cmd, a = sys.argv[1], sys.argv[2:]
    if cmd == "mount":
        r = mount(a[0], int(a[1]), a[2])
    elif cmd == "umount":
        r = umount(a[0])
    elif cmd == "rtt":
        r = rtt(a[0], int(a[1]))
    elif cmd == "netlisten":
        r = netlisten(int(a[0]))
    elif cmd == "resident":
        r = resident(os.path.join(a[0], a[1]))
    else:
        mnt, p = a[0], os.path.join(a[0], a[1])
        fn = {"seq": lambda: seq(p), "sha": lambda: sha(p), "head": lambda: head(p, int(a[2])),
              "rand": lambda: rand(p, float(a[2]), int(a[3])), "ls": lambda: ls(p), "readall": lambda: readall(p),
              "write": lambda: write(p, int(a[2])), "create": lambda: create(p, int(a[2]))}[cmd]
        r = measured(mnt, fn)
    print(json.dumps(r))


if __name__ == "__main__":
    main()
