#!/usr/bin/env python3
"""Send COMPOUND {SEQUENCE, PUTROOTFH x N} to barge: N+1 operations.

The session asks for ca_maxoperations 20 (two_sequence.channel_attrs). RFC 8881
§18.36.3: more operations than the session granted is NFS4ERR_TOO_MANY_OPS
(§15.1.3.11). The server knows the session from the SEQUENCE, so the error is
that SEQUENCE's result, and nothing else runs. Exactly 20 operations must pass.
Exit status 0 when 20 -> OK and 21 -> TOO_MANY_OPS, 1 otherwise.

    python3 tools/protocol/too_many_ops.py [host] [port]
"""

import sys

from two_sequence import Client, STATUS, OP, channel_attrs, hyper, name, opaque, sequence, word

OP[24] = "PUTROOTFH"
STATUS[10070] = "NFS4ERR_TOO_MANY_OPS"


def session(c):
    status, res = c.compound(b"exchangeid", [(42, b"two_seq!" + opaque(b"too_many_ops.py")
                                              + word(0x0001_0000) + word(0) + word(0))])
    assert status == 0, f"EXCHANGE_ID {name(STATUS, status)}"
    clientid = res[0][2].hyper()
    status, res = c.compound(b"createsession", [(43, hyper(clientid) + word(1) + word(0)
                                                 + channel_attrs() + channel_attrs()
                                                 + word(0x4000_0000) + word(1) + word(0))])
    assert status == 0, f"CREATE_SESSION {name(STATUS, status)}"
    return res[0][2].fixed(16)


def attempt(c, sessionid, seq, nops):
    ops = [sequence(sessionid, seq)] + [(24, b"")] * (nops - 1)
    status, res = c.compound(b"ops%d" % nops, ops)
    print(f"COMPOUND of {nops} ops -> {name(STATUS, status)}, {len(res)} result{'s' * (len(res) != 1)}")
    for i, (op, st, _) in enumerate(res[:3]):
        print(f"  [{i}] {name(OP, op)} {name(STATUS, st)}")
    return status, res


def main():
    host = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 20490
    c = Client(host, port)
    sid = session(c)
    ok_status, _ = attempt(c, sid, 1, 20)
    bad_status, res = attempt(c, sid, 2, 21)
    ok = (ok_status == 0 and bad_status == 10070
          and [(op, st) for op, st, _ in res] == [(53, 10070)])
    print("as RFC 8881 §18.36.3 requires" if ok else "WRONG: expected 20 ops OK and 21 ops NFS4ERR_TOO_MANY_OPS")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
