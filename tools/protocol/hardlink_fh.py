#!/usr/bin/env python3
"""Two names for one inode: do they get one filehandle?

Sends PUTROOTFH LOOKUP <name> GETFH for every name given and prints the handle
as hex. RFC 8881 4.2.1: two names that are the same file SHOULD have the same
handle. With path handles they never do.

    python3 tools/protocol/hardlink_fh.py <host> <port> name...
"""

import sys

from readdir_verifier import session
from two_sequence import Client, name, opaque, sequence

PUTROOTFH, LOOKUP, GETFH = 24, 15, 10
STATUS = {0: "OK", 2: "NFS4ERR_NOENT"}


def main():
    host, port, names = sys.argv[1], int(sys.argv[2]), sys.argv[3:]
    c = Client(host, port)
    sid = session(c)
    handles = []
    for seq, n in enumerate(names, 1):
        _, res = c.compound(b"hardlink", [sequence(sid, seq), (PUTROOTFH, b""),
                                          (LOOKUP, opaque(n.encode())), (GETFH, b"")])
        op, st, r = res[-1]
        fh = r.bytes() if st == 0 else b""
        handles.append(fh)
        print(f"{n:<8} GETFH -> {name(STATUS, st)} {fh.hex()} ({fh!r})")
    if len(handles) > 1:
        print("same handle" if len(set(handles)) == 1 else "DIFFERENT handles")


if __name__ == "__main__":
    main()
