#!/usr/bin/env python3
"""A random walk through one real barge with several clients, checked after every step against a model of the specs.

    BARGE=path simulate.py [--seed N] [--seeds N] [--steps N] [--profile state|data|recovery] [--allow FLAG] [--replay FILE]

A step is a tuple of plain values, chosen from a weighted menu with the model at hand. The model holds the namespace and
bytes, opens, locks, delegations, leases and grace, as openspec/specs and RFC 8881 and 7862 state them; where they leave
a choice it takes either answer and follows the server's. After a step it wants the status in the allowed set, the tree on
the disk and through NFS equal to its own, change attributes that moved, the stateid sequence rules and a live process; at
the end nothing may be left: client ids can be destroyed, every file opened for all with deny BOTH, descriptors are back.
A failure is shrunk, by leaving out steps while it stays the same, and printed with its seed; --replay runs such a list.
AVOID names the known gaps the menu keeps away from, so that they hide nothing else; --allow lets one back in.
"""
import argparse, ast, hashlib, itertools, os, random, struct, subprocess, sys, time
from types import SimpleNamespace
import nfs4
from nfs4 import (ALLOCATE, ANON, BYPASS, CLAIM_PREVIOUS, CLONE, CLOSE, COMMIT, COPY, CREATE, CbReply, DEALLOCATE, DELEGRETURN, DESTROY_CLIENTID, DESTROY_SESSION, EXCLUSIVE4_1, FREE_STATEID, Ftype, GETATTR, GETFH,
                  GUARDED, LINK, LOCK, LOCKT, LOCKU, NfsError, OPEN, OPEN_DOWNGRADE, Op, PUTFH, READ, READ_PLUS,
                  RECLAIM_COMPLETE, REMOVE, RENAME, SAVEFH, SEEK, SETATTR, SeqFlag, Server, Status, Stateid, TEST_STATEID,
                  TO_EOF, UNCHECKED, WRITE)

linux = sys.platform == 'linux'
AVOID = {
    'special-target': 'COPY, CLONE, ALLOCATE and DEALLOCATE refuse the special stateids for the file they write',
    'truncate-denied': 'an OPEN that truncates empties the file before SHARE_DENIED',
    'copy-past-end': 'COPY of a range past the end of the source is OK and short, not INVAL',
    'lockt-type': 'LOCKT of a directory or symlink is OK',
    'read-nothing': 'READ of 0 bytes before the end of a file sends the rest of it after the reply (Darwin sendfile)',
    'same-second': 'a restart within one second of the last start repeats its write verifier, client ids and stateids',
    'copy-seqid': 'COPY takes any seqid in its stateids',
    'free-seqid': 'FREE_STATEID takes an old seqid',
    'reboot-in-grace': 'grace runs on after a recorded client came back, rebooted and sent RECLAIM_COMPLETE',
    'unconfirmed-reboot': 'EXCHANGE_ID with a new verifier drops the state of the owner before any CREATE_SESSION confirms it',
    'tick': 'change is the ctime, which stands still for a clock tick on ext4 and btrfs: a second change within it does not show',
    'symlink-setattr': 'SETATTR of a symlink: mode is IO on Linux; the macOS build changes the target instead, wherever it is',
    'deny-delegated': 'OPEN with deny READ beside another client\'s delegation is SHARE_DENIED and recalls nothing',
    'open-delegated': 'OPEN for writing beside another client\'s delegation is granted and recalls nothing',
    'deleg-seqid': 'any seqid is taken in a delegation stateid',
    'rename-recalls': 'RENAME of a missing name recalls the delegation of the file it would have replaced',
    'recall-session': 'a recall that waits for a back channel is not sent on the one of a new session',
    'badhandle-all': 'BADHANDLE to one CB_RECALL frees every recalled delegation the client has on a removed file',
    'lock-owner-opens': 'one lock-owner under two opens of a file gets one stateid for both',
}
OK, S, END = Status.OK, Status, 2**64
PROFILES = dict(state=dict(lease=30), data=dict(lease=30), recovery=dict(lease=2))
SWEEP = 1  # min(10, max(1, lease / 3)) at the only lease that ever runs out here


class Gap(Exception):
    """The server and the model disagree. key names the disagreement, for shrinking and counting."""
    def __init__(self, key, text=''): super().__init__(f'{key}: {text}' if text else key); self.key = key
class Skip(Exception):
    """The step has nothing to work on (in a shrunk list), or the client learned that its session is gone."""


class Node:
    """A file, directory or symlink ('f', 'd', 'l'); data holds a symlink's target."""
    def __init__(self, kind, data=b'', mode=None):
        self.kind, self.data, self.mode, self.kids, self.links = kind, bytearray(data), mode, {}, 1
        self.version, self.seen, self.fh, self.ino, self.verifier, self.quiet = 0, None, None, None, None, 0

class State:
    """An open, lock or delegation stateid. due is when a delegation's recall began, maybe that it could have,
    called that its CB_RECALL came, loose that local writers may pass."""
    def __init__(self, kind, id, c, node, sid, owner=None, access=0, deny=0, open=None):
        self.kind, self.id, self.c, self.node, self.sid, self.owner, self.open = kind, id, c, node, sid, owner, open
        self.access, self.deny, self.modes, self.alive, self.ranges = access, deny, [(access, deny)], True, []
        self.due, self.maybe, self.called, self.rejected, self.revoked, self.loose, self.unasked = None, False, False, False, False, False, False

class Party:
    """A client: mounted says the server still has its session, belief what it held when it lost that."""
    def __init__(self, i, nfs):
        self.i, self.nfs, self.name, self.record = i, nfs, f'client {i}', hashlib.md5(nfs.owner).hexdigest()
        self.mounted = self.complete = self.back = self.asked = True  # asked: CREATE_SESSION asked for a back channel
        self.lapsed = self.unsure = self.announce = self.mute = False
        self.sent, self.last, self.belief, self.taken = time.monotonic(), None, [], 0


def overlap(a, b): return a[0] < b[1] and b[0] < a[1]
def carve(ranges, a, b):
    """The ranges without [a, b)."""
    return [r for s, e, t in ranges for r in ((s, min(e, a), t), (max(s, b), e, t)) if r[0] < r[1]]
def span(offset, length): return offset, END if length == TO_EOF or offset + length >= TO_EOF else offset + length
def invalid(offset, length): return not length or length != TO_EOF and offset + length > TO_EOF


class Sim:
    def __init__(self, profile='state', allow=(), parties=3):
        self.lease, self.profile, self.avoid = PROFILES[profile]['lease'], profile, set(AVOID) - set(allow)
        self.srv = Server(lease=self.lease, dirs=['d', 'e'])
        self.parties, self.nodes, self.states, self.others = [], {0: Node('d'), 1: Node('d'), 2: Node('d')}, {}, set()
        self.racing = False
        self.look, self.count, self.grace, self.verifier, self.old_verifiers, self.lose = set(), 0, None, None, set(), False
        self.nodes[0].kids = {'d': self.nodes[1], 'e': self.nodes[2]}
        for n, (d, name, size) in enumerate([(0, 'a', 5000), (0, 'b', 0), (1, 'a', 100)], 3):
            self.nodes[n] = self.nodes[d].kids[name] = Node('f', b'i' * size, 0o644)
        self.n_parties = parties
    def __enter__(self):
        self.started = time.time()
        self.srv.__enter__()
        for n in 3, 4, 5:
            path = os.path.join(self.srv.export, self.path(self.nodes[n]))
            with open(path, 'wb') as f: f.write(self.nodes[n].data)
            os.chmod(path, self.nodes[n].mode)
        self.base = self.descriptors()
        self.observer = self.srv.client('observer')
        self.parties = [Party(i, self.srv.client(f'party-{i}')) for i in range(self.n_parties)]
        for node in self.nodes.values(): node.fh = self.observer.walk(self.path(node))
        self.look = set(self.nodes.values())
        self.check()
        return self
    def __exit__(self, *error): self.srv.__exit__(*error)

    # the model's questions
    def party(self, i): return self.parties[i]
    def node(self, n):
        if n not in self.nodes: raise Skip
        return self.nodes[n]
    def state(self, id, kind=None):
        if id not in self.states or kind and self.states[id].kind != kind: raise Skip
        return self.states[id]
    def path(self, node, top=0, at=''):
        """A path of the node below the export, None when it has no name left."""
        top = self.nodes[top] if top == 0 else top
        if node is top: return at
        for name, kid in top.kids.items():
            if kid is node: return f'{at}/{name}'.lstrip('/')
            if kid.kind == 'd' and (found := self.path(node, kid, f'{at}/{name}')): return found
        return None
    def on_disk(self, node):
        if (path := self.path(node)) is None: raise Skip
        return os.path.join(self.srv.export, path)
    def alive(self, kind, node=None, c=None):
        return [s for s in self.states.values() if s.alive and s.kind == kind and (node is None or s.node is node) and (c is None or s.c is c)]
    def handle(self, node):
        """What PUTFH of the node must and may answer."""
        if node.links or node is self.nodes[0]: return set(), set()
        if node.kind == 'd': return {S.STALE}, set()
        held = self.alive('open', node) or [d for d in self.alive('deleg', node) if not d.revoked]
        if self.alive('deleg', node) and not self.alive('open', node): return set(), {S.STALE}
        return (set(), set() if linux else {S.STALE}) if held else ({S.STALE}, set())
    def regular(self, node): return {'f': set(), 'd': {S.ISDIR, S.WRONG_TYPE, S.INVAL}, 'l': {S.SYMLINK, S.WRONG_TYPE, S.INVAL}}[node.kind]
    def in_grace(self):
        """True, False, or None when the clock leaves it open."""
        if not self.grace: return False
        return True if time.monotonic() < self.grace.low else None
    def stateid(self, spec, c, node, want=0):
        """A stateid argument, and what it must and may be answered; want is the access an I/O needs."""
        if spec in ('anon', 'bypass'):
            must, may = set(), set()
            if not (spec == 'bypass' and want == 1):
                if against := [o for o in self.alive('open', node) if o.deny & want]:
                    (may if all(o.c.lapsed for o in against) else must).add(S.SHARE_DENIED)
                if self.grace and self.grace.deny: (must if self.in_grace() else may).add(S.GRACE)
            return must, may
        how, s = spec[0], self.state(spec[1])
        if not s.alive or s.c is not c or s.node is not node: return {S.BAD_STATEID}, set()
        if s.revoked: return {S.DELEG_REVOKED} | ({S.BAD_STATEID} if want == 2 else set()), set()
        if how == 'future': return {S.BAD_STATEID}, set()
        if how == 'old' and s.sid.seqid > 1: return {S.OLD_STATEID}, set()
        if s.kind == 'deleg': return ({S.OPENMODE, S.BAD_STATEID} if want == 2 else set()), ({S.DELEG_REVOKED, S.BAD_STATEID} if self.doubtful(s) else set())
        lacks = want & ~(s.open or s).access
        return ({S.OPENMODE} if lacks == 2 else set()), ({S.OPENMODE} if lacks == 1 else set())
    def wire(self, spec):
        if spec in ('anon', 'bypass'): return ANON if spec == 'anon' else BYPASS
        seqid, other = self.state(spec[1]).sid
        return Stateid(dict(now=seqid, zero=0, old=seqid - 1, future=seqid + 1)[spec[0]], other)

    # talking to the server
    def alone(self):
        if self.srv.proc.poll() is not None: raise Gap('barge died', '\n'.join(self.srv.log.splitlines()[-25:]))
    def send(self, c, ops, cached=False, slot=0):
        if c.nfs.conn.error: c.nfs.reconnect(); c.back = False  # the server was restarted
        try:
            if not c.mounted:
                r = c.nfs.call(ops)
                if r.status != S.BADSESSION: raise Gap('a session outlived its client', f'{c.name} got {r}')
                raise Skip
            c.sent = time.monotonic()
            lose, self.lose = self.lose, False
            call = c.nfs.start(ops, cachethis=cached or lose, slot=slot)
            if lose:  # the reply is lost with the connection; the resend must run it once in all
                c.back, seen = None, self.srv.log.count('connection closed') + len(c.nfs.conns)
                c.nfs.reconnect()
                end = time.monotonic() + 5
                while (r := c.nfs.resend(call)).status == S.DELAY and r[0].op == Op.SEQUENCE:
                    if time.monotonic() > end: raise Gap('the slot of a lost reply stays busy')
                    time.sleep(0.005)
                self.srv.wait_log('connection closed', seen)
            else: r = c.nfs.finish(call)
            c.last = SimpleNamespace(call=call, cached=cached or lose, raw=r.raw)
        except (OSError, EOFError) as e:
            time.sleep(0.05)
            self.alone()
            raise Gap(f'no reply: {type(e).__name__}', f'{c.name} {e}') from None
        return self.replied(c, r)
    def reconnect(self, c):
        """New connections for old; the server has seen the old ones end, and with them the back channel."""
        n = self.srv.log.count('connection closed') + sum(not k.error for k in c.nfs.conns)
        c.nfs.reconnect()
        self.srv.wait_log('connection closed', n)
        c.back = c.mute = False
    def replied(self, c, r):
        if r.sequence is None:
            if r.status == S.BADSESSION and c.unsure: self.release(c); raise Skip
            raise Gap(f'SEQUENCE {r.status.name}', c.name)
        c.lapsed = c.unsure = False
        flags = r.sequence.flags
        told = SeqFlag.RESTART_RECLAIM_NEEDED
        if self.in_grace() is not None and c.announce != bool(flags & told) and not any(x.op == Op.RECLAIM_COMPLETE for x in r):
            raise Gap('RESTART_RECLAIM_NEEDED ' + ('missing' if c.announce else 'without reason'), c.name)
        if flags & SeqFlag.CB_PATH_DOWN and c.back is True: raise Gap('CB_PATH_DOWN with the back channel up', c.name)
        revoked = [d for d in self.alive('deleg', c=c) if d.revoked or self.doubtful(d)]
        if flags & SeqFlag.RECALLABLE_STATE_REVOKED and not revoked: raise Gap('RECALLABLE_STATE_REVOKED without reason', c.name)
        if any(d.revoked and d.due and time.monotonic() < d.due + 10 * self.lease for d in revoked) and not flags & SeqFlag.RECALLABLE_STATE_REVOKED: raise Gap('RECALLABLE_STATE_REVOKED missing', c.name)
        if flags & ~0x141: raise Gap(f'SEQUENCE flags {flags:#x}', c.name)
        return r
    def expect(self, r, must, may=()):
        """Whether the compound succeeded; Gap if it may not, or may not fail so."""
        allowed = set(must) | set(may) if must else {OK, *may}
        if r.status in allowed: return r.status == OK
        if self.racing and r.status == S.DELAY: return False
        names = lambda x: '/'.join(sorted(s.name for s in x))
        raise Gap(f'{getattr(r[-1].op, "name", r[-1].op)} {getattr(r.status, "name", r.status)}, not {names(allowed)}')
    def release(self, c):
        """The server let go of the client."""
        for s in self.states.values():
            if s.alive and s.c is c: s.alive = False; c.belief.append(s)
        c.mounted = c.unsure = c.lapsed = c.announce = False
    def yield_to(self, holders, granted):
        """Courtesy clients in the way of a granted request are gone; of a refused one, maybe."""
        for h in {s.c for s in holders if s.c.lapsed}:
            if granted: self.release(h)
            else: h.unsure = True

    # delegations
    def doubtful(self, d):
        """Whether the clock, or the client's own BADHANDLE for a removed file, may have ended the delegation."""
        if d.maybe and d.due is None and not d.c.back: return True
        return d.due is not None and not d.revoked and (time.monotonic() > d.due + self.lease - 0.3 or d.rejected and not d.node.links or d.unasked or not d.c.asked)
    def settle(self, *nodes):
        """Ask the holders of delegations on these nodes whether an unanswered recall has ended in a revocation."""
        for d in [d for n in nodes if n for d in self.alive('deleg', n)]:
            if not self.doubtful(d): continue
            r = self.send(d.c, [TEST_STATEID(d.sid)])
            if r.value == [S.DELEG_REVOKED]: d.revoked = True
            elif r.value == [S.BAD_STATEID] and (d.rejected or not d.node.links): d.alive = False
            elif r.value != [OK]: raise Gap(f'TEST_STATEID of a recalled delegation: {r.value}')
            elif d.due and time.monotonic() > d.due + self.lease + SWEEP + 1.5: raise Gap('a recall was never revoked')
    def busy(self, c, *nodes):
        """Whether delegations of other clients on these nodes make a change wait: what it must and may be answered."""
        held = [d for n in nodes if n for d in self.alive('deleg', n) if d.c is not c and not d.revoked]
        return ({S.DELAY}, set()) if any(not self.doubtful(d) for d in held) else (set(), {S.DELAY} if held else set())
    def changing(self, c, r, *nodes):
        """After a change by c to delegated nodes: the others' delegations are recalled if it had to wait."""
        held = [d for n in nodes for d in self.alive('deleg', n) if d.c is not c and not d.revoked]
        for d in held if r.status != OK else (): d.maybe = True  # refused before or after it was asked for
        if r.status == S.DELAY and held:
            if len({d.node for d in held}) == 1:  # of two, either may be asked for first
                held[0].node.quiet = time.monotonic() + 30
                self.recalled(held[0].node, but=c)

    def recall(self, d):
        """The delegation's recall is due: see it arrive."""
        if d.due is None: d.due = time.monotonic()
        d.unasked = d.unasked or not d.c.asked  # revoked at once
        end = time.monotonic() + 3
        while d.c.back is True and not (d.c.mute or d.c.unsure) and d.c.mounted and not d.called:
            self.callbacks()
            if time.monotonic() > end: raise Gap('no CB_RECALL', f'of {d.id} to {d.c.name}')
            time.sleep(0.001)
    def callbacks(self):
        for c in self.parties:
            while c.taken < len(c.nfs.callbacks):
                cb = c.nfs.callbacks[c.taken]
                c.taken += 1
                if 4 not in cb.ops: continue
                d = next((s for s in self.states.values() if s.kind == 'deleg' and s.sid.other == cb.stateid.other), None)
                if not d: raise Gap('CB_RECALL of an unknown stateid')
                if d.due is None and not d.maybe: raise Gap('CB_RECALL without reason', f'of {d.id} to {c.name}')
                d.due = d.due or cb.time
                if cb.fh != d.node.fh: raise Gap('CB_RECALL with another handle')
                d.called, c.mute = True, c.mute or cb.answer.drop  # one slot: after a call without an answer, no other
                if cb.answer.sequence == 0 and not cb.answer.drop:
                    d.rejected = d.rejected or cb.answer.recall != 0
                    if cb.answer.recall == S.BADHANDLE and 'badhandle-all' in self.avoid:
                        for x in self.alive('deleg'): x.rejected = x.rejected or x.c is c
    def granted(self, id, c, node, given, access, want, reclaim=False):
        if given is None: return
        writers = [o for o in self.alive('open', node) if o.access & 2]
        old = next((d for d in self.alive('deleg', node, c) if d.sid.other == given.stateid.other), None)
        for bad, why in ((not linux, 'off Linux'), (given.type != 1, 'for writing'), (access & 2, 'to a write open'), (c.back is False, 'without a back channel'),
                         (writers, 'beside a writer'), (want == 0x400, 'against WANT_NO_DELEG'), (not old and time.monotonic() < node.quiet, 'soon after a recall'),
                         (given.recall != reclaim, 'with the wrong recall flag')):
            if bad: raise Gap(f'a delegation {why}', f'to {c.name}')
        if old: old.sid = given.stateid; return
        self.fresh(given.stateid)
        self.states[-id] = State('deleg', -id, c, node, given.stateid)
        self.states[-id].maybe = not node.links  # recalled at the holder's next change
        if reclaim: self.states[-id].due, self.states[-id].called = time.monotonic(), True  # the reply is the recall
        self.states[-id].loose = reclaim
    def fresh(self, sid):
        if sid.seqid != 1 or sid.other in self.others: raise Gap('a new stateid is not new', str(sid))
        self.others.add(sid.other)
    def moved(self, s, sid):
        if sid != (s.sid.seqid + 1, s.sid.other): raise Gap('a stateid did not move by one', f'{s.sid} -> {sid}')
        s.sid = sid

    # the model's changes
    def touch(self, *nodes):
        for n in nodes: n.version += 1; self.look.add(n)
    def unlink(self, d, name):
        node = d.kids.pop(name)
        node.links -= 1
        self.touch(d, node)
        if not node.links: self.last_name(node)
        return node
    def last_name(self, node):
        for d in self.alive('deleg', node): d.due = d.due or time.monotonic()
    def put(self, node, offset, data):
        if not data: return
        if len(node.data) < offset: node.data.extend(bytes(offset - len(node.data)))
        node.data[offset:offset + len(data)] = data
        self.touch(node)
    def cinfo(self, d, info):
        """change_info4 of a directory just changed, before touch()."""
        if info.before == info.after and 'tick' not in self.avoid: raise Gap('cinfo did not move')
        if info.atomic and d.seen and d.seen.version == d.version and info.before != d.seen.change: raise Gap('cinfo.before is not the last change')
    def verified(self, value):
        """A write verifier: it stays while nothing failed, and moves with a restart."""
        if value in self.old_verifiers: raise Gap('the write verifier outlived a restart')
        if self.verifier not in (None, value): raise Gap('the write verifier moved')
        self.verifier = value
    def failed(self, r):
        if r.status not in (OK, S.DELAY, S.STALE): self.verifier = None

    # steps: a generator yields (client, operations) and gets the reply; what it may be is worked out only then
    def op_open(self, id, i, owner, where, access, deny, how=None, empty=False, want=0):
        """where: (directory, name), or a node for CLAIM_FH."""
        c, named = self.party(i), isinstance(where, tuple)
        d = self.node(where[0]) if named else None
        node = d.kids.get(where[1]) if named else self.node(where)
        if id in self.states: raise Skip
        self.settle(node)
        attrs = {'mode': 0o640} | ({'size': 0} if empty else {})
        verifier = struct.pack('>II', id, 7)
        if how == EXCLUSIVE4_1: attrs = {'mode': 0o640}
        r = yield c, [PUTFH(d.fh if named else node.fh), OPEN(where[1] if named else None, access | want, deny, owner=owner, create=how, attrs=attrs, verifier=verifier), GETFH()]
        node = d.kids.get(where[1]) if named else node
        must, may = self.handle(d or node)
        if not c.complete: must.add(S.GRACE)
        elif self.grace and (deny & 1 or self.grace.deny): (must if self.in_grace() else may).add(S.GRACE)
        own, against, cut = None, [], False
        if named and not node:
            if how is None and d.links | (d is self.nodes[0]): must.add(S.NOENT)
        elif node:
            cut = how == UNCHECKED and empty
            if how in (GUARDED, EXCLUSIVE4_1): must.add(S.EXIST)
            must |= self.regular(node) if node.kind == 'd' or how is None else self.regular(node) | ({S.EXIST} if node.kind != 'f' else set())
            own = next((o for o in self.alive('open', node, c) if o.owner == owner), None)
            against = [o for o in self.alive('open', node) if o is not own and (o.access & deny or o.deny & access)]
            if own and (own.access & deny or own.deny & access): may.add(S.SHARE_DENIED)
            if any(not o.c.lapsed for o in against): must.add(S.SHARE_DENIED)
            elif against and not node.links: may.add(S.STALE)  # only the client let go of held the file
            wait, maybe = self.busy(c, node)
            if cut: must |= wait
            may |= maybe | (wait if access & 2 or deny & 1 else set())
            if deny & 1 and 'deny-delegated' in self.avoid and any(x.c is not c for x in self.alive('deleg', node)): may.add(S.SHARE_DENIED)
        ok = self.expect(r, must, may)
        self.yield_to(against, ok)
        if node and deny & 1: self.yield_to([x for x in self.alive('deleg', node) if x.c is not c], False)
        if node and (cut or access & 2 or deny & 1):
            self.changing(c, r, node)
            if ok:
                for x in self.alive('deleg', node):
                    if x.c is not c: x.maybe = True
                    elif access & 2 and x.due: x.loose = True
                if not wait <= {r.status} and 'open-delegated' not in self.avoid: raise Gap('OPEN against a delegation', self.path(node))
        if not ok: return
        out = r.get(Op.OPEN)
        if not out.rflags & 4: raise Gap('OPEN without LOCKTYPE_POSIX')
        if named and not node:
            node = self.nodes[id] = d.kids[where[1]] = Node('f', b'', 0o640)
            node.fh = r.value
            self.cinfo(d, out.cinfo)
            self.touch(d, node)
        elif cut and node.data: node.data.clear(); self.touch(node)
        if node.fh != r.value: raise Gap('OPEN gave another handle')
        if own: self.moved(own, out.stateid); own.access |= access; own.deny |= deny; own.modes.append((access, deny))
        else:
            self.fresh(out.stateid)
            self.states[id] = State('open', id, c, node, out.stateid, owner, access, deny)
        self.look.add(node)
        self.granted(id, c, node, out.delegation, (own or self.states[id]).access, want)
    def op_close(self, i, id, how):
        c, s = self.party(i), self.state(id, 'open')
        r = yield c, [PUTFH(s.node.fh), CLOSE(self.wire((how, id)))]
        must, may = self.handle(s.node)
        bad = self.stateid((how, id), c, s.node)
        locks = [x for x in self.alive('lock') if x.open is s]
        if not bad[0] and any(x.ranges for x in locks): must.add(S.LOCKS_HELD)
        if not self.expect(r, must | bad[0], may | bad[1]): return
        for x in s, *locks: x.alive = False
        self.look.add(s.node)
    def op_downgrade(self, i, id, how, access, deny):
        c, s = self.party(i), self.state(id, 'open')
        r = yield c, [PUTFH(s.node.fh), OPEN_DOWNGRADE(self.wire((how, id)), access, deny)]
        (must, may), bad = self.handle(s.node), self.stateid((how, id), c, s.node)
        if not access or access & ~s.access or deny & ~s.deny: must.add(S.INVAL)
        subsets = [set(x) for n in range(1, len(s.modes) + 1) for x in itertools.combinations(s.modes[-6:], n)]
        def union(k, bits): return any(bits == sum({b for b in (1, 2) for m in x if m[k] & b}) for x in subsets)
        if not union(0, access) or deny and not union(1, deny): may.add(S.INVAL)
        if not self.expect(r, must | bad[0], may | bad[1]): return
        self.moved(s, r.value)
        s.access, s.deny, s.modes = access, deny, [(access, deny)]
    def op_lock(self, id, i, oid, owner, type, offset, length, again=False):
        """again sends the open's stateid and the owner although the lock state exists."""
        c, s = self.party(i), self.state(oid, 'open')
        mine = next((x for x in self.alive('lock', s.node) if x.open is s and x.owner == owner), None)
        r = yield c, [PUTFH(s.node.fh), LOCK(type, offset, length, mine.sid) if mine and not again else LOCK(type, offset, length, s.sid, owner=owner)]
        (must, may), bad = self.handle(s.node), self.stateid(('now', oid), c, s.node)
        must, may = must | bad[0], may | bad[1]
        write, (a, b) = type in (2, 4), span(offset, length)
        if invalid(offset, length): must.add(S.INVAL)
        if not c.complete: must.add(S.GRACE)
        elif self.grace: (must if self.in_grace() else may).add(S.GRACE)
        if not s.access & (2 if write else 1): may.add(S.OPENMODE)
        against = [x for x in self.alive('lock', s.node) if (x.c, x.owner) != (c, owner) and any(overlap((a, b), y) and (write or y[2] == 2) for y in x.ranges)]
        if any(not x.c.lapsed for x in against): must.add(S.DENIED)
        ok = self.expect(r, must, may)
        self.yield_to(against, ok)
        if r.status == S.DENIED: self.denied(r.value, against, a, b)
        if not ok: return
        if mine: self.moved(mine, r.value)
        else:
            self.fresh(r.value)
            mine = self.states[id] = State('lock', id, c, s.node, r.value, owner, open=s)
        for x in self.alive('lock', s.node, c):
            if x.owner == owner: x.ranges = carve(x.ranges, a, b)
        mine.ranges.append((a, b, 2 if write else 1))
    def denied(self, v, against, a, b):
        x = span(v.offset, v.length)
        for h in against:
            if v.owner == h.owner and v.clientid == h.c.nfs.clientid and overlap(x, (a, b)):
                left = [x]
                for y in h.ranges:
                    if y[2] == v.type: left = [(p, q) for p, q, _ in carve([(*z, 0) for z in left], y[0], y[1])]
                if not left: return
        raise Gap('DENIED names no lock in the way', str(vars(v)))
    def op_lockt(self, i, n, owner, type, offset, length):
        c, node = self.party(i), self.node(n)
        r = yield c, [PUTFH(node.fh), LOCKT(type, offset, length, owner)]
        (must, may), (a, b), write = self.handle(node), span(offset, length), type in (2, 4)
        must |= self.regular(node)
        if invalid(offset, length): must.add(S.INVAL)
        if self.grace: may.add(S.GRACE)
        if not c.complete: may.add(S.GRACE)
        against = [x for x in self.alive('lock', node) if (x.c, x.owner) != (c, owner) and any(overlap((a, b), y) and (write or y[2] == 2) for y in x.ranges)]
        if any(not x.c.lapsed for x in against): must.add(S.DENIED)
        ok = self.expect(r, must, may)
        self.yield_to(against, ok)
        if r.status == S.DENIED: self.denied(r.value, against, a, b)
    def op_locku(self, i, id, how, offset, length):
        c, s = self.party(i), self.state(id, 'lock')
        r = yield c, [PUTFH(s.node.fh), LOCKU(offset, length, self.wire((how, id)))]
        (must, may), bad, (a, b) = self.handle(s.node), self.stateid((how, id), c, s.node), span(offset, length)
        if invalid(offset, length): must.add(S.INVAL)
        if not self.expect(r, must | bad[0], may | bad[1]): return
        self.moved(s, r.value)
        for x in self.alive('lock', s.node, c):
            if x.owner == s.owner: x.ranges = carve(x.ranges, a, b)
    def op_free(self, i, id, how):
        c, s = self.party(i), self.state(id)
        if s.kind == 'deleg': self.settle(s.node)
        r = yield c, [FREE_STATEID(self.wire((how, id)))]
        must, may = self.stateid((how, id), c, s.node)
        if s.alive and s.c is c and not s.revoked and (s.kind != 'lock' or s.ranges): must.add(S.LOCKS_HELD)
        if s.revoked and s.alive and s.c is c: must, may = set(), set()
        if self.expect(r, must, may): s.alive = False
    def op_test(self, i, specs):
        c = self.party(i)
        self.settle(*{self.state(s[1]).node for s in specs})
        r = yield c, [TEST_STATEID(*map(self.wire, specs))]
        self.expect(r, ())
        for spec, got in zip(specs, r.value, strict=True):
            must, may = self.stateid(spec, c, self.state(spec[1]).node)
            if got not in (must | may or {OK}) | (may and {OK}): raise Gap(f'TEST_STATEID says {got.name}, not {[x.name for x in must | may] or "OK"}', str(spec))
    def op_read(self, i, n, spec, offset, count, plus=False):
        c, node = self.party(i), self.node(n)
        self.settle(node)
        r = yield c, [PUTFH(node.fh), (READ_PLUS if plus else READ)(self.wire(spec), offset, count)]
        (must, may), bad = self.handle(node), self.stateid(spec, c, node, 1)
        if not self.expect(r, must | bad[0] | self.regular(node), may | bad[1]): return
        want, eof = bytes(node.data[offset:offset + count]), offset + count >= len(node.data)
        if plus:
            if len(r.value.contents) > 1: raise Gap('READ_PLUS gave several segments')
            got = b''.join(x if isinstance(x, bytes) else bytes(x) for _, x in r.value.contents)
            if any(o != offset for o, _ in r.value.contents): raise Gap('READ_PLUS segment at another offset', str(r.value)[:200])
            if len(got) > count or not got and want or want[:len(got)] != got: raise Gap('READ_PLUS bytes')
            if r.value.eof != (offset + len(got) >= len(node.data)): raise Gap('READ_PLUS eof', f'{r.value.eof} at {offset}+{len(got)} of {len(node.data)}')
        elif r.value.data != want: raise Gap('READ bytes', f'{len(r.value.data)} of {len(want)}')
        elif r.value.eof != eof and (want or not count == 0): raise Gap('READ eof', f'{r.value.eof} at {offset}+{count} of {len(node.data)}')
    def op_write(self, i, n, spec, offset, size, stable):
        c, node = self.party(i), self.node(n)
        self.settle(node)
        self.count += 1
        data = bytes([65 + self.count % 26]) * size
        r = yield c, [PUTFH(node.fh), WRITE(data, self.wire(spec), offset, stable)]
        (must, may), bad, wait = self.handle(node), self.stateid(spec, c, node, 2), self.busy(c, node)
        ok = self.expect(r, must | bad[0] | wait[0] | self.regular(node), may | bad[1] | wait[1])
        self.changing(c, r, node)
        self.failed(r)
        if not ok: return
        if r.value.count != size or r.value.committed < stable: raise Gap('WRITE count or committed', str(r.value))
        self.verified(r.value.verifier)
        self.put(node, offset, data)
        self.wrote(c, node)
    def wrote(self, c, node):
        """A holder that writes during its recall lets local writers past."""
        for d in self.alive('deleg', node, c): d.loose = d.loose or d.due is not None
    def op_commit(self, i, n):
        c, node = self.party(i), self.node(n)
        r = yield c, [PUTFH(node.fh), COMMIT()]
        must, may = self.handle(node)
        if self.expect(r, must | self.regular(node), may): self.verified(r.value)
        self.failed(r)
    def op_setattr(self, i, n, spec, size=None, mode=None, mtime=None):
        c, node = self.party(i), self.node(n)
        self.settle(node)
        attrs = {k: v for k, v in dict(size=size, mode=mode, time_modify_set=mtime).items() if v is not None}
        r = yield c, [PUTFH(node.fh), SETATTR(attrs, self.wire(spec) if size is not None else ANON)]
        (must, may), wait = self.handle(node), self.busy(c, node)
        bad = self.stateid(spec, c, node, 2) if size is not None else (set(), set())
        if size is not None: must |= self.regular(node)
        if mode is not None and node.kind == 'l': may |= {S.INVAL, S.NOTSUPP, S.ATTRNOTSUPP}
        ok = self.expect(r, must | bad[0] | wait[0], may | bad[1] | wait[1])
        self.changing(c, r, node)
        if not ok:
            if r[-1].op == Op.SETATTR and r.value: raise Gap('a refused SETATTR set something', str(r.value))
            return
        if r.value != set(attrs): raise Gap('SETATTR attrset', str(r.value))
        if size is not None: node.data[:] = node.data[:size].ljust(size, b'\0'); self.wrote(c, node)
        if mode is not None and node.kind != 'l': node.mode = mode
        self.touch(node)
    def op_make(self, id, i, d, name, target=None):
        """CREATE of a directory, or of a symlink to target."""
        c, d = self.party(i), self.node(d)
        if id in self.nodes: raise Skip
        r = yield c, [PUTFH(d.fh), CREATE(name, Ftype.DIR if target is None else Ftype.LNK, {'mode': 0o750} if target is None else {}, target or ''), GETFH()]
        must, may = self.handle(d)
        if not must and name in d.kids: must.add(S.EXIST)
        if not self.expect(r, must, may): return
        node = self.nodes[id] = d.kids[name] = Node('d', mode=0o750) if target is None else Node('l', target.encode())
        node.fh = r.value
        self.cinfo(d, r.get(Op.CREATE).cinfo)
        self.touch(d, node)
    def op_remove(self, i, d, name):
        c, d = self.party(i), self.node(d)
        self.settle(d.kids.get(name))
        r = yield c, [PUTFH(d.fh), REMOVE(name)]
        node, (must, may), wait = d.kids.get(name), self.handle(d), (set(), set())
        if not node: must.add(S.STALE if must else S.NOENT)
        else:
            if node.kids: must.add(S.NOTEMPTY)
            if any(o.deny & 2 for o in self.alive('open', node)): may.add(S.FILE_OPEN)
            wait = self.busy(c, node)
        ok = self.expect(r, must | wait[0], may | wait[1])
        if node: self.changing(c, r, node)
        if ok: self.cinfo(d, r.value); self.unlink(d, name)
    def op_rename(self, i, d, name, d2, name2):
        c, d, d2 = self.party(i), self.node(d), self.node(d2)
        self.settle(d.kids.get(name), d2.kids.get(name2))
        r = yield c, [PUTFH(d.fh), SAVEFH(), PUTFH(d2.fh), RENAME(name, name2)]
        node, over, wait = d.kids.get(name), d2.kids.get(name2), (set(), set())
        must = self.handle(d)[0] | self.handle(d2)[0]
        if not node: must.add(S.NOENT)
        elif not must and node is not over:
            if node.kind == 'd' and self.path(d2, node) is not None: must.add(S.INVAL)
            if node.kind == 'd' and over and self.path(d, over) is not None: must |= {S.EXIST, S.NOTEMPTY}
            if over and ((node.kind == 'd') != (over.kind == 'd') or over.kids): must |= {S.EXIST, S.NOTEMPTY, S.NOTDIR, S.ISDIR}
            wait = self.busy(c, node, over)
        may = {S.FILE_OPEN} if node and any(o.deny & 2 for x in (node, over) if x for o in self.alive('open', x)) else set()
        if node and node is over: may |= set().union(*self.busy(c, node))
        ok = self.expect(r, must | wait[0], may | wait[1])
        self.changing(c, r, *{x for x in (node, over) if x})
        if not ok or node is over: self.look |= {x for x in (d, d2, node) if x}; return
        self.cinfo(d, r.value.source)
        self.cinfo(d2, r.value.target)
        if over: self.unlink(d2, name2)
        d2.kids[name2] = d.kids.pop(name)
        self.touch(node, d, *([d2] if d2 is not d else []))
    def op_link(self, i, n, d, name):
        c, node, d = self.party(i), self.node(n), self.node(d)
        self.settle(node)
        r = yield c, [PUTFH(node.fh), SAVEFH(), PUTFH(d.fh), LINK(name)]
        (must, may), wait = self.handle(node), self.busy(c, node)
        must |= self.handle(d)[0]
        if not must:
            if name in d.kids: must.add(S.EXIST)
            if node.kind == 'd': must |= {S.ISDIR}
            if node.kind == 'l': may |= {S.NOTSUPP, S.INVAL}
            if not node.links: must |= {S.NOENT, S.STALE, S.INVAL, S.MLINK, S.FILE_OPEN, S.XDEV}
        ok = self.expect(r, must | wait[0], may | wait[1])
        self.changing(c, r, node)
        if not ok: return
        self.cinfo(d, r.value)
        d.kids[name], node.links = node, node.links + 1
        self.touch(d, node)
    def op_copy(self, i, n, spec, n2, spec2, offset, offset2, count, clone=False):
        c, node, to = self.party(i), self.node(n), self.node(n2)
        self.settle(node, to)
        r = yield c, [PUTFH(node.fh), SAVEFH(), PUTFH(to.fh), (CLONE if clone else COPY)(self.wire(spec), self.wire(spec2), offset, offset2, count)]
        must, may = set(), set()
        for x in self.handle(node), self.handle(to), self.stateid(spec, c, node, 1), self.stateid(spec2, c, to, 2), self.busy(c, to): must |= x[0]; may |= x[1]
        must |= self.regular(node) | self.regular(to)
        size = len(node.data)
        if offset > size or offset + count > size: must.add(S.INVAL)
        length = count or max(0, size - offset)
        if node is to and (not clone or overlap((offset, offset + length), (offset2, offset2 + length))): must.add(S.INVAL)
        if clone:
            may.add(S.NOTSUPP)
            if offset % 4096 or offset2 % 4096 or length % 4096 and offset + length != size or length % 4096 and offset2 + length < len(to.data): may.add(S.INVAL)
        ok = self.expect(r, must, may)
        self.changing(c, r, to)
        if not clone or r.status != S.NOTSUPP: self.failed(r)
        if not ok: return
        if not clone:
            if r.value.count > length or not r.value.count and length: raise Gap('COPY count', f'{r.value.count} of {length}')
            length = r.value.count
            self.verified(r.value.verifier)
        self.put(to, offset2, bytes(node.data[offset:offset + length]))
        self.wrote(c, to)
    def op_seek(self, i, n, spec, offset, hole):
        c, node = self.party(i), self.node(n)
        self.settle(node)
        r = yield c, [PUTFH(node.fh), SEEK(self.wire(spec), offset, hole)]
        (must, may), bad, size = self.handle(node), self.stateid(spec, c, node, 1), len(node.data)
        if offset > size: must.add(S.NXIO)
        if offset == size: may.add(S.NXIO)
        if not self.expect(r, must | bad[0] | self.regular(node), may | bad[1]): return
        v = r.value
        if hole:
            if not offset <= v.offset <= size or v.offset < size and node.data[v.offset]: raise Gap('SEEK to a hole that is none', f'{v} of {size}')
        elif v.eof:
            if any(node.data[offset:]): raise Gap('SEEK missed data', f'{v} from {offset} of {size}')
        elif not offset <= v.offset < size or any(node.data[offset:v.offset]): raise Gap('SEEK skipped data', f'{v} from {offset} of {size}')
        if node.links:
            fd = os.open(self.on_disk(node), os.O_RDONLY)
            try: at = os.lseek(fd, offset, os.SEEK_HOLE if hole else os.SEEK_DATA)
            except OSError: at = None
            finally: os.close(fd)
            if (None if v.eof and (not hole or offset == size) else v.offset) != at: raise Gap('SEEK differs from lseek', f'{v} and {at} from {offset} of {size}')
    def op_space(self, i, n, spec, offset, length, punch):
        """ALLOCATE, or DEALLOCATE."""
        c, node = self.party(i), self.node(n)
        self.settle(node)
        r = yield c, [PUTFH(node.fh), (DEALLOCATE if punch else ALLOCATE)(self.wire(spec), offset, length)]
        (must, may), bad, wait = self.handle(node), self.stateid(spec, c, node, 2), self.busy(c, node)
        if not length: must.add(S.INVAL)
        if not linux: must, may = must | {S.NOTSUPP}, may | {S.INVAL}
        ok = self.expect(r, must | bad[0] | wait[0] | self.regular(node), may | bad[1] | wait[1])
        self.changing(c, r, node)
        if not ok: return
        size = len(node.data)
        if punch:
            if offset < size: node.data[offset:min(size, offset + length)] = bytes(min(size, offset + length) - offset)
        elif offset + length > size: node.data.extend(bytes(offset + length - size))
        if len(node.data) != size: self.touch(node)
        self.look.add(node)
        node.seen = None  # the bytes may be what they were
        self.wrote(c, node)
    def op_return(self, i, id):
        c, d = self.party(i), self.state(id, 'deleg')
        self.settle(d.node)
        r = yield c, [PUTFH(d.node.fh), DELEGRETURN(d.sid)]
        (must, may), bad = self.handle(d.node), self.stateid(('now', id), c, d.node)
        if d.revoked and d.alive and d.c is c: bad = set(), {S.DELEG_REVOKED}
        if self.expect(r, must | bad[0], may | bad[1]) or r.status == S.BAD_STATEID and d.c is c: d.alive = False
    def op_answer(self, i, sequence, recall, drop):
        """How the client answers its next callback."""
        self.party(i).nfs.cb_script.append(CbReply(sequence, recall, drop=drop))
    # the session
    def op_lost(self, step):
        """The step, its reply lost on the way and asked for again on a new connection."""
        self.lose = True
        try: self.run(step)
        finally:
            self.lose = False
            for c in self.parties: c.back = bool(c.back)
    def op_race(self, *steps):
        """Steps of different clients sent at once; whichever order the server took, those that worked come first."""
        started = []
        for step in steps:
            gen = getattr(self, 'op_' + step[0])(*step[1:])
            try: c, ops = next(gen)
            except (Skip, StopIteration): continue
            if c.mounted and not c.nfs.conn.error and all(c is not x[0] for x in started): started.append([c, ops, gen])
        for x in started: x[0].sent = time.monotonic(); x.append(x[0].nfs.start(x[1]))
        for d in self.alive('deleg'): d.maybe = True  # any of them may be the one it is recalled for
        replies = []
        for c, _, gen, call in started:
            c.unsure = c.unsure or c.lapsed  # another may have got rid of it first
            try: replies.append((self.replied(c, c.nfs.finish(call)), gen, c, call))
            except Skip: pass
            except (OSError, EOFError) as e: self.alone(); raise Gap(f'no reply: {type(e).__name__}', 'in a race') from None
        for r, gen, c, call in sorted(replies, key=lambda x: x[0].status != OK):
            c.last, self.racing = SimpleNamespace(call=call, cached=False, raw=r.raw), True
            try: gen.send(r)
            except StopIteration: pass
            finally: self.racing = False
    def op_resend(self, i, false=False):
        """The last request again, byte for byte, or another one on its sequence id."""
        c = self.party(i)
        if not c.last or not c.mounted or c.unsure or c.nfs.conn.error: raise Skip
        if false:
            r = c.nfs.at(c.nfs.root, CREATE('false-retry'), seqid=c.last.call.seqid, slot=c.last.call.slot)
            if r.status != S.SEQ_FALSE_RETRY: raise Gap(f'a false retry got {r.status.name}')
            return
        r = c.nfs.resend(c.last.call)
        if c.last.cached and r.raw != c.last.raw: raise Gap('a cached reply changed', str(list(r)))
        if not c.last.cached and r.raw != c.last.raw and r.status != S.RETRY_UNCACHED_REP: raise Gap(f'a retry got {r.status.name}')
        c.sent, c.lapsed = time.monotonic(), False
    def op_drop(self, i, bind):
        c = self.party(i)
        self.reconnect(c)
        if bind and c.mounted and not c.unsure: c.nfs.bind(); c.back = True
    def op_session(self, i, back, again):
        """DESTROY_SESSION and a new one for the same client id, again after an EXCHANGE_ID that changes nothing."""
        c = self.party(i)
        self.send(c, [])
        old, id = c.nfs.session, c.nfs.clientid
        try:
            c.nfs.compound([DESTROY_SESSION(old)]).ok()
            if again: c.nfs.exchange_id()
            if c.nfs.clientid != id: raise Gap('EXCHANGE_ID of a confirmed client gave another client id')
            c.nfs.create_session(flags=2 if back else 0)
        except NfsError as e: raise Gap(f'a new session got {e.status.name}') from None
        c.back, c.asked, c.last = back, back, None
        c.mute = 'recall-session' in self.avoid and any(d.c is c and not d.called and (d.due or d.maybe) for d in self.alive('deleg'))
        if c.nfs.compound([DESTROY_SESSION(old)]).status != S.BADSESSION: raise Gap('a destroyed session was found again')
    def op_reboot(self, i):
        """The client comes back with a new verifier: what it held is gone."""
        c = self.party(i)
        c.nfs.verifier = os.urandom(8)
        c.nfs.reconnect()
        try: c.nfs.mount()
        except NfsError as e: raise Gap(f'a mount got {e.status.name}') from None
        self.release(c)
        self.fresh_mount(c)
        self.completed(c)
    def op_stranger(self, i):
        """Someone sends EXCHANGE_ID with the client's name and another verifier, and no more: §18.35.4 case 5 keeps the
        client's state until a CREATE_SESSION confirms the new instance."""
        c = self.party(i)
        with nfs4.Client(self.srv.port, c.nfs.owner) as other: other.exchange_id()
        self.send(c, [])
    def fresh_mount(self, c): c.mute, c.asked, c.mounted, c.back, c.complete, c.belief, c.last, c.sent = False, True, True, True, False, [], None, time.monotonic()
    def completed(self, c):
        c.complete, c.announce = True, False
        if self.grace: self.grace.waiting.discard(c)
        if self.grace and not self.grace.waiting: self.grace = None
    # time and restarts
    def rest(self, seconds, silent=()):
        end = time.monotonic() + seconds
        while (left := end - time.monotonic()) > 0:
            for c in self.parties:
                if c not in silent and not (self.grace and c in self.grace.waiting and time.monotonic() > self.grace.low): self.renew(c)
            time.sleep(min(left, self.lease / 8))
    def renew(self, c):
        if c.mounted and not c.lapsed and not c.unsure and time.monotonic() - c.sent > self.lease / 3: self.send(c, [])
    def op_nap(self, silent):
        """The silent clients stay so past their lease."""
        silent = [self.party(i) for i in silent if self.party(i).mounted]
        self.rest(self.lease * 1.6, silent)
        for c in silent: c.lapsed = True
    def op_restart(self):
        kept = set(os.listdir(self.srv.state / 'barge.clients'))
        for c in self.parties:
            if c.mounted and c.record not in kept and any(s.alive and s.c is c for s in self.states.values()): raise Gap('a client with state has no record', c.name)
        deny = (self.srv.state / 'barge.deny').exists()
        if not deny and any(o.deny & 1 for o in self.alive('open')): raise Gap('a deny-READ open without barge.deny')
        self.old_verifiers |= {self.verifier} - {None}
        self.srv.kill()
        while 'same-second' in self.avoid and int(time.time()) == int(self.started): time.sleep(0.01)
        start = time.monotonic()
        self.srv.start()
        self.started = time.time()
        for c in self.parties: self.release(c); c.last = None; c.nfs.cb_script.clear()
        waiting = {c for c in self.parties if c.record in kept}
        self.grace = SimpleNamespace(low=start + self.lease - 1.1, high=time.monotonic() + self.lease + SWEEP + 0.5, waiting=waiting, deny=deny) if waiting else None
        self.others, self.verifier = set(), None
        for node in self.nodes.values(): node.quiet = 0
        self.observer.reconnect().mount()
    def op_recover(self, i, part, finish):
        """A client without a session mounts again and reclaims the first part of what it believes it holds."""
        c = self.party(i)
        if c.mounted: raise Skip
        c.nfs.reconnect()
        belief = c.belief
        try: c.nfs.mount(complete=False)
        except NfsError as e: raise Gap(f'a mount got {e.status.name}') from None
        known = bool(self.grace and c in self.grace.waiting)
        self.fresh_mount(c)
        c.announce = known
        def answers():
            now = self.in_grace()
            return ({S.NO_GRACE} if now is False else set() if known else {S.RECLAIM_BAD}), ({S.NO_GRACE} if now is None else set())
        opens, asked = [s for s in belief if s.kind == 'open'], set()
        for s in opens[:len(opens) if part == 1 else len(opens) // 2 if part else 0]:
            had = next((d for d in belief if d.kind == 'deleg' and d.node is s.node and not d.revoked and d not in asked), None) if s.access == 1 else None
            asked.add(had)  # one claim for each delegation
            r = yield c, [PUTFH(s.node.fh), OPEN(None, s.access, s.deny, owner=s.owner, claim=CLAIM_PREVIOUS, delegation=1 if had else 0)]
            (must, may), when = self.handle(s.node), answers()
            if must: must.add(S.NOENT)
            if any(o.access & s.deny or o.deny & s.access for o in self.alive('open', s.node) if o.c is not c): must |= {S.RECLAIM_CONFLICT, S.SHARE_DENIED}
            if not self.expect(r, must | when[0], may | when[1]): continue
            out = r.value
            self.fresh(out.stateid)
            self.states[s.id] = new = State('open', s.id, c, s.node, out.stateid, s.owner, s.access, s.deny)
            self.granted(-had.id if had else 0, c, s.node, out.delegation, s.access, 0, reclaim=True)
            for x in [x for x in belief if x.kind == 'lock' and x.open is s and x.ranges]:
                lock = None
                for a, b, t in x.ranges:
                    size = TO_EOF if b == END else b - a
                    r = yield c, [PUTFH(s.node.fh), LOCK(t, a, size, *([lock.sid] if lock else [new.sid, x.owner]), reclaim=True)]
                    when = answers()
                    if not self.expect(r, when[0], when[1] | ({S.OPENMODE} if not s.access & t else set())): break  # downgraded since
                    if lock: self.moved(lock, r.value)
                    else:
                        self.fresh(r.value)
                        lock = self.states[x.id] = State('lock', x.id, c, s.node, r.value, x.owner, open=new)
                    lock.ranges.append((a, b, t))
        if finish: yield from self.op_complete(i)
    def op_complete(self, i):
        c = self.party(i)
        r = yield c, [RECLAIM_COMPLETE()]
        if self.expect(r, {S.COMPLETE_ALREADY} if c.complete else ()): self.completed(c)
    # changes made in the export itself
    def op_nas(self, what, *args):
        if linux: time.sleep(0.01)  # a later tick of the clock behind ctime
        if what in ('write', 'cut'):
            node = self.node(args[0])
            path = self.on_disk(node)
            self.settle(node)
            held = [d for d in self.alive('deleg', node) if not d.revoked]
            try: fd = os.open(path, os.O_WRONLY | os.O_NONBLOCK)
            except BlockingIOError:
                if not held: raise Gap('a lease without a delegation') from None
                return self.recalled(node)
            if any(not d.loose and not self.doubtful(d) for d in held): os.close(fd); raise Gap('a local writer went past a delegation')
            if what == 'cut': os.ftruncate(fd, args[1]); node.data[:] = node.data[:args[1]].ljust(args[1], b'\0'); self.touch(node)
            else: os.pwrite(fd, b'n' * args[2], args[1]); self.put(node, args[1], b'n' * args[2])
            os.close(fd)
            return
        if what == 'chmod':
            node = self.node(args[0])
            os.chmod(self.on_disk(node), args[1])
            if node.mode == args[1]: node.seen = None
            node.mode = args[1]
            self.touch(node)
        elif what == 'make':
            id, d, name = args
            if name in self.node(d).kids or id in self.nodes: raise Skip
            path = os.path.join(self.on_disk(self.node(d)), name)
            with open(path, 'wb') as f: f.write(b'nas')
            os.chmod(path, 0o644)
            node = self.nodes[id] = self.node(d).kids[name] = Node('f', b'nas', 0o644)
            node.fh = self.observer.walk(self.path(node))
            return self.touch(self.node(d), node)
        elif what == 'remove':
            d, name = self.node(args[0]), args[1]
            if name not in d.kids or d.kids[name].kind == 'd': raise Skip
            os.unlink(os.path.join(self.on_disk(d), name))
            node = self.unlink(d, name)
        elif what == 'rename':
            d, name, d2, name2 = self.node(args[0]), args[1], self.node(args[2]), args[3]
            node, over = d.kids.get(name), d2.kids.get(name2)
            if not node or node.kind == 'd' or over and over.kind == 'd' or node is over: raise Skip
            os.rename(os.path.join(self.on_disk(d), name), os.path.join(self.on_disk(d2), name2))
            if over: self.unlink(d2, name2)
            d2.kids[name2] = d.kids.pop(name)
            self.touch(node, *{d, d2})
            return self.recalled(node, over)
        self.recalled(node)
    def recalled(self, *nodes, but=None):
        held = [d for n in nodes if n for d in self.alive('deleg', n) if d.c is not but and not d.revoked]
        for d in held: d.due = d.due or time.monotonic()
        for d in held: self.recall(d)

    # running and checking
    def run(self, step):
        """One step, without its checks."""
        gen = getattr(self, 'op_' + step[0])(*step[1:])
        try:
            if gen is not None:
                ask = next(gen)
                while True: ask = gen.send(self.send(*ask))
        except StopIteration: pass
    def do(self, step):
        self.look = set()
        try:
            g = self.grace
            if g and time.monotonic() > g.low: self.rest(g.high - time.monotonic()); self.purge()
            for c in self.parties: self.renew(c)
            self.run(step)
        except Skip: pass
        self.check()
    def purge(self):
        """Grace is over: who was recorded and did not finish is gone, and so is its record."""
        waiting, self.grace = self.grace.waiting, None
        for c in waiting:
            if (self.srv.state / 'barge.clients' / c.record).exists(): raise Gap('a record outlived grace', c.name)
            if c.mounted: c.mounted = False; self.gone(c); self.release(c)
    def gone(self, c):
        try: self.send(c, [])
        except Skip: pass
    def check(self):
        self.alone()
        self.callbacks()
        self.disk(self.nodes[0], str(self.srv.export))
        for node in self.look: self.view(node)
    def disk(self, node, path):
        names = set(os.listdir(path))
        if names != set(node.kids): raise Gap('the namespace differs', f'{path}: {sorted(names)}, not {sorted(node.kids)}')
        for name, kid in node.kids.items():
            at = os.path.join(path, name)
            st = os.lstat(at)
            if kid.ino not in (None, st.st_ino) or {0o4: 'd', 0o10: 'f', 0o12: 'l'}[st.st_mode >> 12] != kid.kind: raise Gap('another object on the disk', at)
            kid.ino = st.st_ino
            if kid.kind == 'd': self.disk(kid, at); continue
            if st.st_nlink != kid.links: raise Gap('links on the disk', f'{at}: {st.st_nlink}, not {kid.links}')
            if kid.kind == 'l': data = os.fsencode(os.readlink(at))
            else:
                if st.st_mode & 0o7777 != kid.mode: raise Gap('mode on the disk', f'{at}: {st.st_mode & 0o7777:o}, not {kid.mode:o}')
                with open(at, 'rb') as f: data = f.read()
            if data != kid.data: raise Gap('bytes on the disk', f'{at}: {self.differ(data, kid.data)}')
    @staticmethod
    def differ(got, want):
        at = next((i for i, (a, b) in enumerate(zip(got, want)) if a != b), min(len(got), len(want)))
        return f'{len(got)} bytes, not {len(want)}, first other at {at}'
    def view(self, node):
        """The node through NFS, as a client without state sees it."""
        must, may = self.handle(node)
        ops = [GETATTR('type', 'change', 'size', 'fileid', 'mode', 'numlinks', 'time_modify')] + ([READ(BYPASS, 0, 1 << 20)] if node.kind == 'f' else [])
        r = self.observer.at(node.fh, *ops)
        if not self.expect(r, must, may): return
        a, path = r.get(Op.GETATTR), self.path(node)
        if node.kind == 'f' and r.value.data != node.data: raise Gap('bytes through NFS', self.differ(r.value.data, node.data))
        if node.kind == 'f' and (a['size'], a['numlinks'], a['mode']) != (len(node.data), node.links, node.mode): raise Gap('attributes', f'{a}')
        ctime = None
        if path is not None:
            st = os.lstat(os.path.join(self.srv.export, path))
            if (a['size'], a['fileid'], a['mode'], a['numlinks'], a['time_modify'].ns) != (st.st_size, st.st_ino, st.st_mode & 0o7777, st.st_nlink, st.st_mtime_ns): raise Gap('attributes differ from stat', f'{a} {st}')
            ctime = st.st_ctime_ns
        was, node.seen = node.seen, SimpleNamespace(change=a['change'], version=node.version, ctime=ctime)
        if not was: return
        if was.change == a['change']:
            if None not in (was.ctime, ctime) and was.ctime != ctime: raise Gap('change did not follow ctime', path)
            if was.version != node.version and 'tick' not in self.avoid: raise Gap('change did not move', str(path))
        elif was.version == node.version and was.ctime == ctime is not None: raise Gap('change moved by itself', path)
    def descriptors(self):
        pid = self.srv.proc.pid
        if linux: return len(os.listdir(f'/proc/{pid}/fd'))
        return sum(line[:1] == 'f' and line[1:].isdigit() for line in subprocess.run(['lsof', '-nPp', str(pid), '-Ff'], capture_output=True, text=True).stdout.splitlines())
    def drain(self):
        """Everyone gives back what they hold and leaves: nothing may stay behind."""
        for c in self.parties:
            c.nfs.cb_script.clear()
            if not c.mounted or c.unsure: self.gone(c)
            if not c.mounted: self.do(('recover', c.i, 0, True))
            elif not c.complete: self.do(('complete', c.i))
        for kind, how in ('lock', lambda s: ('locku', s.c.i, s.id, 'now', 0, TO_EOF)), ('open', lambda s: ('close', s.c.i, s.id, 'now')), ('deleg', lambda s: ('return', s.c.i, s.id)):
            for s in self.alive(kind): self.do(how(s))
        for d in self.alive('deleg'): self.do(('free', d.c.i, d.id, 'now'))  # revoked, of a file that is gone
        for c in self.parties:
            if not linux and self.alive('open', c=c): continue  # a removed file's handle dies there, and with it CLOSE
            for op, id in (DESTROY_SESSION, c.nfs.session), (DESTROY_CLIENTID, c.nfs.clientid):
                if status := c.nfs.compound([op(id)]).status:
                    if status == S.BADSESSION and time.monotonic() > c.sent + self.lease - 1.1: break  # it lapsed while the others left
                    raise Gap(f'{op.__name__} {status.name} with nothing held', c.name)
        self.parties = []
        for node in self.nodes.values():
            if node.kind == 'f' and node.links:
                path = self.path(node)
                try: self.observer.close(self.observer.open(path, 3, 3))
                except NfsError as e: raise Gap(f'{e.status.name} for a file no one holds', path) from None
        if self.profile == 'recovery' and (linux or not self.alive('open')): self.until(lambda: not (self.srv.state / 'barge.deny').exists(), 'barge.deny stays')
        for c in self.srv._clients: c.disconnect()
        if linux or not self.alive('open'): self.until(lambda: self.descriptors() <= self.base, 'descriptors stay open')
        self.alone()
    def until(self, true, what, seconds=5):
        end = time.monotonic() + seconds
        while not true():
            if time.monotonic() > end: raise Gap(what)
            time.sleep(0.02)


OFFSETS, SIZES = (0, 0, 1, 100, 4095, 4096, 4097, 8192, 12288, 20000), (0, 1, 10, 4096, 4096, 5000, 12288)
class Menu:
    """The next step at random, most often one that makes sense."""
    def __init__(self, sim, rng): self.sim, self.rng, self.ids = sim, rng, itertools.count(100)
    COMMON = dict(open=14, close=7, lock=7, locku=3, read=5, write=7, setattr=4, make=2, remove=4, rename=4, link=2, nas=4,
                  commit=1, lockt=2, downgrade=3, free=2, test=2, reopen=3, lost=3, race=3, resend=2, drop=2, session=1, reboot=1, stranger=0.5,
                  give=6, answer=1, copy=1, seek=1, space=1)
    WEIGHTS = dict(state=COMMON, data=COMMON | dict(read=10, write=14, copy=8, seek=5, space=7, setattr=7, lock=1, lockt=0, downgrade=1, race=1),
                   recovery=COMMON | dict(nap=1.5, restart=1.5, recover=6, complete=3))
    def step(self):
        weights = self.WEIGHTS[self.sim.profile]
        while True:
            kind = self.rng.choices([*weights], [*weights.values()])[0]
            lost = [c.i for c in self.sim.parties if not c.mounted]
            if lost and self.rng.random() < 0.35: kind = 'recover'
            if step := getattr(self, kind)(): return step
    def one(self, seq): return self.rng.choice(seq) if (seq := list(seq)) else None
    def often(self, p): return self.rng.random() < p
    def who(self): return self.one([c.i for c in self.sim.parties if c.mounted] or [0])
    def known(self, *kinds, dead=0.1):
        """A state id, now and then of one that is gone."""
        ids = [s.id for s in self.sim.states.values() if s.kind in kinds and (s.alive or self.often(dead))]
        return self.one(ids[-30:])
    def by(self, id): return self.who() if self.often(0.06) else self.sim.states[id].c.i
    def how(self, id=0):
        if id < 0 and 'deleg-seqid' in self.sim.avoid: return 'now'
        return self.rng.choices(['now', 'zero', 'old', 'future'], [16, 2, 1, 1])[0]
    def dir(self):
        s = self.sim
        live = [n for n, x in s.nodes.items() if x.kind == 'd' and (x.links or self.often(0.05))]
        return self.one(live)
    def file(self, dead=0.1):
        """A node, mostly a file that has a name or is open."""
        s = self.sim
        open_ = {id(o.node) for o in s.states.values() if o.alive}
        return self.one([n for n, x in s.nodes.items() if (x.kind == 'f' or self.often(0.05)) and (x.links or id(x) in open_ or self.often(dead))])
    def place(self):
        """(directory, name): an existing one more often than not."""
        s, d = self.sim, self.dir()
        return d, self.one(s.nodes[d].kids) if self.often(0.6) and s.nodes[d].kids else self.one('abcfg')
    def spec(self, n, want, c=None):
        """(client, stateid argument) for I/O on a node."""
        s, node = self.sim, self.sim.nodes[n]
        good = [x for x in s.states.values() if x.alive and x.node is node and (x.kind == 'deleg' and want == 1 or x.kind != 'deleg' and (x.open or x).access & want)
                and (c is None or x.c.i == c)]
        if good and self.often(0.75): x = self.one(good); return x.c.i, (self.how(x.id), x.id)
        if self.often(0.7): return self.who() if c is None else c, self.one(['anon', 'bypass'])
        if (id := self.known('open', 'lock', 'deleg', dead=0.5)) is None: return None, None
        return self.by(id) if c is None else c, (self.how(id), id)

    def open(self):
        s, (d, name) = self.sim, self.place()
        how = self.one([None, None, None, UNCHECKED, UNCHECKED, GUARDED, EXCLUSIVE4_1])
        access, deny = self.one([1, 1, 2, 3, 3]), self.one([0, 0, 0, 0, 1, 2, 3])
        empty = how == UNCHECKED and access & 2 > 0 and self.often(0.5)
        if empty and 'truncate-denied' in s.avoid and (node := s.nodes[d].kids.get(name)):
            empty = not any(o.access & deny or o.deny & access for o in s.alive('open', node))
        return 'open', next(self.ids), self.who(), self.one(['p', 'p', 'q']), (d, name), access, deny, how, empty, self.one([0, 0, 0, 0x100, 0x400])
    def reopen(self):
        return ('open', next(self.ids), self.who(), self.one(['p', 'p', 'q']), self.file(), self.one([1, 1, 2, 3]), self.one([0, 0, 0, 1, 2, 3])) if self.file() is not None else None
    def close(self): return (id := self.known('open')) and ('close', self.by(id), id, self.how())
    def downgrade(self): return (id := self.known('open')) and ('downgrade', self.by(id), id, self.how(), self.one([1, 1, 2, 3]), self.one([0, 0, 0, 1, 2, 3]))
    def range(self): return self.one([0, 1, 5, 10, 20, 50, 2**63 - 1, 2**64 - 2]), self.one([0, 1, 5, 5, 10, 10, 20, 2**63, TO_EOF, TO_EOF, TO_EOF - 1])
    def lock(self):
        if not (id := self.known('open', dead=0.05)): return None
        owner = self.one('xyz') + (self.sim.states[id].owner if 'lock-owner-opens' in self.sim.avoid else '')
        return ('lock', next(self.ids), self.by(id), id, owner, self.one([1, 2, 2, 3, 4]), *self.range(), self.often(0.2))
    def lockt(self):
        if (n := self.file()) is None or self.sim.nodes[n].kind != 'f' and 'lockt-type' in self.sim.avoid: return None
        return ('lockt', self.who(), n, self.one(['x', 'xp', 'yp', 'xq']), self.one([1, 2, 3, 4]), *self.range())
    def locku(self): return (id := self.known('lock')) and ('locku', self.by(id), id, self.how(), *(self.range() if self.often(0.5) else (0, TO_EOF)))
    def free(self):
        if (id := self.known('open', 'lock', 'deleg')) is None: return None
        how = self.how(id)
        return 'free', self.by(id), id, 'now' if how == 'old' and 'free-seqid' in self.sim.avoid else how
    def test(self):
        ids = [self.known('open', 'lock', 'deleg', dead=0.3) for _ in range(3)]
        return None if None in ids else ('test', self.by(ids[0]), tuple((self.how(id), id) for id in ids))
    def io(self, want):
        if (n := self.file()) is None: return None, None, None
        i, spec = self.spec(n, want)
        return i, n, spec
    def read(self):
        i, n, spec = self.io(1)
        count, plus = self.one(SIZES + (1 << 20,)), self.often(0.3)
        if not linux and not plus and 'read-nothing' in self.sim.avoid: count = count or 1
        return spec and ('read', i, n, spec, self.one(OFFSETS), count, plus)
    def write(self):
        i, n, spec = self.io(2)
        return spec and ('write', i, n, spec, self.one(OFFSETS), self.one(SIZES), self.one([0, 0, 1, 2]))
    def commit(self): return (n := self.file()) is not None and ('commit', self.who(), n) or None
    def setattr(self):
        i, n, spec = self.io(2)
        if not spec or self.sim.nodes[n].kind == 'l' and 'symlink-setattr' in self.sim.avoid: return None
        size, mode, mtime = self.one([None, 0, 1, 4096, 5000, 30000]), self.one([None, None, 0o600, 0o644, 0o666]), self.one([None, None, 10**18 + 1, 1])
        if mode and self.sim.nodes[n].kind == 'd': mode |= 0o111
        return ('setattr', i, n, spec, size, mode, mtime) if (size, mode, mtime) != (None,) * 3 else None
    def make(self): return 'make', next(self.ids), self.who(), *self.place(), self.one([None, None, 'a', 'nowhere'])
    def remove(self): return 'remove', self.who(), *self.place()
    def rename(self):
        s, (d, name), (d2, name2) = self.sim, self.place(), self.place()
        if 'rename-recalls' in s.avoid and name not in s.nodes[d].kids and name2 in s.nodes[d2].kids: name2 = 'nowhere'
        return 'rename', self.who(), d, name, d2, name2
    def link(self): return (n := self.file()) is not None and ('link', self.who(), n, *self.place()) or None
    def nas(self):
        kind = self.one(['write', 'write', 'cut', 'chmod', 'make', 'remove', 'rename'])
        if kind == 'make': return 'nas', kind, next(self.ids), *self.place()
        if kind == 'remove': return 'nas', kind, *self.place()
        if kind == 'rename': return 'nas', kind, *self.place(), *self.place()
        n = self.one([n for n, x in self.sim.nodes.items() if x.kind == 'f' and x.links])
        if n is None: return None
        return 'nas', kind, n, *dict(write=(self.one(OFFSETS), self.one(SIZES)), cut=(self.one([0, 10, 9000]),), chmod=(self.one([0o600, 0o644, 0o664]),))[kind]
    def copy(self):
        i, n, spec = self.io(1)
        if not spec or (n2 := self.file()) is None: return None
        _, spec2 = self.target(n2, i)
        clone = self.often(0.4)
        offset, offset2 = (self.one([0, 4096, 8192] if clone and self.often(0.9) else OFFSETS) for _ in range(2))
        count = self.one([0, 0, 1, 4096, 8192])
        if 'copy-past-end' in self.sim.avoid and not clone:
            offset = min(offset, len(self.sim.nodes[n].data))
            count = min(count, len(self.sim.nodes[n].data) - offset)
        if not clone and 'copy-seqid' in self.sim.avoid: spec, spec2 = (x if isinstance(x, str) or not x else ('now', x[1]) for x in (spec, spec2))
        return spec2 and ('copy', i, n, spec, n2, spec2, offset, offset2, count, clone)
    def seek(self):
        i, n, spec = self.io(1)
        return spec and ('seek', i, n, spec, self.one(OFFSETS), self.often(0.5))
    def target(self, n, c=None):
        i, spec = self.spec(n, 2, c)
        return (None, None) if isinstance(spec, str) and 'special-target' in self.sim.avoid else (i, spec)
    def space(self):
        if (n := self.file()) is None: return None
        i, spec = self.target(n)
        return spec and ('space', i, n, spec, self.one(OFFSETS), self.one(SIZES), self.often(0.6))
    def give(self):
        ids = [d.id for d in self.sim.states.values() if d.kind == 'deleg' and d.alive and (d.due or self.often(0.2))]
        return (id := self.one(ids)) and ('return', self.by(id), id)
    def answer(self): return linux and ('answer', self.who(), *self.one([(S.DELAY, 0, False), (0, S.DELAY, False), (0, 0, True), (0, S.BAD_STATEID, False), (0, S.BADHANDLE, False)])) or None
    def lost(self):
        kind = self.one(['open', 'close', 'lock', 'locku', 'write', 'setattr', 'make', 'remove', 'rename', 'link', 'downgrade', 'copy'])
        return (step := getattr(self, kind)()) and ('lost', step)
    def race(self):
        them = [c.i for c in self.sim.parties]
        kind = self.one(['create', 'deny', 'lock'] + ['remove'] * linux)  # APFS lets two unlinks of one name succeed
        if kind == 'create':
            where = self.dir(), self.one('fgh')
            return 'race', *(('open', next(self.ids), i, 'p', where, 3, 0, GUARDED, False, 0x400) for i in them)
        if kind == 'remove': where = self.place(); return 'race', *(('remove', i, *where) for i in them)
        if (n := self.file()) is None: return None
        if kind == 'deny': return 'race', *(('open', next(self.ids), i, 'q', n, 1, self.one([2, 3]), None, False, 0x400) for i in them)
        opens = {s.c.i: s.id for s in self.sim.alive('open', self.sim.nodes[n])}
        return len(opens) > 1 and ('race', *(('lock', next(self.ids), i, id, 'race', 2, 0, self.one([5, 10])) for i, id in opens.items())) or None
    def resend(self): return 'resend', self.who(), self.often(0.4)
    def drop(self): return 'drop', self.who(), self.often(0.6)
    def session(self): return 'session', self.who(), self.often(0.8), self.often(0.5)
    def reboot(self):
        s, i = self.sim, self.who()
        if 'reboot-in-grace' in s.avoid and s.grace and s.party(i) in s.grace.waiting and s.party(i).mounted: return None
        return 'reboot', i
    def stranger(self): return None if 'unconfirmed-reboot' in self.sim.avoid else ('stranger', self.who())
    def nap(self): return 'nap', tuple(c.i for c in self.sim.parties if self.often(0.5))
    def restart(self): return ('restart',)
    def recover(self): return (i := self.one([c.i for c in self.sim.parties if not c.mounted])) is not None and ('recover', i, self.one([0, 0.5, 1, 1, 1]), self.often(0.8)) or None
    def complete(self): return (i := self.one([c.i for c in self.sim.parties if c.mounted and (not c.complete or self.often(0.05))])) is not None and ('complete', i) or None


def play(profile, steps=None, *, seed=0, count=200, allow=()):
    """(the steps run, the Gap or None): a given list, or count steps from the seed."""
    done, gap = [], None
    sim = Sim(profile, allow)
    try:
        with sim:
            menu = Menu(sim, random.Random(f'{profile} {seed}'))
            for step in steps if steps is not None else (menu.step() for _ in range(count)):
                done.append(step)
                sim.do(step)
            sim.drain()
    except Gap as e: gap = e
    except (OSError, EOFError) as e:
        gap = Gap(f'{type(e).__name__} outside a step', str(e))
    return done, gap

def shrink(profile, steps, gap, allow=(), seconds=120):
    """The steps without those the same gap does not need."""
    end, size = time.monotonic() + seconds, max(1, len(steps) // 2)
    while size:
        at = 0
        while at < len(steps) and time.monotonic() < end:
            fewer = steps[:at] + steps[at + size:]
            done, other = play(profile, fewer, allow=allow)
            if other and other.key == gap.key: steps, gap = done, other
            else: at += size
        size //= 2
    return steps, gap


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--seed', type=int, default=1)
    p.add_argument('--seeds', type=int, default=1, help='how many seeds, from --seed on')
    p.add_argument('--steps', type=int, default=200)
    p.add_argument('--profile', choices=PROFILES, help='all three unless given')
    p.add_argument('--allow', action='append', default=[], choices=[*AVOID, 'all'], help='do not avoid this known gap')
    p.add_argument('--replay', help='a file of steps, one a line, - for standard input')
    p.add_argument('--no-shrink', action='store_true')
    a = p.parse_args()
    allow = [*AVOID] if 'all' in a.allow else a.allow
    if a.replay:
        with sys.stdin if a.replay == '-' else open(a.replay) as f: steps = [ast.literal_eval(x) for x in f if x.startswith('(')]
        _, gap = play(a.profile or 'state', steps, allow=allow)
        print(gap or 'no gap')
        return 1 if gap else 0
    bad = 0
    for seed, profile in itertools.product(range(a.seed, a.seed + a.seeds), [a.profile] if a.profile else PROFILES):
        steps, gap = play(profile, seed=seed, count=a.steps, allow=allow)
        if not gap: continue
        bad += 1
        print(f'--seed {seed} --steps {a.steps} --profile {profile}: {gap} (step {len(steps)}: {steps[-1]})', flush=True)
        if a.no_shrink: continue
        steps, gap = shrink(profile, steps, gap, allow)
        print(f'shrunk to {len(steps)}: {gap}', *map(repr, steps), sep='\n', flush=True)
    print(f'{bad} of {a.seeds * (1 if a.profile else len(PROFILES))} runs found a gap')
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
