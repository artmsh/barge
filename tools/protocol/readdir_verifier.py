#!/usr/bin/env python3
"""Continue a READDIR after the directory changed, and show what barge answers.

RFC 8881 §18.23.3: cookieverf is zero on cookie 0; on any other cookie it
must match what the READDIR that handed out the cookie returned, otherwise
NFS4ERR_NOT_SAME. Lists <export> with a small maxcount, creates a file there,
then continues with the old cookie and verifier (expect NOT_SAME) and again
after a fresh listing from cookie 0 (expect OK). Exit status 0 on exactly
that. Needs write access to <export>, and barge running on it.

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
    export = sys.argv[1]
    host = sys.argv[2] if len(sys.argv) > 2 else "127.0.0.1"
    port = int(sys.argv[3]) if len(sys.argv) > 3 else 20490
    maxcount = 2048
    zero = b"\0" * 8
    c = Client(host, port)
    l = Listing(c, session(c))

    st, verf, entries, eof = l.readdir(0, zero, maxcount)
    print(f"READDIR cookie 0 -> {name(STATUS, st)}: {len(entries)} entries, last cookie {entries[-1][0]}, eof={eof}, verf {verf.hex()}")
    assert st == 0 and not eof, "listing fit in one reply; use more files or a smaller maxcount"
    old_cookie, old_verf = entries[-1][0], verf

    time.sleep(0.05)
    path = os.path.join(export, f"created-between-{os.getpid()}")
    open(path, "w").close()
    print(f"created {os.path.basename(path)}")

    st, _, _, _ = l.readdir(old_cookie, old_verf, maxcount)
    print(f"READDIR cookie {old_cookie} verf {old_verf.hex()} -> {name(STATUS, st)}")
    stale_ok = st == 10027

    st, verf, entries, eof = l.readdir(0, zero, maxcount)
    print(f"READDIR cookie 0 -> {name(STATUS, st)}: {len(entries)} entries, verf {verf.hex()}")
    st, _, more, eof = l.readdir(entries[-1][0], verf, maxcount)
    print(f"READDIR cookie {entries[-1][0]} verf {verf.hex()} -> {name(STATUS, st)}: {len(more)} entries, eof={eof}")
    os.unlink(path)

    ok = stale_ok and st == 0
    print("as RFC 8881 §18.23.3 requires" if ok else "WRONG: expected NOT_SAME on the stale verifier, OK on the fresh one")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
