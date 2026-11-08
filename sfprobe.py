import os, socket, sys, time, resource
mode, host, port, path, chunk = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], int(sys.argv[5])
def stat():
    v = [int(x) for x in open('/proc/stat').readline().split()[1:]]
    return sum(v), sum(v) - v[3] - v[4], v[5] + v[6], v[2]
fd = os.open(path, os.O_RDONLY); size = os.fstat(fd).st_size
s = socket.create_connection((host, port))
r0 = resource.getrusage(resource.RUSAGE_SELF); t0 = time.monotonic(); s0 = stat()
off = 0; calls = 0; short = 0
while off < size:
    want = min(chunk, size - off)
    if mode == 'sendfile':
        n = os.sendfile(s.fileno(), fd, off, want)
    else:
        b = os.pread(fd, want, off); s.sendall(b); n = len(b)
    calls += 1; short += n < want; off += n
t1 = time.monotonic(); r1 = resource.getrusage(resource.RUSAGE_SELF); s1 = stat()
tot = s1[0]-s0[0]; busy = s1[1]-s0[1]; irq = s1[2]-s0[2]; sy = s1[3]-s0[3]
print(f"{mode:9} {host:14} chunk {chunk:>8}: {size/1048576:.0f} MiB in {calls} calls ({short} short) {t1-t0:5.2f} s {size/1048576/(t1-t0):6.1f} MB/s  user {r1.ru_utime-r0.ru_utime:.2f} sys {r1.ru_stime-r0.ru_stime:.2f} | box busy {100*busy/tot:3.0f}% sys {100*sy/tot:3.0f}% irq+softirq {100*irq/tot:3.0f}%")
s.close()
