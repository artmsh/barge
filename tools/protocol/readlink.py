#!/usr/bin/env python3
"""READLINK, and the two ways a symlink must not be walked through.

Sends PUTFH <handle> READLINK for every name given and prints the status and
the text. Then forges the handle "/etc/hosts" (well-formed, never issued) and
asks for its GETATTR and PUTFH "/etc" + LOOKUP: with `etc` a symlink to /etc in
the export, the server must refuse (NOTDIR / SYMLINK), not answer with the
server's own /etc/hosts.

    python3 tools/protocol/readlink.py <host> <port> name...
"""

import sys

from readdir_verifier import session
from two_sequence import Client, name, opaque, sequence, word

PUTFH, GETATTR, LOOKUP, READLINK = 22, 9, 15, 27
STATUS = {0: "OK", 2: "NFS4ERR_NOENT", 20: "NFS4ERR_NOTDIR", 21: "NFS4ERR_ISDIR",
          22: "NFS4ERR_INVAL", 10029: "NFS4ERR_SYMLINK", 10083: "NFS4ERR_WRONG_TYPE"}


def main():
    host, port, names = sys.argv[1], int(sys.argv[2]), sys.argv[3:]
    c = Client(host, port)
    sid, seq = session(c), 0

    def run(op, args):
        nonlocal seq
        seq += 1
        _, res = c.compound(b"readlink", [sequence(sid, seq), *([(PUTFH, opaque(args[0]))] if args else []), *op])
        return res

    for n in names:
        res = run([(READLINK, b"")], [("/" + n).encode()])
        op, st, r = res[-1]
        text = r.bytes().decode() if st == 0 else ""
        print(f"READLINK /{n:<9} -> {name(STATUS, st)} {text!r}")
    for h, label in [(b"/etc/hosts", "GETATTR"), (b"/etc", "LOOKUP hosts")]:
        ops = [(GETATTR, word(1) + word(1 << 4))] if label == "GETATTR" else [(LOOKUP, opaque(b"hosts"))]
        res = run(ops, [h])
        op, st, _ = res[-1]
        print(f"PUTFH {h.decode():<11} {label:<12} -> {name(STATUS, st)}")


if __name__ == "__main__":
    main()
