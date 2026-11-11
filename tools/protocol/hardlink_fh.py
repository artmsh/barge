#!/usr/bin/env python3
"""Two names for one inode: do they get one filehandle?

Sends PUTROOTFH LOOKUP <name> GETFH for every name given and prints the handle
as hex. RFC 8881 4.2.1: two names that are the same file SHOULD have the same
handle. barge's handle names the inode, not the path (export.zig handleAt: the
kernel's file handle on Linux, the inode number on macOS, either signed with
barge.key), so hard links share one.

Give names in the export root that are links to one file. Exit status 0 when
every LOOKUP succeeds and all handles are equal, 1 otherwise.

    python3 tools/protocol/hardlink_fh.py <host> <port> name...
"""

import sys

from readdir_verifier import session
from two_sequence import Client, name, opaque, sequence

PUTROOTFH, LOOKUP, GETFH = 24, 15, 10
OP = {53: "SEQUENCE", PUTROOTFH: "PUTROOTFH", LOOKUP: "LOOKUP", GETFH: "GETFH"}
STATUS = {0: "OK", 2: "NFS4ERR_NOENT", 13: "NFS4ERR_ACCESS", 20: "NFS4ERR_NOTDIR",
          10052: "NFS4ERR_BADSESSION", 10063: "NFS4ERR_SEQ_MISORDERED"}


def main():
    host, port, names = sys.argv[1], int(sys.argv[2]), sys.argv[3:]
    c = Client(host, port)
    sid = session(c)
    handles, failed = [], []
    for seq, n in enumerate(names, 1):
        _, res = c.compound(b"hardlink", [sequence(sid, seq), (PUTROOTFH, b""),
                                          (LOOKUP, opaque(n.encode())), (GETFH, b"")])
        op, st, r = res[-1]
        if op == GETFH and st == 0:
            fh = r.bytes()
            handles.append(fh)
            print(f"{n:<8} GETFH -> OK {fh.hex()}")
        else:
            failed.append(n)
            print(f"{n:<8} {name(OP, op)} -> {name(STATUS, st)}")
    if failed:
        print(f"no handle for {', '.join(failed)}")
        return 1
    if len(set(handles)) > 1:
        print("DIFFERENT handles")
        return 1
    print("same handle")
    return 0


if __name__ == "__main__":
    sys.exit(main())
