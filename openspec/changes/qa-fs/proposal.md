## Why

The QA pass of dk 2088 found places where barge crossed an export's boundary, and requests that ended it:

- A handle of a filesystem mounted below an export was looked up in the export's own filesystem. On ext4 a mounted disk's root has the same kernel handle as the export filesystem's root, so a client that entered the disk saw directories outside the export.
- A handle names its export by its line in the exports table. After the table was reordered, a client's handle of a read-only export came under a writable one's rules.
- A time before 1970, or a bitmap with every bit set, was a panic, which every client feels as a restart.

The specs left other results open, and barge answered some of them unlike the kernel: a squashed WRITE kept a file's set-uid bit, and unsquashed root could not enter a directory without mode bits.

## What Changes

- Whatever is mounted below an export answers NFS4ERR_ACCESS unless the exports table names it. A directory moved out of an export is stale.
- Each export path keeps the number its handles carry, in a new state file `barge.numbers`. Handles given out before the upgrade stay valid when the exports table is the same.
- A host admitted only to a nested export sees the closed exports above it as pseudo-directories that show the way there and nothing else.
- Data written by a squashed client clears the set-uid and set-gid bits. Barge's own root identity passes the mode checks as root does on the NAS. A SETATTR that asks for the owner a file has is no change, also when the squash would have replaced that id.
- An exclusive create gives the file its name only once the verifier is stored.
- Types and device numbers of special files, times before 1970, and the mode of a symlink are answered as nfsd answers them.

## Capabilities

### New Capabilities

(none)

### Modified Capabilities

- `file-handles`: handles stay inside their export; numbers survive a reordered table.
- `mount-and-exports`: filesystems mounted below an export; closed exports on the way to an open one.
- `access-control`: set-id bits, root's rights, asking for the present owner.
- `file-attributes`: object types, invalid times, symlink modes, numeric owners.
- `write-path`: exclusive create and crashes; set-id and sticky bits of a new directory.
- `nas-service`: `barge.numbers` belongs to the service's state.

## Impact

- src/export.zig, src/exports.zig, src/nfs/attributes.zig, the SETATTR, CREATE, LOOKUP and write parts of src/nfs/.
- A disk or bind mount below an export that clients entered before is refused until the exports table names it.
- README.md, nas/openrc/README.md, docs/features.md (origin of the export number, known limits).
