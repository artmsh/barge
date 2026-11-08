#!/usr/bin/env python3
"""Send COMPOUND {SEQUENCE, SEQUENCE} to barge and decode the reply.

EXCHANGE_ID and CREATE_SESSION first, for a session the SEQUENCEs can name.
RFC 8881 §15.1.6: a SEQUENCE in any position but the first is
NFS4ERR_SEQUENCE_POS, and the compound stops there. Exit status 0 when the
reply is exactly that, 1 otherwise.

    python3 tools/protocol/two_sequence.py [host] [port]
"""

import socket
import struct
import sys

OP = {42: "EXCHANGE_ID", 43: "CREATE_SESSION", 53: "SEQUENCE"}
STATUS = {0: "OK", 10052: "NFS4ERR_BADSESSION", 10064: "NFS4ERR_SEQUENCE_POS",
          10071: "NFS4ERR_OP_NOT_IN_SESSION"}


def word(v):
    return struct.pack(">I", v)


def hyper(v):
    return struct.pack(">Q", v)


def opaque(b):
    return word(len(b)) + b + b"\0" * (-len(b) % 4)


class Reader:
    def __init__(self, buf):
        self.buf, self.pos = buf, 0

    def fixed(self, n):
        out = self.buf[self.pos:self.pos + n]
        if len(out) != n:
            raise ValueError("reply truncated")
        self.pos += n
        return out

    def word(self):
        return struct.unpack(">I", self.fixed(4))[0]

    def hyper(self):
        return struct.unpack(">Q", self.fixed(8))[0]

    def bytes(self):
        n = self.word()
        out = self.fixed(n)
        self.fixed(-n % 4)
        return out


class Client:
    def __init__(self, host, port):
        self.sock = socket.create_connection((host, port), timeout=5)
        self.xid = 0x0ba12e00

    def recv_exact(self, n):
        out = b""
        while len(out) < n:
            chunk = self.sock.recv(n - len(out))
            if not chunk:
                raise ConnectionError("barge closed the connection")
            out += chunk
        return out

    def compound(self, tag, ops):
        """ops: list of (opcode, argument bytes). Returns (status, [(op, status, Reader)])."""
        self.xid += 1
        cred = word(0) + opaque(b"two_sequence") + word(501) + word(20) + word(0)
        call = (word(self.xid) + word(0) + word(2)   # xid, CALL, RPC 2
                + word(100003) + word(4) + word(1)    # NFS, v4, COMPOUND
                + word(1) + opaque(cred)              # AUTH_SYS
                + word(0) + opaque(b""))              # AUTH_NONE verifier
        call += opaque(tag) + word(1) + word(len(ops))
        for opcode, args in ops:
            call += word(opcode) + args
        self.sock.sendall(word(0x8000_0000 | len(call)) + call)

        mark = struct.unpack(">I", self.recv_exact(4))[0]
        r = Reader(self.recv_exact(mark & 0x7fff_ffff))
        assert r.word() == self.xid, "xid mismatch"
        assert r.word() == 1, "not a REPLY"
        assert r.word() == 0, "MSG_DENIED"
        r.word(); r.bytes()                           # verifier
        stat = r.word()
        assert stat == 0, f"accept status {stat}"
        status = r.word()
        r.bytes()                                     # tag
        results = []
        for _ in range(r.word()):
            op, st = r.word(), r.word()
            results.append((op, st, r))
            if st != 0:
                break
            # skip the body of the results this client parses itself
            if op == 53:
                r.fixed(16 + 5 * 4)
            elif op in (42, 43):
                break                                 # only ever the sole op here
        return status, results


def sequence(sessionid, seq):
    return (53, sessionid + word(seq) + word(0) + word(0) + word(0))


def channel_attrs():
    return word(0) + word(36864) + word(36864) + word(4096) + word(20) + word(64) + word(0)


def name(table, v):
    return f"{table.get(v, '?')} ({v})"


def main():
    host = sys.argv[1] if len(sys.argv) > 1 else "127.0.0.1"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 20490
    c = Client(host, port)

    status, res = c.compound(b"exchangeid", [(42, b"two_seq!" + opaque(b"two_sequence.py")
                                              + word(0x0001_0000) + word(0) + word(0))])
    assert status == 0, f"EXCHANGE_ID {name(STATUS, status)}"
    clientid = res[0][2].hyper()

    status, res = c.compound(b"createsession", [(43, hyper(clientid) + word(1) + word(0)
                                                 + channel_attrs() + channel_attrs()
                                                 + word(0x4000_0000) + word(1) + word(0))])
    assert status == 0, f"CREATE_SESSION {name(STATUS, status)}"
    sessionid = res[0][2].fixed(16)
    print(f"session {sessionid.hex()}")

    status, res = c.compound(b"two_sequence", [sequence(sessionid, 1), sequence(sessionid, 1)])
    print(f"COMPOUND {{SEQUENCE, SEQUENCE}} -> {name(STATUS, status)}, {len(res)} result{'s' * (len(res) != 1)}")
    for i, (op, st, _) in enumerate(res):
        print(f"  [{i}] {name(OP, op)} {name(STATUS, st)}")

    want = [(53, 0), (53, 10064)]
    ok = status == 10064 and [(op, st) for op, st, _ in res] == want
    print("as RFC 8881 §15.1.6 requires" if ok else "WRONG: expected NFS4ERR_SEQUENCE_POS on the second SEQUENCE")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
