# barge benchmark, 2026-11-12

barge `aa915ce`, ReleaseSafe, static musl (ARMv7 sha256 `c6432677…`, x86_64 `b7d184ea…`). Each host runs one bench
instance beside production with WORKERS 4, SLOTS 64, LEASE 90, WRITABLE, SQUASH 501:1000, LOG 0, delegations on,
run as root. The harness is `tools/benchmarks/hosts/` (`run.py`, `srv.py`, `cli.py`), and the raw records are in
`tools/benchmarks/hosts/results-2026-11-12/`. Tables show the median of 3 repetitions, with [min–max] where
they differ by more than 10 %. Server caches are evicted per file (`posix_fadvise`), never with `drop_caches`.
Every workload waits until its server is idle (host busy below 5–15 %), and the load tables report what else ran.

| Server | CPU | RAM | Disk | Kernel |
|---|---|---|---|---|
| nas | ARMv7, 1 core | 512 MB | 2 HDD, md, ext4 | 6.12 (Alpine) |
| pc | i5-11400F, 12 threads | 16 GB | NVMe | 7.0 (Ubuntu 26.04) |
| laptop-asus | Pentium B970, 2 cores | 4 GB | SATA SSD | 6.18 (NixOS) |
| laptop-mbp | i7-4870HQ, 8 threads | 16 GB | Apple SSD | 6.17-pve |

Clients:

- **The Mac:** macOS 27, NFSv4.1 with `rsize=wsize=1M,soft,namedattr`, on 5 GHz Wi-Fi (channel 100, 80 MHz,
  650–866 Mbit/s) through ac3. Raw TCP from every server reaches it at 69–86 MB/s.
- **A wired Linux client:** NFSv4.2 with `rsize=wsize=1M,soft`. It's another host on the gigabit switch that serves
  nothing during the run: pc for nas and laptop-asus, laptop-asus for pc and laptop-mbp. pc-lo is pc mounting its
  own barge over loopback, which shows barge without a network.

This run replaces the 2026-11-11 one. A cable with a broken pair held ac3's uplink at 100 Mbit/s that day, and
the NAS carried foreign load. Now ac3's uplink is its ether2 at 1G, and pc and laptop-mbp are cabled to the switch.

## Findings

- **Reads reach line rate on every server**, NAS included: wired clients get 112–117 MB/s, warm or cold. The NAS
  does it at 71–92 % of its one core. The 59–87 MB/s of 11-11 came from the foreign load.
- **The NAS is CPU-bound for everything except sequential reads.** QD8 4 KiB random reads stop at 1,300 IOPS with
  barge at 93 % of the core. Writes reach 39 MB/s with barge at 75 % and the host 81–90 % busy.
- **Writes are serialised with the disk flush (#30).** An UNSTABLE WRITE only dirties the page cache, and nothing is
  written back until COMMIT. On laptop-asus, Dirty climbed to 186 MiB at line rate with Writeback at 0. COMMIT then
  spent 1.9 s flushing, which gave 62 MB/s against 117 MB/s network and 129 MB/s disk: 1/(1/117 + 1/129) = 61.
  pc (NVMe) reaches 97 MB/s on the same path.
- **NAS creates cost 46 ms per file from a wired client** (114 ms from the Mac). That is one HDD fsync per file,
  from the Linux client's FILE_SYNC WRITE at close and the Mac's COMMIT, as the old `sync` nfsd exports did.
- **barge itself is cheap on x86:** under 10 % of a core for a gigabit stream. Over loopback, pc gives 4.7 GB/s
  warm sequential and 62k IOPS at QD8 (barge 168 % CPU). RSS stays at 28–30 MiB.
- **Mac, `rsize=1M`:** an uncached 4 KiB random read costs a 1 MiB READ (biosize = max(rsize, wsize)), so the Mac
  gets 50 IOPS at a 19 ms p50 where wired Linux gets 1,700–2,100 at 0.45 ms. Reading the first 4 KiB of a cold
  16 MiB file takes 210–245 ms because readahead pulls the whole file. This is client behaviour.
- **Mac small files cost 25–34 ms each** (16 KiB read; 3.5 ms RTT): six compounds per file (2 LOOKUP, ACCESS,
  OPEN, READ, CLOSE). Wired Linux needs 1.6–2.7 ms per file on x86 and 5–6 ms on the NAS.
- **Read after 125 s idle:** Linux clients read the untouched 64 MiB file from cache (0 READs, 9–26 ms) and saw a
  server-side change in 12/12 runs (the Mac in 11/11). The Mac re-fetched everything (64 READs, 0.8–1.0 s), because its NFS buffers
  age out after ~120 s. The local writer's `open()` waited 4.0–5.4 ms for barge's delegation recall.
- **Linux `ls -l`** sends one LOOKUP per entry after the first ~18 (982 of 1,000): only the first `getdents` uses
  readdirplus, and its first 4 KiB reply holds about 18 entries. barge's READDIR returns every requested attribute.

## Gaps

- Repetition 3 of nas ← Mac lost its random-read cells: Finder ejected the volume at 09:30:35 (sharingd →
  UnmountAssistantAgent; barge's log shows nothing abnormal). Those cells are the median of reps 1 and 2.
- Repetition 1 of pc ← pc-lo and laptop-mbp ← Mac lost their load samples to a harness bug. A process that
  exited mid-glob made `cat /proc/*/stat` fail. Fixed after the run.

### Server disk, local (page cache bypassed)

| server | seq read MB/s | write + fsync MB/s | 4 KiB random read IOPS (QD1, O_DIRECT) | p50 ms |
|---|---:|---:|---:|---:|
| nas | 136 [128–144] | 130 | 130 | 7.75 |
| pc | 2076 [1882–2083] | 1627 | 10735 | 0.10 |
| laptop-asus | 413 [390–434] | 129 | 3586 | 0.27 |
| laptop-mbp | 782 | 651 [572–652] | 5492 | 0.17 |

### Network, raw TCP server → client

| server ← client | MB/s | TCP connect RTT ms |
|---|---:|---:|
| nas ← Mac (Wi-Fi) | 85.1 | 3.98 [3.70–4.11] |
| nas ← pc | 109.1 | 1.31 [1.27–1.44] |
| pc ← Mac (Wi-Fi) | 85.6 | 3.60 |
| pc ← laptop-asus | 113.2 | 1.17 [1.09–1.21] |
| pc ← pc itself (loopback) | 3281.7 [3238.6–6491.3] | 0.37 |
| laptop-asus ← Mac (Wi-Fi) | 69.3 [63.0–83.4] | 3.58 [3.38–3.79] |
| laptop-asus ← pc | 117.3 | 0.94 |
| laptop-mbp ← Mac (Wi-Fi) | 85.7 | 3.27 |
| laptop-mbp ← laptop-asus | 98.7 | 0.83 [0.70–0.84] |

### Sequential, MB/s

| server ← client | 256 MiB, server cold | 256 MiB, server warm | 256 MiB re-read, same mount | 64 MiB first read | 64 MiB re-read, same mount | 256 MiB write + fsync |
|---|---:|---:|---:|---:|---:|---:|
| nas ← Mac (Wi-Fi) | 73 | 81 | 14244 [55–15470] | 70 | 8160 [6449–8562] | 39 [34–40] |
| nas ← pc | 86 | 113 | 11663 | 80 [55–86] | 7075 | 39 [38–42] |
| pc ← Mac (Wi-Fi) | 84 | 83 | 15288 [12672–15729] | 82 | 9474 [7422–9597] | 57 [41–77] |
| pc ← laptop-asus | 112 | 112 | 3111 [426–3228] | 111 | 2668 [249–2763] | 97 |
| pc ← pc itself (loopback) | 1469 [1220–1551] | 4736 | 13899 | 5358 | 11370 | 708 [658–759] |
| laptop-asus ← Mac (Wi-Fi) | 83 [70–83] | 84 [45–84] | 11739 [8968–13386] | 81 [46–82] | 8649 [6461–9247] | 51 [40–56] |
| laptop-asus ← pc | 117 | 117 | 12643 | 114 | 8683 | 63 [61–73] |
| laptop-mbp ← Mac (Wi-Fi) | 85 | 82 | 10458 [8967–11049] | 82 | 7639 [6693–9635] | 54 [49–59] |
| laptop-mbp ← laptop-asus | 105 | 98 | 3201 | 99 | 2838 | 95 |

### Random 4 KiB reads, uncached client

| server ← client | QD1 cold IOPS | QD1 cold p50 ms | QD1 warm IOPS | QD1 warm p50 ms | QD1 warm p99 ms | QD8 warm IOPS | QD8 warm p99 ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| nas ← Mac (Wi-Fi) | 16 [15–28] | 37.91 | 50 | 20.19 | 24.37 | 87 | 164.49 |
| nas ← pc | 104 | 9.18 | 720 | 1.34 | 1.94 [1.71–2.58] | 1302 [1006–1381] | 35.56 [35.28–55.29] |
| pc ← Mac (Wi-Fi) | 51 | 19.69 | 52 | 19.38 | 26.96 [24.63–33.25] | 87 | 149.44 [142.18–173.26] |
| pc ← laptop-asus | 1612 | 0.63 | 2119 | 0.47 | 0.63 | 12474 | 0.97 |
| pc ← pc itself (loopback) | 7913 | 0.14 | 26506 | 0.04 | 0.05 | 62039 | 0.19 |
| laptop-asus ← Mac (Wi-Fi) | 53 [36–54] | 18.25 [18.23–22.64] | 52 [50–58] | 19.08 [16.99–19.50] | 23.44 [22.91–34.35] | 80 [74–87] | 290.07 [206.69–303.01] |
| laptop-asus ← pc | 1296 | 0.78 | 1697 | 0.43 | 0.75 | 15009 | 0.86 |
| laptop-mbp ← Mac (Wi-Fi) | 55 | 18.15 [16.97–19.34] | 56 | 17.89 [16.67–19.12] | 22.58 | 89 | 134.47 |
| laptop-mbp ← laptop-asus | 1368 | 0.71 | 2146 | 0.47 | 0.69 | 17497 | 0.72 |

### Metadata and small files (1,000 × 16 KiB; 200 creates), ms per file

| server ← client | ls -l, server cold | read, server cold | read, server warm | create 16 KiB | remove |
|---|---:|---:|---:|---:|---:|
| nas ← Mac (Wi-Fi) | 0.21 [0.20–0.24] | 33.55 [33.01–45.98] | 31.44 | 114.22 [112.65–169.06] | 32.77 |
| nas ← pc | 1.12 | 5.85 | 4.95 | 46.38 | 4.04 |
| pc ← Mac (Wi-Fi) | 0.06 [0.05–0.06] | 27.19 | 27.06 | 61.91 | 27.72 |
| pc ← laptop-asus | 0.28 [0.26–0.36] | 2.72 [2.31–2.80] | 2.64 | 2.21 [2.09–2.41] | 1.04 [0.91–1.09] |
| pc ← pc itself (loopback) | 0.03 | 0.21 [0.20–0.23] | 0.14 | 0.96 [0.86–1.05] | 0.11 |
| laptop-asus ← Mac (Wi-Fi) | 0.11 [0.10–0.13] | 27.69 | 27.33 | 69.08 | 28.17 |
| laptop-asus ← pc | 0.34 [0.32–0.38] | 1.81 [1.78–1.96] | 1.57 | 6.08 | 1.45 |
| laptop-mbp ← Mac (Wi-Fi) | 0.05 | 25.07 | 29.50 [25.57–33.43] | 71.07 [62.78–79.37] | 26.28 |
| laptop-mbp ← laptop-asus | 0.30 | 1.80 | 1.69 | 8.36 [6.01–8.47] | 1.13 [1.07–1.18] |

### Server load: barge CPU, % of one core over the workload

| server ← client | seq cold | seq warm | rand QD1 warm | rand QD8 warm | small read warm | write | create |
|---|---:|---:|---:|---:|---:|---:|---:|
| nas ← Mac (Wi-Fi) | 47 | 20 | 11 | 22 | 17 | 77 [69–78] | 22 [15–22] |
| nas ← pc | 92 | 71 | 48 | 93 [75–98] | 47 | 75 [72–81] | 11 |
| pc ← Mac (Wi-Fi) | 7 | 3 | 2 | 3 | 8 | 21 [17–24] | 16 |
| pc ← laptop-asus | 8 [8–10] | 8 [8–9] | 8 | 33 | 22 | 9 [8–10] | 19 |
| pc ← pc itself (loopback) | 44 [36–46] | 52 [36–53] | 73 | 168 | 55 [48–62] | 66 [61–71] | 26 [24–29] |
| laptop-asus ← Mac (Wi-Fi) | 16 [12–17] | 6 [3–7] | 5 [5–6] | 6 [6–7] | 11 | 22 [18–23] | 19 |
| laptop-asus ← pc | 9 [7–9] | 3 [3–4] | 36 | 91 | 43 | 19 [12–23] | 33 [28–34] |
| laptop-mbp ← Mac (Wi-Fi) | 5 | 2 | 1 | 2 | 4 [3–4] | 12 [11–13] | 7 [7–8] |
| laptop-mbp ← laptop-asus | 7 [6–7] | 5 | 22 | 111 | 21 | 17 [16–18] | 12 [11–17] |

### Other processes on the server during the workload, % of one core

| server ← client | seq cold | seq warm | rand QD8 warm | small read warm | write |
|---|---:|---:|---:|---:|---:|
| nas ← Mac (Wi-Fi) | 6 [6–10] | 5 [2–13] | 3 [3–3] | 1 [1–47] | 15 [11–16] |
| nas ← pc | 5 [4–5] | 5 [4–5] | 1 [1–2] | 1 [1–2] | 12 |
| pc ← Mac (Wi-Fi) | 24 [21–24] | 19 | 22 | 24 [22–24] | 24 [19–25] |
| pc ← laptop-asus | 18 [15–30] | 20 [15–37] | 10 [9–13] | 32 [24–32] | 27 [8–31] |
| pc ← pc itself (loopback) | 69 [38–118] | 157 [89–318] | 98 [67–130] | 55 [48–62] | 34 [32–37] |
| laptop-asus ← Mac (Wi-Fi) | 7 [5–12] | 9 [4–10] | 5 [5–6] | 5 [4–5] | 8 [8–13] |
| laptop-asus ← pc | 9 [5–10] | 12 [7–16] | 3 [3–4] | 3 [3–14] | 8 [5–12] |
| laptop-mbp ← Mac (Wi-Fi) | 30 | 33 [29–37] | 28 [26–29] | 36 [28–44] | 33 [29–37] |
| laptop-mbp ← laptop-asus | 33 [30–38] | 30 [28–35] | 31 | 30 [25–34] | 33 [26–36] |

### Server load: host CPU busy % (iowait %) over the workload

| server ← client | seq cold busy | seq cold iowait | seq warm busy | rand QD8 busy | small read warm busy | write busy | write iowait | barge VmHWM MiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| nas ← Mac (Wi-Fi) | 63 | 15 [12–18] | 49 [48–55] | 53 | 20 [19–65] | 90 [75–90] | 7 [7–8] | 28 |
| nas ← pc | 85 [75–91] | 3 [3–5] | 84 [72–85] | 92 [72–97] | 54 [42–58] | 81 [61–88] | 5 [4–7] | 28 |
| pc ← Mac (Wi-Fi) | 2 [2–4] | 0 [0–0] | 2 [2–3] | 2 [2–2] | 3 [2–3] | 3 [3–5] | 0 [0–0] | 30 |
| pc ← laptop-asus | 2 [2–2] | 0 [0–0] | 2 [2–2] | 4 [3–4] | 3 [3–5] | 1 [1–2] | 1 [0–1] | 28 |
| pc ← pc itself (loopback) | 7 [4–7] | 5 [3–7] | 6 [6–9] | 26 [24–27] | 7 [5–8] | 9 [9–10] | 3 | 28 |
| laptop-asus ← Mac (Wi-Fi) | 37 [33–38] | 9 [8–10] | 32 [22–34] | 33 | 13 | 29 [23–33] | 15 [4–18] | 28 |
| laptop-asus ← pc | 28 [27–32] | 10 [9–11] | 29 [18–34] | 70 | 28 [28–31] | 24 [17–28] | 19 [14–35] | 28 |
| laptop-mbp ← Mac (Wi-Fi) | 4 [4–4] | 1 | 4 [3–4] | 4 [3–4] | 5 [3–6] | 6 [5–6] | 1 [1–1] | 30 |
| laptop-mbp ← laptop-asus | 6 [4–7] | 0 [0–0] | 4 [4–5] | 18 [16–19] | 5 [5–6] | 7 [6–7] | 2 [2–2] | 30 |

### Read after an idle period

| server ← client | idle s | 64 MiB untouched: ms | its READs | 16 MiB changed on server: ms | its READs | new bytes seen | first 4 KiB of a cold file: ms | server open() waited for recall, ms |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| nas ← Mac (Wi-Fi) | 125 | 953.0 [898.6–1009.8] | 64/64/64 | 233.5 | 16/16/16 | 3/3 | 245.5 | 5.4 [4.9–5.8] |
| nas ← pc | 125 | 12.6 | 0/0/0 | 159.5 | 16/16/16 | 3/3 | 5.6 | 5.4 [4.9–5.8] |
| pc ← Mac (Wi-Fi) | 125 | 807.6 | 64/64/64 | 224.8 | 16/16/16 | 3/3 | 222.4 | 4.0 [3.9–4.5] |
| pc ← laptop-asus | 125 | 26.2 | 0/0/0 | 162.0 | 16/16/16 | 3/3 | 3.9 | 4.0 [3.9–4.5] |
| laptop-asus ← Mac (Wi-Fi) | 125 | 820.8 | 64/64/64 | 226.7 [223.2–269.3] | 16/16/16 | 3/3 | 218.4 [216.6–242.0] | 4.3 [4.0–4.4] |
| laptop-asus ← pc | 125 | 9.3 | 0/0/0 | 150.3 | 16/16/16 | 3/3 | 3.0 [3.0–3.3] | 4.3 [4.0–4.4] |
| laptop-mbp ← Mac (Wi-Fi) | 125 | 807.3 | 64/64/64 | 209.5 | 16/16 | 2/2 | 229.4 | 4.0 |
| laptop-mbp ← laptop-asus | 125 | 24.5 | 0/0/0 | 185.3 | 16/16/16 | 3/3 | 2.8 [2.2–3.2] | 4.0 |

