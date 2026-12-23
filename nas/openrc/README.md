# barge on the NAS (issue #2)

Build: `zig build -Doptimize=ReleaseSafe -Dtarget=arm-linux-musleabi -Dcpu=generic+v7a --prefix nas`,
then `nas/openrc/install.sh`.

The NAS already runs barge on port 2049. Installation does **not** restart,
enable or stop any service. The running process keeps its old executable inode.
Do not schedule unattended activation while [#7](https://fg.jo/art/barge/issues/7)
remains unresolved: macOS restart recovery can livelock even without delegations.

A move of `main` on the Mac runs the merge gate's checks (`tools/ci/check.sh`) and then
`tools/ci/install.sh`, which installs the tested ARM artifact with its SHA, SHA256, CPU
and Zig provenance. Prerequisites: Zig exactly 0.17.1, Python 3, Git, SSH/SCP,
SecretSpec 0.21.1, what the gate needs (QEMU, uv, openspec) and network access to
`nas-root`. Failed checks block the install. The Forgejo workflow runs the installer
integration tests with Linux tools on `laptop-mbp`, for pushes and for PRs from branches
in this repository, where nix shell supplies Python, `flock` and `sha256sum` so that
they cannot silently skip. It installs nothing.

A commit `main` has left by then is not installed. A remote lock and a persistent
sequence high-water mark prevent stale runs from replacing newer releases, including
after rollback. In both cases `install.sh` exits 3 and `hook.log` has the deploy as
failed; a commit `main` left is followed by a run of the newer one. When the NAS is
ahead because of a manual install, write its sequence
(`/usr/local/lib/barge/sequence`) to `~/.local/state/barge-ci/sequence` and run
`tools/ci/install.sh` again after a build.

The Mac uses its existing SSH config/agent and verified known_hosts entry for
`nas-root`; SSH is noninteractive with strict host-key checks. SecretSpec reads
`secretspec.toml`, profile `default`, provider `env`. Optionally set
`BARGE_SSH_IDENTITY` to the runner's provisioned identity file path through that
provider. No private key or host-key bypass belongs in the repository.

Uploads go to a temporary directory on `/usr/local`. Checksums and ARM ELF headers
are checked before promotion. Immutable releases under `/usr/local/lib/barge/releases`
contain the binary, service and provenance. Atomic replacement of `current`
publishes them together; `previous` retains the preceding release. Bootstrap saves
the pre-CI binary/service as `legacy`. Existing `/etc/conf.d/barge`, persistent
state and exports are preserved; the default config is installed only if absent.
A failed/interrupted upload leaves `current` intact. Unreferenced release/staging
files may be removed manually after checking neither current nor previous uses them.

Inspect installed provenance without activating:

```sh
ssh nas-root 'cat /usr/local/bin/barge.json; readlink /usr/local/lib/barge/current; sha256sum /usr/local/bin/barge'
```

To roll back the installed files without restarting the service (run on NAS):

```sh
flock /run/barge-deploy.lock sh -eu -c '
  cd /usr/local/lib/barge
  test -f previous/barge
  rm -f .rollback.next
  ln -s "$(readlink previous)" .rollback.next
  mv -fT .rollback.next current
  sync
'
```

The sequence high-water mark is intentionally retained. A manual install consumes
the next sequence; the next CI run with that same number is skipped. Prefer CI
for normal installs. A retry verifies and reuses an immutable release left by an interrupted
promotion. Never remove the current or previous release.

Activation is a separate, supervised maintenance operation, never a CI step (#7):

1. Check what will run: `cat /usr/local/lib/barge/current/sha` is the commit you
   mean to activate, and `ls -l /proc/$(pidof barge)/exe` shows what runs now.
2. Unmount the share on every Mac, after quitting apps that hold files on it. A
   Mac that has a file open across the restart can loop on reclaim
   (CLAIM_PREVIOUS → NO_GRACE, READ → BAD_STATEID) until it reboots. Kernel nfsd
   does the same to it, so this is a client defect (docs/macos-recovery.md).
   Linux clients reclaim and need nothing.
3. `rc-service barge restart`. The log's first lines name the CLIENTS list, the
   lease and whether a grace period runs.
4. Verify process/OpenRC health and an NFS read from a Linux client.
5. Remount the Macs (`vers=4.1,namedattr`).

If activation fails, roll back the installed files. Do not delete or restore
`barge.key`, `barge.numbers`, `barge.boot`, `barge.clients/` or `barge.deny` when rolling back executable files.
For an intentional return to kernel nfsd, stop barge before taking port 2049.

Clients mount paths below the export (or pseudo-root `/` when using an exports file), at NFSv4.1 or 4.2:
`192.168.88.22:/books /mnt/books nfs vers=4.2,...` (no rpcbind/mountd needed).

### Single-export vs `/etc/barge.exports` (#27)

Without an exports file, barge serves one tree (`BARGE_DIR=/mnt/HD/HD_a2`) with one `BARGE_WRITABLE`, one
`BARGE_SQUASH` (`501:1000`), and one accept allowlist `BARGE_CLIENTS` in `/etc/conf.d/barge`.

When `/etc/barge.exports` exists (or `BARGE_EXPORTS` points to another path in `/etc/conf.d/barge`, unless
set to `0` to disable), barge runs in multi-export mode:
- **Syntax:** `/etc/exports` lines — each line starts with a full disk directory path under `BARGE_DIR` (e.g.
  `/mnt/HD/HD_a2/books`, which barge strips by `BARGE_DIR` and exposes on pseudo-root `/` as `HOST:/books`;
  or `BARGE_DIR` itself to export `/`), followed by `<host>(opts)` rules where `<host>` is an IPv4 address, IPv4 CIDR, or `*`. Supported options: `rw`/`ro`,
  `all_squash`/`no_all_squash`, `anonuid=<uid>`, `anongid=<gid>`, plus benign kernel-nfsd flags (`sync`,
  `async`, `no_subtree_check`, `subtree_check`, `insecure`, `secure`, `no_root_squash`, `wdelay`, `no_wdelay`,
  `nohide`, `hide`, `crossmnt`). An optionless rule defaults to `(ro,no_all_squash)`.
- **Host matching and `BARGE_CLIENTS`:** Per export, the narrowest matching CIDR wins (`/32` > CIDR > `*`);
  unlisted hosts see neither the export in pseudo-root `READDIR` nor access on `LOOKUP`/`PUTFH` (`NFS4ERR_ACCESS`).
  At TCP accept, the union of all exports' allowed hosts replaces `BARGE_CLIENTS` (any `*` rule admits all peers
  to TCP while still isolating unlisted shares at the NFS layer). Unaccepted peers log `not in allowed clients, closed`.
- **Migrating from kernel nfsd's `/etc/exports`:** Split the eight NAS shares back to per-share rules under
  `/mnt/HD/HD_a2`: `movies`, `tvshows`, `books`, `immich`, `Media`, `Public` with `anonuid=501,anongid=1000`;
  `backups` with `anonuid=1001,anongid=1000`; `private` with `anonuid=1002,anongid=1000`; nested sub-exports such
  as `Media/icloud` with per-host `ro`/`rw`; and explicit host IPs so devices like the TV see only media shares.
  `private` and `backups` were moved to group 1000 (`g+rwX`) on 2026-11-08/09 (old modes and owners saved in
  `/root/private-modes-2026-11-08.txt` and `/root/backups-modes-2026-11-09.txt.gz`): keep group 1000 with
  `anongid=1000` or restore the saved owners once `/etc/barge.exports` sets `1002`/`1001`. A change takes effect
  on the next service restart (note: replacing handles with export-tagged ones invalidates old pre-#27 handles
  with `STALE`, so unmount clients before activating).

Single-tree `BARGE_CLIENTS` syntax (IPv4 addresses or CIDR networks separated by commas with no spaces;
unset or `0` allows every host that reaches 2049, logged at start). List each host by its static lease, not
`192.168.88.0/24`, which still holds IoT devices.
The init script reads `/etc/conf.d/barge` itself. `/etc/init.d/barge` links into the current
release, and openrc-run resolves that link before looking for `conf.d` beside the script, so until
2026-11-11 the file was never read and every setting was its default.

laptop-asus has `kernel.hung_task_panic=1`: a hard mount stalled for 120 s reboots it.

macOS: mount with `namedattr` (off by default in mount_nfs). barge then keeps xattrs as the
file's `user.*` xattrs instead of `._` AppleDouble files, which every new file would otherwise
get (com.apple.provenance) and which `ls -l` reads one by one under a lock. ext4 here holds
about 4 KB of xattrs per file; a larger value (a big resource fork) fails with ENOSPC.
Existing `._` files can be folded into native xattrs with `dot_clean -m <dir>` on the Mac.

Per-operation log (off in production, BARGE_LOG=0): `kill -USR1 $(pidof barge)` turns it on,
again turns it off; lines go to /var/log/barge.log. No restart, so no grace period.
