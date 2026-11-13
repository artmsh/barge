#!/usr/bin/env python3
"""Benchmark one barge per host (nas, pc, laptop-asus, laptop-mbp) from this Mac (Wi-Fi, NFSv4.1) and from a
wired Linux client (NFSv4.2): laptop-mbp for nas, pc and laptop-asus; pc for laptop-mbp.

run.py deploy                     copy barge and srv.py to each server, cli.py to the wired clients, make the data set
run.py start                      start a bench barge on each server, on a port its firewall already admits from the LAN
run.py matrix OUT.jsonl REPS [S:C,...]  the workload matrix, servers interleaved within each repetition (or only those pairs)
run.py wait OUT.jsonl REPS SECS   read-after-wait: cache, read, modify on the server, idle SECS, read again
run.py stop                       unmount every client, then stop the bench barges
run.py report OUT.jsonl...        print the tables

No firewall is changed: pc (ufw) and laptop-asus (nixos-fw) serve on a port their rules admit and nothing listens on
(pc 54050, laptop-asus 8920, Jellyfin's disabled HTTPS port); the TCP baseline runs server -> client (srv.py push to
cli.py netlisten), the direction of READ data, so it needs no inbound hole either.
The bench barge is BIN on each server: WORKERS 4, SLOTS 64, LEASE 90, WRITABLE, SQUASH 501:1000,
LOG 0, DELEGATIONS 1, CLIENTS limited to the three clients. It runs as root (kernel handles, delegations).
The NAS's production barge on 2049 is left alone; its CPU is sampled as background. Caches are evicted per
file (srv.py evict), never with drop_caches.
"""
import json, os, re, shlex, statistics, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
SCRATCH = os.environ.get("BM_SCRATCH", "/tmp/barge-bm")
CM = ["-o", "ControlMaster=auto", "-o", "ControlPath=~/.ssh/cm-bbm-%C", "-o", "ControlPersist=60m",
      "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]
BINS = os.environ.get("BM_BINS", f"{SCRATCH}/bin")
ASUS_PY = os.environ.get("BM_ASUS_PY", "/nix/store/lb41b0anx1f98y9y5s9mdv97gjgsq740-python3-3.14.7/bin/python3")
MAC_IP = "192.168.88.42"

SERVERS = {
    "nas": dict(ssh="nas-root", ip="192.168.88.22", bin="barge-arm", base="/mnt/HD/HD_a2/Public/barge-bench/bm",
                py="python3", sudo="", port=20490, prod="/usr/local/bin/barge 2049"),
    "pc": dict(ssh="pc", ip="192.168.88.20", bin="barge-x86", base="/var/tmp/barge-bm", py="python3", sudo="sudo",
               port=54050),
    "laptop-asus": dict(ssh="laptop-asus", ip="192.168.88.33", bin="barge-x86", base="/var/tmp/barge-bm",
                        py=ASUS_PY, sudo="", port=8920),
    "laptop-mbp": dict(ssh="laptop-mbp", ip="192.168.88.30", bin="barge-x86", base="/var/tmp/barge-bm",
                       py="python3", sudo="", port=20490),
}
# Each server's wired client sits on the gigabit LAN and serves nothing at the time. Until 2026-11-11 13:37 the
# segment behind ac3 (the Mac's Wi-Fi, pc) hung off a 100 Mbit/s uplink (a cable with a broken pair); pc-lo is
# pc's own client over loopback, barge on pc without a network. The first entry is the read-after-wait client.
# From 2026-11-12 pc and laptop-mbp sit on the switch at 1G (NAS -> pc 110 MB/s raw TCP) and ac3's uplink is its ether2 at 1G.
WIRED = {"nas": ["pc"], "pc": ["laptop-asus", "pc-lo"], "laptop-asus": ["pc"], "laptop-mbp": ["laptop-asus"]}
CLIENT_IPS = {"mac": MAC_IP, "laptop-mbp": "192.168.88.30", "laptop-asus": "192.168.88.33", "pc": "192.168.88.20",
              "pc-lo": "127.0.0.1"}
CLI_DIR = "/var/tmp/barge-bm-cli"
# netlisten port per client: pc's ufw admits 9501 from the LAN, laptop-asus' nixos-fw admits 8096 (Jellyfin is on 80)
LISTEN = {"mac": 20491, "laptop-mbp": 20491, "pc": 9501, "pc-lo": 9501, "laptop-asus": 8096}
CLIENT_SSH = {"pc-lo": "pc"}
CLIENT_PY = {"laptop-asus": ASUS_PY}
# BM_SKIP=a,b leaves unreachable servers out of every command
ORDER = [s for s in ["nas", "pc", "laptop-asus", "laptop-mbp"] if s not in os.environ.get("BM_SKIP", "").split(",")]


def sh(host, cmd, timeout=600, check=True):
    r = subprocess.run(["ssh", *CM, host, cmd], capture_output=True, text=True, timeout=timeout)
    if check and r.returncode:
        raise RuntimeError(f"{host}: {cmd}: rc={r.returncode} {r.stderr.strip()[-400:]}")
    return r.stdout


def srv(s, *args, timeout=900):
    h = SERVERS[s]
    cmd = f"{h['sudo']} {h['py']} {h['base']}/srv.py " + " ".join(shlex.quote(a) for a in args)
    return sh(h["ssh"], cmd, timeout=timeout)


def xp(s, name):
    return f"{SERVERS[s]['base']}/x/{name}"


def cli(c, *args, timeout=600):
    args = [str(a) for a in args]
    if c == "mac":
        r = subprocess.run(["python3", f"{HERE}/cli.py", *args], capture_output=True, text=True, timeout=timeout)
    else:
        h = CLIENT_SSH.get(c, c)
        su = "sudo " if h == "pc" else ""
        r = subprocess.run(["ssh", *CM, h, f"{su}{CLIENT_PY.get(c, 'python3')} {CLI_DIR}/cli.py " + " ".join(shlex.quote(a) for a in args)],
                           capture_output=True, text=True, timeout=timeout)
    if r.returncode:
        raise RuntimeError(f"{c}: cli {' '.join(args)}: {r.stderr.strip()[-600:]}")
    return json.loads(r.stdout.strip().splitlines()[-1])


def mnt(s, c, tag=""):
    return f"{SCRATCH}/mnt/{s}{tag}" if c == "mac" else f"/mnt/barge-bm-{s}{tag}{'-lo' if c.endswith('-lo') else ''}"


def addr(s, c):
    return "127.0.0.1" if c.endswith("-lo") else SERVERS[s]["ip"]


def clients_of(s):
    return ["mac", *WIRED[s]]


def pid_of(s):
    return sh(SERVERS[s]["ssh"], f"cat {SERVERS[s]['base']}/barge.pid").strip()


def prod_pid(s):
    p = SERVERS[s].get("prod")
    if not p:
        return ""
    out = sh(SERVERS[s]["ssh"], "ps -o pid,args 2>/dev/null || ps ax -o pid,args")
    for line in out.splitlines():
        f = line.strip().split(None, 1)
        if len(f) == 2 and f[1].startswith(p):
            return f[0]
    return ""


_pids = {}


def stats(s):
    if s not in _pids:
        _pids[s] = (pid_of(s), prod_pid(s))
    p, q = _pids[s]
    h = SERVERS[s]
    cmd = (f"{h['sudo']} sh -c 'cat /proc/uptime; echo ==; head -1 /proc/stat; echo ==; cat /proc/loadavg; echo ==; "
           f"cat /proc/{p}/stat; echo ==; grep -E \"VmHWM|VmRSS\" /proc/{p}/status; echo ==; "
           + (f"cat /proc/{q}/stat" if q else "true") + "; echo ==; cat /proc/[0-9]*/stat 2>/dev/null; true'")  # a process that exits mid-glob fails cat
    parts = sh(h["ssh"], cmd).split("==\n")
    st = lambda line: [int(x) for x in line.rsplit(")", 1)[1].split()[11:13]]
    out = {"up": float(parts[0].split()[0]), "cpu": [int(x) for x in parts[1].split()[1:9]],
           "load": float(parts[2].split()[0]), "p": st(parts[3])}
    out.update({k: int(v) for k, v in re.findall(r"(VmHWM|VmRSS):\s+(\d+)", parts[4])})
    if q and parts[5].strip():
        out["q"] = st(parts[5])
    procs = {}
    for line in parts[6].splitlines():
        m = re.match(r"(\d+) \((.*)\) (.*)", line)
        if m:
            f = m.group(3).split()
            procs[int(m.group(1))] = (m.group(2), int(f[11]) + int(f[12]))
    out["procs"] = procs
    out["pid"] = int(p)
    return out


def load(a, b, secs):
    """Server load over the workload: barge CPU seconds and % of the workload's wall time; host busy/iowait/softirq %."""
    tck = 100.0
    ct = [y - x for x, y in zip(a["cpu"], b["cpu"])]
    tot = sum(ct) or 1
    bu, bs = (b["p"][0] - a["p"][0]) / tck, (b["p"][1] - a["p"][1]) / tck
    r = {"barge_usr_s": bu, "barge_sys_s": bs, "barge_cpu_pct": 100 * (bu + bs) / secs if secs else None,
         "host_busy_pct": 100 * (tot - ct[3] - ct[4]) / tot, "host_iowait_pct": 100 * ct[4] / tot,
         "host_softirq_pct": 100 * ct[6] / tot, "load1": b["load"], "VmHWM_kB": b.get("VmHWM"), "VmRSS_kB": b.get("VmRSS")}
    if "q" in a and "q" in b:
        r["prod_cpu_s"] = (sum(b["q"]) - sum(a["q"])) / tck
    if "procs" in a and "procs" in b:
        # Every other process's CPU over the workload, % of one core (softirq not billed to a process is apart)
        d = sorted(((t - a["procs"].get(pid, (None, t))[1], name) for pid, (name, t) in b["procs"].items()
                    if pid != b["pid"]), reverse=True)
        other = sum(x for x, _ in d if x > 0) / tck
        r["other_cpu_pct"] = 100 * other / secs if secs else None
        r["other_top"] = [f"{n}:{x / tck:.2f}s" for x, n in d[:3] if x > 0]
    return r


QUIET = {"nas": 8.0, "laptop-asus": 15.0, "pc": 5.0, "laptop-mbp": 8.0}  # host busy % allowed before a workload starts


def quiet(s, limit_s=180):
    """Wait until the server's CPU is idle over 2 s (busy % below QUIET[s]); returns (busy %, seconds waited)."""
    t0, busy = time.time(), None
    h = SERVERS[s]
    while True:
        o = sh(h["ssh"], "head -1 /proc/stat; sleep 2; head -1 /proc/stat").splitlines()
        a, b = ([int(x) for x in l.split()[1:9]] for l in o[:2])
        d = [y - x for x, y in zip(a, b)]
        busy = 100 * (sum(d) - d[3] - d[4]) / (sum(d) or 1)
        if busy < QUIET[s] or time.time() - t0 > limit_s:
            return busy, time.time() - t0
        time.sleep(3)


class Out:
    def __init__(self, path):
        self.f = open(path, "a")

    def emit(self, **rec):
        rec["ts"] = time.strftime("%Y-%m-%dT%H:%M:%S")
        self.f.write(json.dumps(rec) + "\n")
        self.f.flush()
        brief = {k: (round(v, 3) if isinstance(v, float) else v) for k, v in rec.items()
                 if k in ("rep", "server", "client", "w", "secs", "MBps", "iops", "p50_ms", "p99_ms", "per_ms",
                          "barge_cpu_pct", "host_busy_pct", "host_iowait_pct", "srv_resident", "err", "ok")}
        print(json.dumps(brief), flush=True)


def wifi():
    if sys.platform != "darwin":
        return {}
    t = subprocess.run(["system_profiler", "SPAirPortDataType"], capture_output=True, text=True).stdout
    cur = t.split("Current Network Information:", 1)[-1][:800]
    sig = re.search(r"Signal / Noise: (-?\d+) dBm / (-?\d+) dBm", cur)
    rate = re.search(r"Transmit Rate: (\d+)", cur)
    return {"rssi": int(sig.group(1)) if sig else None, "tx_rate": int(rate.group(1)) if rate else None}


# ---------------------------------------------------------------- deploy / start / stop

def deploy():
    os.makedirs(f"{SCRATCH}/mnt", exist_ok=True)
    for s, h in ((s, SERVERS[s]) for s in ORDER):
        b = h["base"]
        sh(h["ssh"], f"mkdir -p {b}/bin {b}/x {b}/state && test ! -e {b}/barge.pid || true")
        subprocess.run(["scp", *CM, "-q", f"{BINS}/{h['bin']}", f"{h['ssh']}:{b}/bin/barge"], check=True)
        subprocess.run(["scp", *CM, "-q", f"{HERE}/srv.py", f"{h['ssh']}:{b}/srv.py"], check=True)
        print(s, "copied; generating data", flush=True)
        t = time.time()
        srv(s, "gen", f"{b}/x", timeout=3600)
        print(s, f"data ready in {time.time() - t:.0f} s;",
              sh(h["ssh"], f"sha256sum {b}/bin/barge; du -sh {b}/x").strip().replace("\n", "; "), flush=True)
    for c in {CLIENT_SSH.get(c, c) for cs in WIRED.values() for c in cs}:
        sh(c, f"mkdir -p {CLI_DIR}")
        subprocess.run(["scp", *CM, "-q", f"{HERE}/cli.py", f"{c}:{CLI_DIR}/cli.py"], check=True)


def start():
    for s, h in ((s, SERVERS[s]) for s in ORDER):
        b = h["base"]
        alive = sh(h["ssh"], f"p=$(cat {b}/barge.pid 2>/dev/null) && test -d /proc/$p && echo $p", check=False).strip()
        if alive:
            print(s, "bench barge already running, pid", alive)
        else:
            clients = ",".join(sorted({CLIENT_IPS[c] for c in clients_of(s)}))
            # A fresh instance with no clients mounted: drop records of the last bench instance, so there is no grace period.
            cmd = (f"cd {b}/state && rm -rf barge.clients barge.deny && "
                   f"(nohup {b}/bin/barge {h['port']} {b}/x 4 64 90 1 0 501:1000 0 1 {clients} > {b}/barge.log 2>&1 & echo $! > {b}/barge.pid)")
            sh(h["ssh"], f"{h['sudo']} sh -c {shlex.quote(cmd)}")
            time.sleep(1)
            print(s, "started pid", sh(h["ssh"], f"cat {b}/barge.pid").strip(), sh(h["ssh"], f"head -3 {b}/barge.log").strip())
    for s in ORDER:
        for c in clients_of(s):
            print(s, c, "rtt", cli(c, "rtt", addr(s, c), SERVERS[s]["port"]))


def stop():
    for s in ORDER:
        for c in clients_of(s):
            for tag in ("", "-w"):
                m = mnt(s, c, tag)
                try:
                    if c == "mac":
                        if subprocess.run(["mount"], capture_output=True, text=True).stdout.find(f" on {m} ") >= 0:
                            print(s, c, m, cli(c, "umount", m))
                    elif sh(CLIENT_SSH.get(c, c), f"grep -q ' {m} ' /proc/self/mounts && echo y", check=False).strip():
                        print(s, c, m, cli(c, "umount", m))
                except Exception as e:  # keep going: every server must still be stopped
                    print("umount", s, c, m, e)
    for s, h in ((s, SERVERS[s]) for s in ORDER):
        b = h["base"]
        print(s, sh(h["ssh"], f"{h['sudo']} sh -c 'p=$(cat {b}/barge.pid 2>/dev/null) && kill $p && rm -f {b}/barge.pid && echo stopped $p'",
                    check=False).strip())


# ---------------------------------------------------------------- workloads

def block(out, rep, s, c):
    """One server, one client: network baseline, then every NFS workload with server load around it."""
    ip, port, m = addr(s, c), SERVERS[s]["port"], mnt(s, c)
    base = dict(rep=rep, server=s, client=c)
    if c == "mac":
        base.update(wifi())

    def run(w, *args, **extra):
        busy, waited = quiet(s)
        extra.update(pre_busy_pct=busy, waited_s=waited, clean=busy < QUIET[s])
        a = stats(s)
        try:
            r = cli(c, *args)
        except Exception as e:
            out.emit(**base, w=w, err=str(e)[-300:])
            return None
        b = stats(s)
        out.emit(**base, w=w, **r, **load(a, b, r.get("secs", 0)), **extra)
        return r

    def mount():
        r = cli(c, "mount", ip, port, m)
        out.emit(**base, w="mount", **r)

    def umount():
        r = cli(c, "umount", m)
        if r.get("rc"):
            out.emit(**base, w="umount", **r)

    try:
        out.emit(**base, w="net", **net(s, c))
        out.emit(**base, w="rtt", **cli(c, "rtt", ip, port))
    except Exception as e:
        out.emit(**base, w="net", err=str(e)[-300:])

    res = lambda *names: json.loads(srv(s, "resident", *[xp(s, n) for n in names]))
    try:
        srv(s, "evict", xp(s, "seq256.bin"))
        mount()
        extra = {"srv_resident": res("seq256.bin")}
        if c != "mac":
            extra["cli_resident"] = cli(c, "resident", m, "seq256.bin")["resident"]
        run("seq_cold", "seq", m, "seq256.bin", **extra)
        run("seq_hot", "seq", m, "seq256.bin")
        run("seq64_first", "seq", m, "wait64.bin")
        run("seq64_hot", "seq", m, "wait64.bin")
        umount()

        srv(s, "warm", xp(s, "seq256.bin"))
        mount()
        run("seq_warm", "seq", m, "seq256.bin", srv_resident=res("seq256.bin"))
        umount()

        srv(s, "evict", xp(s, "rand1g.bin"))
        mount()
        run("rand_qd1_cold", "rand", m, "rand1g.bin", 10, 1, srv_resident=res("rand1g.bin"))
        srv(s, "warm", xp(s, "rand128.bin"))
        run("rand_qd1_warm", "rand", m, "rand128.bin", 10, 1, srv_resident=res("rand128.bin"))
        run("rand_qd8_warm", "rand", m, "rand128.bin", 10, 8, srv_resident=res("rand128.bin"))
        umount()

        srv(s, "evict", xp(s, "small"))
        mount()
        run("ls_cold", "ls", m, "small", srv_resident=res("small"))
        run("small_read_cold", "readall", m, "small", srv_resident=res("small"))
        umount()

        srv(s, "warm", xp(s, "small"))
        mount()
        run("small_read_warm", "readall", m, "small", srv_resident=res("small"))
        umount()

        mount()
        run("write_seq", "write", m, f"w-{c}.bin", 256)
        run("create_small", "create", m, f"c-{c}", 200)
        umount()
    except Exception as e:
        out.emit(**base, w="block", err=str(e)[-400:])
        try:
            cli(c, "umount", m)
        except Exception:
            pass


def net(s, c, nbytes=256 << 20):
    """TCP server -> client: cli.py netlisten on the client, srv.py push from the server."""
    args = ["python3", f"{HERE}/cli.py", "netlisten", str(LISTEN[c])] if c == "mac" else \
        ["ssh", *CM, CLIENT_SSH.get(c, c), f"{CLIENT_PY.get(c, 'python3')} {CLI_DIR}/cli.py netlisten {LISTEN[c]}"]
    p = subprocess.Popen(args, stdout=subprocess.PIPE, text=True)
    assert p.stdout.readline().strip() == "listening"
    srv(s, "push", CLIENT_IPS[c], str(LISTEN[c]), str(nbytes))
    out, _ = p.communicate(timeout=120)
    return json.loads(out.strip().splitlines()[-1])


def disk_baseline(out, rep, s):
    try:
        out.emit(rep=rep, server=s, client="-", w="disk", **json.loads(srv(s, "disk", f"{SERVERS[s]['base']}/x")))
    except Exception as e:
        out.emit(rep=rep, server=s, client="-", w="disk", err=str(e)[-300:])


def matrix(path, reps, only=None):
    """only: "server:client,..." restricts to those pairs (a client of "*" means all of the server's)."""
    out = Out(path)
    want = [tuple(x.split(":")) for x in only.split(",")] if only else None
    for rep in range(1, reps + 1):
        order = ORDER if rep % 2 else ORDER[::-1]
        for s in order:
            cs = clients_of(s) if rep % 2 else clients_of(s)[::-1]
            cs = [c for c in cs if not want or (s, c) in want or (s, "*") in want]
            if not cs:
                continue
            if not want or (s, "*") in want or (s, "disk") in want:
                disk_baseline(out, rep, s)
            for c in cs:
                block(out, rep, s, c)


def wait(path, reps, secs):
    """Read-after-wait, all pairs at once so they share one idle period; the reads after it run one at a time."""
    out = Out(path)
    pairs = [(s, "mac") for s in ORDER] + [(s, WIRED[s][0]) for s in ORDER]
    for rep in range(1, reps + 1):
        for s in ORDER:
            srv(s, "evict", xp(s, "wait64.bin"), xp(s, "mod16.bin"), xp(s, "cold16.bin"))
        live = []
        for s, c in pairs:
            m = mnt(s, c, "-w")
            try:
                cli(c, "mount", addr(s, c), SERVERS[s]["port"], m)
                r1 = cli(c, "seq", m, "wait64.bin")
                r2 = cli(c, "seq", m, "mod16.bin")
                out.emit(rep=rep, server=s, client=c, w="wait_prime", secs=r1["secs"] + r2["secs"], ops=r1["ops"], ops2=r2["ops"])
                live.append((s, c, m))
            except Exception as e:
                out.emit(rep=rep, server=s, client=c, w="wait_prime", err=str(e)[-300:])
        new = {}
        for s in ORDER:
            new[s] = json.loads(srv(s, "modify", xp(s, "mod16.bin")))
            srv(s, "evict", xp(s, "wait64.bin"), xp(s, "mod16.bin"), xp(s, "cold16.bin"))
            out.emit(rep=rep, server=s, client="-", w="wait_modify", open_ms=new[s]["open_ms"])
        time.sleep(secs)
        for s, c, m in live:
            base = dict(rep=rep, server=s, client=c, idle_s=secs)
            if c == "mac":
                base.update(wifi())
            try:
                a = stats(s)
                r = cli(c, "seq", m, "wait64.bin")
                out.emit(**base, w="reread_untouched", **r, **load(a, stats(s), r["secs"]))
                a = stats(s)
                r = cli(c, "sha", m, "mod16.bin")
                ok = r.pop("sha") == new[s]["sha"]
                out.emit(**base, w="reread_modified", ok=ok, **r, **load(a, stats(s), r["secs"]))
                a = stats(s)
                r = cli(c, "head", m, "cold16.bin", 4096)
                out.emit(**base, w="first_read_cold", **r, **load(a, stats(s), r["secs"]))
            except Exception as e:
                out.emit(**base, w="wait_read", err=str(e)[-300:])
        for s, c, m in live:
            try:
                cli(c, "umount", m)
            except Exception as e:
                out.emit(rep=rep, server=s, client=c, w="umount", err=str(e)[-300:])


# ---------------------------------------------------------------- report

def report(paths):
    """Markdown tables: median of the repetitions, [min-max] when they differ by more than 10 %."""
    recs = [json.loads(l) for p in paths for l in open(p) if l.strip()]
    errs = [r for r in recs if "err" in r]
    g = {}
    for r in recs:
        if "err" not in r:
            g.setdefault((r["w"], r["server"], r["client"]), []).append(r)

    def cell(w, s, c, k, fmt="{:.0f}", scale=1.0):
        v = [r[k] * scale for r in g.get((w, s, c), []) if r.get(k) is not None]
        if not v:
            return "–"
        m, lo, hi = statistics.median(v), min(v), max(v)
        txt = fmt.format(m)
        if len(v) > 1 and hi > 1.1 * lo and m:
            txt += " [" + fmt.format(lo) + "–" + fmt.format(hi) + "]"
        return txt

    seen = {(k[1], k[2]) for k in g if k[2] != "-"}
    pairs = [(s, c) for s in ORDER for c in ["mac", "laptop-mbp", "laptop-asus", "pc", "pc-lo"] if (s, c) in seen]
    link = {}
    label = lambda s, c: f"{s} ← " + ("Mac (Wi-Fi)" if c == "mac" else "pc itself (loopback)" if c == "pc-lo" else c) + link.get((s, c), "")

    def table(title, cols):
        print(f"\n### {title}\n")
        print("| server ← client | " + " | ".join(h for h, *_ in cols) + " |")
        print("|---|" + "---:|" * len(cols))
        for s, c in pairs:
            print(f"| {label(s, c)} | " + " | ".join(cell(w, s, c, k, *rest) for _, w, k, *rest in cols) + " |")

    print("\n### Server disk, local (page cache bypassed)\n")
    print("| server | seq read MB/s | write + fsync MB/s | 4 KiB random read IOPS (QD1, O_DIRECT) | p50 ms |")
    print("|---|---:|---:|---:|---:|")
    for s in ORDER:
        print(f"| {s} | {cell('disk', s, '-', 'seq_MBps')} | {cell('disk', s, '-', 'write_MBps')} | "
              f"{cell('disk', s, '-', 'rand_iops')} | {cell('disk', s, '-', 'rand_p50_ms', '{:.2f}')} |")
    table("Network, raw TCP server → client", [("MB/s", "net", "MBps", "{:.1f}"), ("TCP connect RTT ms", "rtt", "rtt_ms", "{:.2f}")])
    table("Sequential, MB/s", [
        ("256 MiB, server cold", "seq_cold", "MBps"), ("256 MiB, server warm", "seq_warm", "MBps"),
        ("256 MiB re-read, same mount", "seq_hot", "MBps"), ("64 MiB first read", "seq64_first", "MBps"),
        ("64 MiB re-read, same mount", "seq64_hot", "MBps"), ("256 MiB write + fsync", "write_seq", "MBps")])
    table("Random 4 KiB reads, uncached client", [
        ("QD1 cold IOPS", "rand_qd1_cold", "iops"), ("QD1 cold p50 ms", "rand_qd1_cold", "p50_ms", "{:.2f}"),
        ("QD1 warm IOPS", "rand_qd1_warm", "iops"), ("QD1 warm p50 ms", "rand_qd1_warm", "p50_ms", "{:.2f}"),
        ("QD1 warm p99 ms", "rand_qd1_warm", "p99_ms", "{:.2f}"), ("QD8 warm IOPS", "rand_qd8_warm", "iops"),
        ("QD8 warm p99 ms", "rand_qd8_warm", "p99_ms", "{:.2f}")])
    table("Metadata and small files (1,000 × 16 KiB; 200 creates), ms per file", [
        ("ls -l, server cold", "ls_cold", "per_ms", "{:.2f}"), ("read, server cold", "small_read_cold", "per_ms", "{:.2f}"),
        ("read, server warm", "small_read_warm", "per_ms", "{:.2f}"), ("create 16 KiB", "create_small", "per_ms", "{:.2f}"),
        ("remove", "create_small", "rm_per_ms", "{:.2f}")])
    table("Server load: barge CPU, % of one core over the workload", [
        ("seq cold", "seq_cold", "barge_cpu_pct"), ("seq warm", "seq_warm", "barge_cpu_pct"),
        ("rand QD1 warm", "rand_qd1_warm", "barge_cpu_pct"), ("rand QD8 warm", "rand_qd8_warm", "barge_cpu_pct"),
        ("small read warm", "small_read_warm", "barge_cpu_pct"), ("write", "write_seq", "barge_cpu_pct"),
        ("create", "create_small", "barge_cpu_pct")])
    table("Other processes on the server during the workload, % of one core", [
        ("seq cold", "seq_cold", "other_cpu_pct"), ("seq warm", "seq_warm", "other_cpu_pct"),
        ("rand QD8 warm", "rand_qd8_warm", "other_cpu_pct"), ("small read warm", "small_read_warm", "other_cpu_pct"),
        ("write", "write_seq", "other_cpu_pct")])
    table("Server load: host CPU busy % (iowait %) over the workload", [
        ("seq cold busy", "seq_cold", "host_busy_pct"), ("seq cold iowait", "seq_cold", "host_iowait_pct"),
        ("seq warm busy", "seq_warm", "host_busy_pct"), ("rand QD8 busy", "rand_qd8_warm", "host_busy_pct"),
        ("small read warm busy", "small_read_warm", "host_busy_pct"), ("write busy", "write_seq", "host_busy_pct"),
        ("write iowait", "write_seq", "host_iowait_pct"), ("barge VmHWM MiB", "write_seq", "VmHWM_kB", "{:.0f}", 1 / 1024)])
    if any(k[0].startswith("reread") for k in g):
        print("\n### Read after an idle period\n")
        print("| server ← client | idle s | 64 MiB untouched: ms | its READs | 16 MiB changed on server: ms | its READs | new bytes seen | first 4 KiB of a cold file: ms | server open() waited for recall, ms |")
        print("|---|---:|---:|---:|---:|---:|---:|---:|---:|")
        for s, c in pairs:
            u, m_, f = g.get(("reread_untouched", s, c), []), g.get(("reread_modified", s, c), []), g.get(("first_read_cold", s, c), [])
            if not u:
                continue
            # macOS counts Read; Linux READ, or READ_PLUS where the kernel negotiates NFSv4.2 READ_PLUS (laptop-asus)
            reads = lambda rs: "/".join(str(sum(r.get("ops", {}).get(k, 0) for k in ("Read", "READ", "READ_PLUS"))) for r in rs)
            ok = f"{sum(1 for r in m_ if r.get('ok'))}/{len(m_)}"
            print(f"| {label(s, c)} | {u[0]['idle_s']:.0f} | {cell('reread_untouched', s, c, 'secs', '{:.1f}', 1e3)} | {reads(u)} | "
                  f"{cell('reread_modified', s, c, 'secs', '{:.1f}', 1e3)} | {reads(m_)} | {ok} | {cell('first_read_cold', s, c, 'secs', '{:.1f}', 1e3)} | "
                  f"{cell('wait_modify', s, '-', 'open_ms', '{:.1f}')} |")
    if errs:
        print("\n### Errors\n")
        for r in errs:
            print(f"- rep {r['rep']} {r['server']} ← {r['client']} {r['w']}: {r['err'][-200:]}")


def main():
    cmd, a = sys.argv[1], sys.argv[2:]
    os.makedirs(SCRATCH, exist_ok=True)
    if cmd == "deploy":
        deploy()
    elif cmd == "start":
        start()
    elif cmd == "stop":
        stop()
    elif cmd == "matrix":
        matrix(a[0], int(a[1]), a[2] if len(a) > 2 else None)
    elif cmd == "wait":
        wait(a[0], int(a[1]), float(a[2]))
    elif cmd == "report":
        report(a)
    elif cmd == "block":  # one pair, for trying the harness: block OUT REP SERVER CLIENT
        block(Out(a[0]), int(a[1]), a[2], a[3])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
