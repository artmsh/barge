#!/usr/bin/env python3
"""Server-side helper for run.py: test data, page-cache control, load samples, local baselines.

srv.py gen DIR                 create the data set below DIR (skips files already the right size)
srv.py evict PATH...           drop PATH's pages from the page cache (posix_fadvise DONTNEED); dirs recurse
srv.py warm PATH...            read PATH fully, so it is in the page cache
srv.py resident PATH...        fraction of PATH's pages in the page cache (mincore), as JSON
srv.py stats PID [PID2]        /proc samples for load deltas, as JSON
srv.py modify FILE             overwrite FILE's first 4 KiB with new bytes, fsync; JSON: new sha256, ms the open waited
srv.py sha FILE                sha256 of FILE
srv.py disk DIR                local baselines: cold sequential read of seq256.bin, cold 4 KiB O_DIRECT random reads of rand1g.bin,
                               256 MiB written and fsynced
srv.py push HOST PORT NBYTES   connect to HOST:PORT (cli.py netlisten) and send NBYTES

Stdlib only; runs on the NAS (Alpine, ARMv7, musl) and the x86_64 Linux hosts. Evicting per file
leaves the rest of the host's cache (production barge, VMs, jellyfin) alone.
"""
import ctypes, hashlib, json, mmap, os, random, socket, sys, time

MIB = 1 << 20
FILES = {"seq256.bin": 256 * MIB, "rand1g.bin": 1024 * MIB, "rand128.bin": 128 * MIB, "wait64.bin": 64 * MIB,
         "mod16.bin": 16 * MIB, "cold16.bin": 16 * MIB}
SMALL_N, SMALL_SZ = 1000, 16 * 1024


def files_of(paths):
    for p in paths:
        if os.path.isdir(p):
            for root, _, names in os.walk(p):
                for n in names:
                    yield os.path.join(root, n)
        else:
            yield p


def gen(d):
    os.makedirs(os.path.join(d, "small"), exist_ok=True)
    rnd = random.Random(0x6a7e)
    for name, size in FILES.items():
        p = os.path.join(d, name)
        if os.path.exists(p) and os.path.getsize(p) == size:
            continue
        with open(p, "wb") as f:
            for _ in range(size // MIB):
                f.write(rnd.randbytes(MIB))
            f.flush(); os.fsync(f.fileno())
    for i in range(SMALL_N):
        p = os.path.join(d, "small", f"f{i:04d}.dat")
        if os.path.exists(p) and os.path.getsize(p) == SMALL_SZ:
            continue
        with open(p, "wb") as f:
            f.write(rnd.randbytes(SMALL_SZ))
    os.sync()
    for root, dirs, names in os.walk(d):
        for n in dirs + names:
            os.chmod(os.path.join(root, n), 0o777 if n in dirs else 0o666)
    os.chmod(d, 0o777)


def evict(paths):
    os.sync()
    for p in files_of(paths):
        fd = os.open(p, os.O_RDONLY)
        try:
            os.fdatasync(fd)
            os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
        finally:
            os.close(fd)


def warm(paths):
    for p in files_of(paths):
        with open(p, "rb", buffering=0) as f:
            while f.read(MIB):
                pass


_libc = ctypes.CDLL(None, use_errno=True)
_libc.mincore.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_char_p]
_libc.mmap.restype = ctypes.c_void_p
# off_t is 64-bit on musl (also ARMv7) and on x86_64 glibc: a c_long offset breaks the 32-bit ABI (EINVAL)
_libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int64]
_libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
WINDOW = 64 * MIB  # map in windows: a 1 GiB file need not fit the NAS's 32-bit address space at once


def resident(paths):
    page = os.sysconf("SC_PAGE_SIZE")
    tot = res = 0
    for p in files_of(paths):
        size = os.path.getsize(p)
        fd = os.open(p, os.O_RDONLY)
        try:
            for off in range(0, size, WINDOW):
                ln = min(WINDOW, size - off)
                addr = _libc.mmap(None, ln, mmap.PROT_READ, mmap.MAP_SHARED, fd, off)
                if addr in (None, ctypes.c_void_p(-1).value):
                    raise OSError(ctypes.get_errno(), "mmap")
                n = (ln + page - 1) // page
                vec = ctypes.create_string_buffer(n)
                rc = _libc.mincore(addr, ln, vec)
                _libc.munmap(addr, ln)
                if rc != 0:
                    raise OSError(ctypes.get_errno(), "mincore")
                res += sum(b & 1 for b in vec.raw)
                tot += n
        finally:
            os.close(fd)
    return res / tot if tot else 0.0


def stats(pids):
    out = {"t": time.time(), "tck": os.sysconf("SC_CLK_TCK")}
    with open("/proc/stat") as f:
        out["cpu"] = [int(x) for x in f.readline().split()[1:]]
    with open("/proc/loadavg") as f:
        out["load"] = float(f.read().split()[0])
    for i, pid in enumerate(pids):
        k = "p" if i == 0 else f"p{i + 1}"
        try:
            with open(f"/proc/{pid}/stat") as f:
                fl = f.read().rsplit(")", 1)[1].split()
            out[k + "_ticks"] = [int(fl[11]), int(fl[12])]  # utime, stime
            with open(f"/proc/{pid}/status") as f:
                for line in f:
                    if line.startswith(("VmHWM", "VmRSS")):
                        out[k + "_" + line.split(":")[0]] = int(line.split()[1])
        except FileNotFoundError:
            out[k + "_gone"] = True
    return out


def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        while b := f.read(MIB):
            h.update(b)
    return h.hexdigest()


def modify(p):
    """The open for writing breaks the delegation's kernel lease: it returns once barge's recall is done."""
    t = time.perf_counter()
    fd = os.open(p, os.O_WRONLY)
    open_s = time.perf_counter() - t
    try:
        os.pwrite(fd, os.urandom(4096), 0)
        os.fsync(fd)
    finally:
        os.close(fd)
    return {"sha": sha(p), "open_ms": 1e3 * open_s}


def disk(d):
    seq = os.path.join(d, "seq256.bin")
    evict([seq])
    t = time.perf_counter()
    warm([seq])
    seq_s = time.perf_counter() - t
    rnd = os.path.join(d, "rand1g.bin")
    evict([rnd])
    size = os.path.getsize(rnd)
    fd = os.open(rnd, os.O_RDONLY | os.O_DIRECT)
    buf = mmap.mmap(-1, 4096)
    lat = []
    rng = random.Random(1)
    end = time.perf_counter() + 5
    while (t0 := time.perf_counter()) < end:
        os.preadv(fd, [buf], rng.randrange(size // 4096) * 4096)
        lat.append(time.perf_counter() - t0)
    os.close(fd)
    lat.sort()
    w = os.path.join(d, ".disk-write.tmp")
    blk = os.urandom(MIB)
    t = time.perf_counter()
    with open(w, "wb", buffering=0) as f:
        for _ in range(256):
            f.write(blk)
        os.fsync(f.fileno())
    write_s = time.perf_counter() - t
    os.unlink(w)
    return {"seq_MBps": 256 * MIB / 1e6 / seq_s, "write_MBps": 256 * MIB / 1e6 / write_s, "rand_iops": len(lat) / 5,
            "rand_p50_ms": 1e3 * lat[len(lat) // 2], "rand_p99_ms": 1e3 * lat[int(len(lat) * 0.99)]}


def push(host, port, n):
    c = socket.create_connection((host, port), timeout=10)
    buf = os.urandom(MIB)
    sent = 0
    while sent < n:
        sent += c.send(buf[: min(MIB, n - sent)])
    c.shutdown(socket.SHUT_WR)
    c.recv(1)
    c.close()


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "gen":
        gen(args[0])
    elif cmd == "evict":
        evict(args)
    elif cmd == "warm":
        warm(args)
    elif cmd == "resident":
        print(json.dumps(resident(args)))
    elif cmd == "stats":
        print(json.dumps(stats(args)))
    elif cmd == "modify":
        print(json.dumps(modify(args[0])))
    elif cmd == "sha":
        print(sha(args[0]))
    elif cmd == "disk":
        print(json.dumps(disk(args[0])))
    elif cmd == "push":
        push(args[0], int(args[1]), int(args[2]))
    else:
        sys.exit(f"unknown command {cmd}")


if __name__ == "__main__":
    main()
