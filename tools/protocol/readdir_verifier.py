#!/usr/bin/env python3
"""Continue a READDIR after the directory changed, and verify barge's offset-cookie contract.

Per RFC 8881 §18.23.3 / §18.23.4, a server whose cookies are stable offsets
may return an all-zero cookieverf and ignore incoming verifiers rather than
answering NFS4ERR_NOT_SAME (`src/nfs/files.zig` line 100). Lists <export> with a
small maxcount, creates a file there, continues with the old cookie (expect OK
and all-zero verifier, even with a non-zero verifier), then lists again from
cookie 0 and continues. Exits 0 when it matches, 1 otherwise.

    python3 tools/protocol/readdir_verifier.py <export> [host] [port]
"""

import os
import sys
import time

from two_sequence import Client, channel_attrs, hyper, name, opaque, sequence, word

PUTROOTFH, READDIR = 24, 26
STATUS = {0: "OK", 10027: "NFS4ERR_NOT_SAME", 10005: "NFS4ERR_TOOSMALL", 10003: "NFS4ERR_BAD_COOKIE"}


def session(c):
    """A session for a new client: a random verifier and owner per run, so a
    second run against the same server is not the first run's client coming
    back to a session whose SEQUENCE ids it has already used (SEQ_MISORDERED)."""
    owner = b"readdir_verifier.py " + os.urandom(8).hex().encode()
    status, res = c.compound(b"exchangeid", [(42, os.urandom(8) + opaque(owner)
                                              + word(0x0001_0000) + word(0) + word(0))])
    assert status == 0, f"EXCHANGE_ID {status}"
    r = res[0][2]
    clientid, create_seq = r.hyper(), r.word()    # eir_clientid, eir_sequenceid
    status, res = c.compound(b"createsession", [(43, hyper(clientid) + word(create_seq) + word(0)
                                                 + channel_attrs() + channel_attrs()
                                                 + word(0x4000_0000) + word(1) + word(0))])
    assert status == 0, f"CREATE_SESSION {status}"
    return res[0][2].fixed(16)


class Listing:
    def __init__(self, c, sid):
        self.c, self.sid, self.seq = c, sid, 0

    def readdir(self, cookie, verf, maxcount):
        self.seq += 1
        args = hyper(cookie) + verf + word(maxcount) + word(maxcount) + word(0)
        status, res = self.c.compound(b"readdir", [sequence(self.sid, self.seq), (PUTROOTFH, b""), (READDIR, args)])
        op, st, r = res[-1]
        assert op == READDIR, res
        if st != 0:
            return st, None, [], None
        newverf, entries = r.fixed(8), []
        while r.word():
            cookie, nm = r.hyper(), r.bytes().decode()
            r.fixed(4 * r.word()); r.bytes()          # fattr4: bitmap words, attrlist
            entries.append((cookie, nm))
        return 0, newverf, entries, bool(r.word())


def main():
    if len(sys.argv) < 2:
        sys.exit("usage: readdir_verifier.py <export> [host] [port]")
    export = sys.argv[1]
    host = sys.argv[2] if len(sys.argv) > 2 else "127.0.0.1"
    port = int(sys.argv[3]) if len(sys.argv) > 3 else 20490
    maxcount = 2048
    zero = b"\0" * 8
    bogus = b"\x01" * 8
    c = Client(host, port)
    path = os.path.join(export, f"created-between-{os.getpid()}")
    try:
        l = Listing(c, session(c))

        st, verf, entries, eof = l.readdir(0, zero, maxcount)
        print(f"READDIR cookie 0 -> {name(STATUS, st)}: {len(entries)} entries, last cookie {entries[-1][0]}, eof={eof}, verf {verf.hex()}")
        assert st == 0 and not eof and entries, "listing fit in one reply; use more files or a smaller maxcount"
        old_cookie, old_verf = entries[-1][0], verf

        time.sleep(0.05)
        open(path, "w").close()
        print(f"created {os.path.basename(path)}")

        st1, verf1, more1, eof1 = l.readdir(old_cookie, old_verf, maxcount)
        print(f"READDIR cookie {old_cookie} verf {old_verf.hex()} -> {name(STATUS, st1)}: {len(more1)} entries, eof={eof1}, verf {verf1.hex() if verf1 else None}")

        st2, verf2, more2, eof2 = l.readdir(old_cookie, bogus, maxcount)
        print(f"READDIR cookie {old_cookie} verf {bogus.hex()} -> {name(STATUS, st2)}: {len(more2)} entries, eof={eof2}, verf {verf2.hex() if verf2 else None}")

        st3, verf3, entries3, eof3 = l.readdir(0, zero, maxcount)
        print(f"READDIR cookie 0 -> {name(STATUS, st3)}: {len(entries3)} entries, verf {verf3.hex() if verf3 else None}")
        st4, verf4, more4, eof4 = l.readdir(entries3[-1][0], verf3, maxcount)
        print(f"READDIR cookie {entries3[-1][0]} verf {verf3.hex()} -> {name(STATUS, st4)}: {len(more4)} entries, eof={eof4}")

        ok = (verf == zero and st1 == 0 and verf1 == zero
              and st2 == 0 and verf2 == zero
              and st3 == 0 and verf3 == zero and st4 == 0 and verf4 == zero)
        print("as RFC 8881 §18.23.3/§18.23.4 offset-cookie contract allows" if ok else "WRONG: expected OK and all-zero cookieverf on every READDIR")
        sys.exit(0 if ok else 1)
    finally:
        if os.path.exists(path):
            os.unlink(path)
        c.sock.close()


if __name__ == "__main__":
    main()
