#!/usr/bin/env python3
"""READLINK, symlink-walk refusal, and handle validation.

Resolves each name via PUTROOTFH + LOOKUP + GETFH, sends PUTFH + READLINK,
checks that LOOKUP through the symlink (via PUTROOTFH or PUTFH) returns
NFS4ERR_SYMLINK, checks a flipped-tag handle returns NFS4ERR_STALE, and checks
forged path handles return NFS4ERR_BADHANDLE. Exits 0 on exact match, 1 otherwise.

    python3 tools/protocol/readlink.py <host> <port> name...
"""

import sys

from readdir_verifier import session
from two_sequence import Client, name, opaque, sequence, word

PUTROOTFH, PUTFH, GETFH, GETATTR, LOOKUP, READLINK = 24, 22, 10, 9, 15, 27
STATUS = {0: "OK", 2: "NFS4ERR_NOENT", 20: "NFS4ERR_NOTDIR", 21: "NFS4ERR_ISDIR",
          22: "NFS4ERR_INVAL", 70: "NFS4ERR_STALE", 10001: "NFS4ERR_BADHANDLE",
          10029: "NFS4ERR_SYMLINK", 10052: "NFS4ERR_BADSESSION",
          10063: "NFS4ERR_SEQ_MISORDERED", 10083: "NFS4ERR_WRONG_TYPE"}


def main():
    if len(sys.argv) < 4:
        sys.exit("usage: readlink.py <host> <port> name...")
    host, port, names = sys.argv[1], int(sys.argv[2]), sys.argv[3:]
    c = Client(host, port)
    try:
        sid, seq = session(c), 0

        def run(ops):
            nonlocal seq
            seq += 1
            _, res = c.compound(b"readlink", [sequence(sid, seq), *ops])
            return res

        ok = True
        first_fh = None
        for n in names:
            parts = [p.encode() for p in n.strip("/").split("/") if p]
            if not parts:
                print(f"invalid name {n!r}")
                ok = False
                continue

            res = run([(PUTROOTFH, b""), *[(LOOKUP, opaque(p)) for p in parts], (GETFH, b"")])
            op, st, r = res[-1]
            if op != GETFH or st != 0:
                print(f"LOOKUP /{n:<11} -> {name(STATUS, st)}")
                ok = False
                continue
            fh = r.bytes()
            if first_fh is None:
                first_fh = fh

            res = run([(PUTFH, opaque(fh)), (READLINK, b"")])
            op, st, r = res[-1]
            text = r.bytes().decode() if st == 0 else ""
            print(f"READLINK /{n:<10} -> {name(STATUS, st)} {text!r}")
            ok = ok and op == READLINK and st == 0 and len(text) > 0

            res = run([(PUTROOTFH, b""), *[(LOOKUP, opaque(p)) for p in parts], (LOOKUP, opaque(b"hosts"))])
            op, st, _ = res[-1]
            print(f"LOOKUP /{n}/hosts   -> {name(STATUS, st)}")
            ok = ok and op == LOOKUP and st == 10029

            res = run([(PUTFH, opaque(fh)), (LOOKUP, opaque(b"hosts"))])
            op, st, _ = res[-1]
            print(f"PUTFH {n} LOOKUP hosts -> {name(STATUS, st)}")
            ok = ok and op == LOOKUP and st == 10029

        if first_fh is None:
            sys.exit(1)

        flipped = first_fh[:-1] + bytes([first_fh[-1] ^ 1])
        res = run([(PUTFH, opaque(flipped)), (GETATTR, word(1) + word(1 << 4))])
        op, st, _ = res[-1]
        print(f"PUTFH <flipped-tag> GETATTR      -> {name(STATUS, st)}")
        ok = ok and op == PUTFH and st == 70

        for h, label in [(b"/etc/hosts", "GETATTR"), (b"/etc", "LOOKUP hosts")]:
            ops = [(GETATTR, word(1) + word(1 << 4))] if label == "GETATTR" else [(LOOKUP, opaque(b"hosts"))]
            res = run([(PUTFH, opaque(h)), *ops])
            op, st, _ = res[-1]
            print(f"PUTFH {h.decode():<13} {label:<12} -> {name(STATUS, st)}")
            ok = ok and op == PUTFH and st == 10001

        sys.exit(0 if ok else 1)
    finally:
        c.sock.close()


if __name__ == "__main__":
    main()
