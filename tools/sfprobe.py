import os, socket, sys, time, resource
mode, host, port, path, chunk = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], int(sys.argv[5])
def stat():
    v = [int(x) for x in open('/proc/stat').readline().split()[1:]]
    return sum(v), sum(v) - v[3] - v[4], v[5] + v[6], v[2]
# The NIC: the interfaces whose driver is mvneta. On this NAS the driver's
# interrupt line is named after the interface (eth0), not after the driver,
# so match both.
nics = [i for i in os.listdir('/sys/class/net') if os.path.basename(os.path.realpath(f'/sys/class/net/{i}/device/driver')) == 'mvneta']
def irqs():
    n = 0
    for line in open('/proc/interrupts').read().splitlines()[1:]:
        f = line.split()
        if 'mvneta' in line or (f and f[-1] in nics):
            n += sum(int(x) for x in f[1:] if x.isdigit())
    return n
def softirqs():
    d = {}
    for line in open('/proc/softirqs').read().splitlines()[1:]:
        f = line.split(); d[f[0].rstrip(':')] = sum(int(x) for x in f[1:])
    return d['NET_TX'], d['NET_RX']
def txpkts():
    for line in open('/proc/net/dev'):
        k, _, v = line.partition(':')
        if k.strip() in nics: return int(v.split()[9])
    return 0
fd = os.open(path, os.O_RDONLY); size = os.fstat(fd).st_size
s = socket.create_connection((host, port))
r0 = resource.getrusage(resource.RUSAGE_SELF); t0 = time.monotonic(); s0 = stat(); i0 = irqs(); q0 = softirqs(); p0 = txpkts()
off = 0; calls = 0; short = 0
while off < size:
    want = min(chunk, size - off)
    if mode == 'sendfile':
        n = os.sendfile(s.fileno(), fd, off, want)
    else:
        b = os.pread(fd, want, off); s.sendall(b); n = len(b)
    calls += 1; short += n < want; off += n
t1 = time.monotonic(); r1 = resource.getrusage(resource.RUSAGE_SELF); s1 = stat(); i1 = irqs(); q1 = softirqs(); p1 = txpkts()
tot = s1[0]-s0[0]; busy = s1[1]-s0[1]; irq = s1[2]-s0[2]; sy = s1[3]-s0[3]
mb = size / 1048576; hz = os.sysconf('SC_CLK_TCK')
print(f"{mode:9} {host:14} chunk {chunk:>8}: {mb:.0f} MiB in {calls} calls ({short} short) {t1-t0:5.2f} s {mb/(t1-t0):6.1f} MB/s  user {r1.ru_utime-r0.ru_utime:.2f} sys {r1.ru_stime-r0.ru_stime:.2f} | box busy {100*busy/tot:3.0f}% sys {100*sy/tot:3.0f}% irq+softirq {100*irq/tot:3.0f}% ({irq/hz:.2f} s)")
print(f"{'':9} {'':14} nic {','.join(nics)}: hard irqs {i1-i0} ({(i1-i0)/mb:.1f}/MiB)  NET_TX {q1[0]-q0[0]} ({(q1[0]-q0[0])/mb:.1f}/MiB)  NET_RX {q1[1]-q0[1]} ({(q1[1]-q0[1])/mb:.1f}/MiB)  tx pkts {p1-p0} ({(p1-p0)/mb:.0f}/MiB)")
s.close()
