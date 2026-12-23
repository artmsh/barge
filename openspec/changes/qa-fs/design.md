# Design

## Context

A handle is a type byte, one byte for the export, the kernel's handle and a tag. Changing what the tag covers, or the meaning of the export byte for a table that has not changed, would make every mounted client's handles stale at the upgrade.

## Decisions

1. **The export byte stays and becomes a number per path.** `barge.numbers` is a JSON array of export paths, the position being the number. It starts as the table's order, which is what existing handles carry. A new path is appended and a number is never given to another path, so a removed line's handles are stale and work again when the line returns. The alternative, the path or its hash in the tag, would have made all present handles stale.
2. **An unreadable `barge.numbers` stops startup.** Guessing the order could put one export's handles under another's rules without a sign of it.
3. **Mounted filesystems are refused, not resolved.** name_to_handle_at reports the mount it found the file on, so the check costs nothing on LOOKUP and READDIR, and READ needs none. Serving the mount would need its identity in the handle and a descriptor per mount; naming it in the exports table already gives that.
4. **NFS4ERR_ACCESS for them.** NFS4ERR_XDEV is not among LOOKUP's errors (RFC 8881 §15.2), and NFS4ERR_NOENT would let a client believe the name is free.
5. **A handle's directory is checked against the export, a file's is not.** A handle from an older barge may name a directory outside the export. The kernel always knows a directory's path, but not that of a file found by handle, so a file cannot be told apart, and its handle had to be signed by barge in the first place.
6. **Set-id bits are cleared by the kernel.** Where PUTFH's stat shows such a bit, the write itself runs under the squashed ids. Other files cost no extra call.
7. **O_TMPFILE and linkat for exclusive creates.** A barge killed between creating the file and storing the verifier left a file that refused the client's repeated OPEN with NFS4ERR_EXIST. A file without a name disappears with the process. 400 creates in the 6.12 guest took the same time either way (0.7 to 1.1 ms each). A filesystem without O_TMPFILE is served as before.

## Risks

- An older barge ignores `barge.numbers`. Going back to one is safe only while the table has the order it had when the file was written.
- Numbers are never reused, so after 255 different paths barge refuses to start until `barge.numbers` and `barge.key` are removed.
- Single-tree mode keeps number 0 and does not use the file. Switching between it and a table is as it was: number 0 is also a table's first path.
