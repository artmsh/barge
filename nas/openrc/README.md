# barge on the NAS (issue #2)

Build: `zig build -Doptimize=ReleaseSafe -Dtarget=arm-linux-musleabi -Dcpu=generic+v7a --prefix nas`,
then `nas/openrc/install.sh`.

Cutover, after #3 (SETATTR) lands — until then `>` onto an existing file, `touch`, `chmod`
and `cp -p` fail with ENOTSUPP:

```
rc-service nfs stop && rc-update del nfs default   # kernel nfsd frees 2049
rc-update add barge default && rc-service barge start
```

Clients mount paths below the export, at NFSv4.1:
`192.168.88.22:/books /mnt/books nfs vers=4.1,...` (no rpcbind/mountd needed).
Rollback: `rc-service barge stop; rc-update del barge default; rc-update add nfs default; rc-service nfs start`.

With one squash identity (501:1000), a client reaches what group 1000 (share) may: `private` and
`backups` were moved to group 1000 with `g+rwX` on 2026-11-08/09 (old modes and owners in
`/root/private-modes-2026-11-08.txt` and `/root/backups-modes-2026-11-09.txt.gz`).
laptop-asus has `kernel.hung_task_panic=1`: a hard mount stalled for 120 s reboots it.

macOS: mount with `namedattr` (off by default in mount_nfs). barge then keeps xattrs as the
file's `user.*` xattrs instead of `._` AppleDouble files, which every new file would otherwise
get (com.apple.provenance) and which `ls -l` reads one by one under a lock. ext4 here holds
about 4 KB of xattrs per file; a larger value (a big resource fork) fails with ENOSPC.
Existing `._` files can be folded into native xattrs with `dot_clean -m <dir>` on the Mac.

Per-operation log (off in production, BARGE_LOG=0): `kill -USR1 $(pidof barge)` turns it on,
again turns it off; lines go to /var/log/barge.log. No restart, so no grace period.
