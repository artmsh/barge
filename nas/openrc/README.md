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

With one squash identity (501:1000), `private` (0700, uid 1002) is not reachable.
laptop-asus has `kernel.hung_task_panic=1`: a hard mount stalled for 120 s reboots it.
