"""A scriptable NFSv4.1/4.2 client and a barge runner for black-box tests (Python 3.12+, standard library only).

    from nfs4 import *
    with Server(lease=5) as srv:                          # the binary $BARGE names, a scratch export, a free port
        c = srv.client('me')                              # EXCHANGE_ID, CREATE_SESSION, RECLAIM_COMPLETE, root handle
        f = c.open('a/file', SHARE_BOTH, create=UNCHECKED)
        c.write(f, b'data'); c.read(f); c.close(f)
        r = c.at(c.root, LOOKUP('nope'))                  # any operations on a slot, stopping where the server stops
        assert r.status == Status.NOENT and r[-1].op == Op.LOOKUP

An operation is bytes: an upper-case builder (READ, OPEN, ...) or RAW(number, arguments) makes it. The numbers are
RFC 7863's, as in keel's nfs4.zig. Helpers raise NfsError; call(), at() and compound() return the status instead.
"""
import itertools, os, queue, shutil, signal, socket, struct, subprocess, tempfile, threading, time
from collections import defaultdict, deque
from dataclasses import dataclass, replace
from enum import IntEnum, IntFlag
from pathlib import Path
from types import SimpleNamespace as Fields
from typing import NamedTuple

Op = IntEnum('Op', [*zip('''ACCESS CLOSE COMMIT CREATE DELEGPURGE DELEGRETURN GETATTR GETFH LINK LOCK LOCKT LOCKU LOOKUP
    LOOKUPP NVERIFY OPEN OPENATTR OPEN_CONFIRM OPEN_DOWNGRADE PUTFH PUTPUBFH PUTROOTFH READ READDIR READLINK REMOVE RENAME
    RENEW RESTOREFH SAVEFH SECINFO SETATTR SETCLIENTID SETCLIENTID_CONFIRM VERIFY WRITE RELEASE_LOCKOWNER BACKCHANNEL_CTL
    BIND_CONN_TO_SESSION EXCHANGE_ID CREATE_SESSION DESTROY_SESSION FREE_STATEID GET_DIR_DELEGATION GETDEVICEINFO
    GETDEVICELIST LAYOUTCOMMIT LAYOUTGET LAYOUTRETURN SECINFO_NO_NAME SEQUENCE SET_SSV TEST_STATEID WANT_DELEGATION
    DESTROY_CLIENTID RECLAIM_COMPLETE ALLOCATE COPY COPY_NOTIFY DEALLOCATE IO_ADVISE LAYOUTERROR LAYOUTSTATS OFFLOAD_CANCEL
    OFFLOAD_STATUS READ_PLUS SEEK WRITE_SAME CLONE GETXATTR SETXATTR LISTXATTRS REMOVEXATTR'''.split(), range(3, 76)),
    ('ILLEGAL', 10044)])
Status = IntEnum('Status', dict(OK=0, PERM=1, NOENT=2, IO=5, NXIO=6, ACCESS=13, EXIST=17, XDEV=18, NOTDIR=20, ISDIR=21,
    INVAL=22, FBIG=27, NOSPC=28, ROFS=30, MLINK=31, NAMETOOLONG=63, NOTEMPTY=66, DQUOT=69, STALE=70) | {
    name: 10001 + i for i, name in enumerate('''BADHANDLE - BAD_COOKIE NOTSUPP TOOSMALL SERVERFAULT BADTYPE DELAY SAME DENIED
    EXPIRED LOCKED GRACE FHEXPIRED SHARE_DENIED WRONGSEC CLID_INUSE RESOURCE MOVED NOFILEHANDLE MINOR_VERS_MISMATCH
    STALE_CLIENTID STALE_STATEID OLD_STATEID BAD_STATEID BAD_SEQID NOT_SAME LOCK_RANGE SYMLINK RESTOREFH LEASE_MOVED
    ATTRNOTSUPP NO_GRACE RECLAIM_BAD RECLAIM_CONFLICT BADXDR LOCKS_HELD OPENMODE BADOWNER BADCHAR BADNAME BAD_RANGE
    LOCK_NOTSUPP OP_ILLEGAL DEADLOCK FILE_OPEN ADMIN_REVOKED CB_PATH_DOWN BADIOMODE BADLAYOUT BAD_SESSION_DIGEST BADSESSION
    BADSLOT COMPLETE_ALREADY CONN_NOT_BOUND_TO_SESSION DELEG_ALREADY_WANTED BACK_CHAN_BUSY LAYOUTTRYLATER LAYOUTUNAVAILABLE
    NOMATCHING_LAYOUT RECALLCONFLICT UNKNOWN_LAYOUTTYPE SEQ_MISORDERED SEQUENCE_POS REQ_TOO_BIG REP_TOO_BIG
    REP_TOO_BIG_TO_CACHE RETRY_UNCACHED_REP UNSAFE_COMPOUND TOO_MANY_OPS OP_NOT_IN_SESSION HASH_ALG_UNSUPP - CLIENTID_BUSY
    PNFS_IO_HOLE SEQ_FALSE_RETRY BAD_HIGH_SLOT DEADSESSION ENCR_ALG_UNSUPP PNFS_NO_LAYOUT NOT_ONLY_OP WRONG_CRED WRONG_TYPE
    DIRDELEG_UNAVAIL REJECT_DELEG RETURNCONFLICT DELEG_REVOKED PARTNER_NOTSUPP PARTNER_NO_AUTH UNION_NOTSUPP OFFLOAD_DENIED
    WRONG_LFS BADLABEL OFFLOAD_NO_REQS NOXATTR XATTR2BIG'''.split()) if name != '-'})
Ftype = IntEnum('Ftype', 'REG DIR BLK CHR LNK SOCK FIFO ATTRDIR NAMEDATTR')
SeqFlag = IntFlag('SeqFlag', dict(CB_PATH_DOWN=1, RECALLABLE_STATE_REVOKED=0x40, RESTART_RECLAIM_NEEDED=0x100))

SHARE_READ, SHARE_WRITE, SHARE_BOTH = 1, 2, 3
DENY_NONE, DENY_READ, DENY_WRITE, DENY_BOTH = range(4)
UNCHECKED, GUARDED, EXCLUSIVE, EXCLUSIVE4_1 = range(4)
CLAIM_NULL, CLAIM_PREVIOUS, CLAIM_DELEGATE_CUR, CLAIM_DELEGATE_PREV, CLAIM_FH, CLAIM_DELEG_CUR_FH, CLAIM_DELEG_PREV_FH = range(7)
READ_LT, WRITE_LT, READW_LT, WRITEW_LT = 1, 2, 3, 4
UNSTABLE, DATA_SYNC, FILE_SYNC = range(3)
TO_EOF = 2**64 - 1  # a lock length

# Attribute numbers by position, each with the code of its value when barge answers or takes it.
_attrs = '''supported_attrs:m type:y fh_expire_type:w change:h size:h link_support:b symlink_support:b named_attr:b fsid:hh
    unique_handles:b lease_time:w rdattr_error:e acl aclsupport:w archive cansettime case_insensitive:b case_preserving:b
    chown_restricted:b filehandle:o fileid:h files_avail:h files_free:h files_total:h fs_locations hidden:b homogeneous:b
    maxfilesize:h maxlink:w maxname:w maxread:h maxwrite:h mimetype mode:w no_trunc:b numlinks:w owner:n owner_group:n
    quota_avail_hard quota_avail_soft quota_used rawdev:ww space_avail:h space_free:h space_total:h space_used:h system
    time_access:t time_access_set:T time_backup time_create time_delta time_metadata:t time_modify:t time_modify_set:T
    mounted_on_fileid:h dir_notif_delay dirent_notif_delay dacl sacl change_policy fs_status fs_layout_types layout_hint
    layout_types layout_blksize layout_alignment fs_locations_info mdsthreshold retention_get retention_set retentevt_get
    retentevt_set retention_hold mode_set_masked suppattr_exclcreat:m fs_charset_cap clone_blksize:w space_freed
    change_attr_type sec_label mode_umask xattr_support'''.split()
ATTRS = [a.partition(':')[0] for a in _attrs]
_code = dict(a.split(':') for a in _attrs if ':' in a)
ANSWERED = [a for a in ATTRS if a in _code and not a.endswith('_set')]  # every attribute barge answers


class NfsError(Exception):
    """A helper's compound that failed: its status and the whole reply."""
    def __init__(self, status, reply): super().__init__(f'{status.name}: {list(reply)}'); self.status, self.reply = status, reply
class RpcError(Exception):
    """An RPC reply other than success; the message is the RFC 5531 name."""
class XdrError(Exception):
    """A reply that breaks its XDR."""


class Stateid(NamedTuple):
    seqid: int
    other: bytes
ANON, BYPASS, CURRENT = Stateid(0, bytes(12)), Stateid(2**32 - 1, b'\xff' * 12), Stateid(1, bytes(12))
class Time(NamedTuple):
    sec: int
    nsec: int
    @property
    def ns(self): return self.sec * 10**9 + self.nsec
class ChangeInfo(NamedTuple):
    atomic: bool
    before: int
    after: int
class Channel(NamedTuple):
    """channel_attrs4."""
    headerpad: int = 0
    request: int = (1 << 20) + 4096
    response: int = (1 << 20) + 4096
    cached: int = 4096
    ops: int = 256
    slots: int = 64
class Cred(NamedTuple):
    uid: int = 0
    gid: int = 0
    gids: tuple = ()
    machine: str = 'wire'
    flavor: int = 1  # AUTH_SYS; 0 sends AUTH_NONE


# XDR. enc('whs', 1, 2, sid) and Unpacker.get('whs') share these codes: w u32, h u64, b bool, o opaque, n name (str),
# f fixed bytes as given, v verifier, i session id, s stateid, m bitmap (attribute names), a fattr4 (dict), t nfstime4,
# T settime4, c change_info4, C channel_attrs4, e status, y file type.
def u32(v): return struct.pack('>I', v)
def u64(v): return struct.pack('>Q', v)
def opaque(v): return u32(len(v)) + v + bytes(-len(v) % 4)
def name(v): return os.fsencode(v) if isinstance(v, str) else v

def bitmap(attrs):
    """bitmap4 of attribute names or numbers; bytes go as they are."""
    if isinstance(attrs, bytes): return attrs
    bits = sum(1 << n for n in {a if isinstance(a, int) else ATTRS.index(a) for a in attrs})
    words = [bits >> i & 0xffffffff for i in range(0, bits.bit_length(), 32)]
    return u32(len(words)) + b''.join(map(u32, words))

def fattr(attrs):
    """fattr4 of {name: value}, in number order; a value given as bytes goes as it is."""
    if isinstance(attrs, bytes): return attrs
    values = [(a, attrs[a]) for a in sorted(attrs, key=ATTRS.index)]
    return bitmap(attrs) + opaque(b''.join(v if isinstance(v, bytes) and _code.get(a) != 'o' else enc(_code[a], v) for a, v in values))

def settime(v):
    """settime4: None is the server's time; else nanoseconds or (sec, nsec)."""
    return u32(0) if v is None else u32(1) + struct.pack('>qI', *(divmod(v, 10**9) if isinstance(v, int) else v))

_put = dict(w=u32, h=u64, b=lambda v: u32(bool(v)), o=opaque, n=lambda v: opaque(name(v)), f=bytes, v=bytes, i=bytes,
    s=lambda v: v if isinstance(v, bytes) else u32(v[0]) + v[1], m=bitmap, a=fattr, t=lambda v: struct.pack('>qI', *v),
    T=settime, C=lambda v: struct.pack('>6I', *v) + u32(0), e=u32, y=u32)

def enc(codes, *values):
    if len(codes) > 1 and len(values) == 1: values = values[0]
    return b''.join(_put[c](v) for c, v in zip(codes, values, strict=True))


class Unpacker:
    def __init__(self, data): self.data, self.at = data, 0
    def left(self): return len(self.data) - self.at
    def fixed(self, n):
        if n > self.left(): raise XdrError(f'{n} bytes wanted at {self.at} of {len(self.data)}')
        self.at += n
        return self.data[self.at - n:self.at]
    def word(self): return int.from_bytes(self.fixed(4))
    def hyper(self): return int.from_bytes(self.fixed(8))
    def boolean(self):
        if (v := self.word()) > 1: raise XdrError(f'boolean {v}')
        return v == 1
    def opaque(self):
        v = self.fixed(n := self.word())
        if any(self.fixed(-n % 4)): raise XdrError('padding is not zero')
        return v
    def bitmap(self):
        words = [self.word() for _ in range(self.word())]
        return {ATTRS[n] if n < len(ATTRS) else n for n in range(32 * len(words)) if words[n // 32] >> n % 32 & 1}
    def fattr(self):
        names, values = self.bitmap(), Unpacker(self.opaque())
        out = {a: values.get(_code[a]) for a in ATTRS if a in names}
        values.end()
        return out
    def end(self):
        if self.left(): raise XdrError(f'{self.left()} bytes too many')
    def get(self, codes):
        out = tuple(_get[c](self) for c in codes)
        return out[0] if len(out) == 1 else out
    def list(self, codes): return [self.get(codes) for _ in range(self.word())]

def _enum(kind, v): return kind(v) if v in kind else v

_get = dict(w=Unpacker.word, h=Unpacker.hyper, b=Unpacker.boolean, o=Unpacker.opaque, n=lambda u: os.fsdecode(u.opaque()),
    v=lambda u: u.fixed(8), i=lambda u: u.fixed(16), s=lambda u: Stateid(u.word(), u.fixed(12)), m=Unpacker.bitmap,
    a=Unpacker.fattr, t=lambda u: Time(*struct.unpack('>qI', u.fixed(12))), c=lambda u: ChangeInfo(*u.get('bhh')),
    C=lambda u: (Channel(*u.get('wwwwww')), u.list('w'))[0], e=lambda u: _enum(Status, u.word()), y=lambda u: _enum(Ftype, u.word()))


# Operation builders. A stateid argument is a Stateid or 16 bytes, a name str or bytes, attributes a dict by name.
def RAW(op, args=b''): return u32(op) + args
def _op(op, codes='', *values): return u32(op) + b''.join(_put[c](v) for c, v in zip(codes, values, strict=True))

def ACCESS(mask=0x3f): return _op(Op.ACCESS, 'w', mask)
def ALLOCATE(stateid, offset, length): return _op(Op.ALLOCATE, 'shh', stateid, offset, length)
def BIND_CONN_TO_SESSION(session, direction=3, rdma=False): return _op(Op.BIND_CONN_TO_SESSION, 'iwb', session, direction, rdma)
def CLONE(source, target, source_offset=0, target_offset=0, count=0):
    return _op(Op.CLONE, 'sshhh', source, target, source_offset, target_offset, count)
def CLOSE(stateid=CURRENT, seqid=0): return _op(Op.CLOSE, 'ws', seqid, stateid)
def COMMIT(offset=0, count=0): return _op(Op.COMMIT, 'hw', offset, count)
def COPY(source, target, source_offset=0, target_offset=0, count=0, consecutive=True, synchronous=True, servers=()):
    """servers: the netloc4 names of an inter-server copy."""
    return _op(Op.COPY, 'sshhhbbw', source, target, source_offset, target_offset, count, consecutive, synchronous,
               len(servers)) + b''.join(enc('wn', 1, s) for s in servers)
def CREATE(file, type=Ftype.DIR, attrs={}, target='', dev=(0, 0)):
    data = enc('n', target) if type == Ftype.LNK else enc('ww', *dev) if type in (Ftype.BLK, Ftype.CHR) else b''
    return _op(Op.CREATE, 'wfna', type, data, file, attrs)
def CREATE_SESSION(clientid, seqid, flags=2, fore=Channel(), back=Channel(0, 4096, 4096, 0, 2, 1), program=0x40000000, cred=Cred()):
    security = u32(cred.flavor) + (_authsys(cred) if cred.flavor == 1 else b'')
    return _op(Op.CREATE_SESSION, 'hwwCCwwf', clientid, seqid, flags, fore, back, program, 1, security)
def DEALLOCATE(stateid, offset, length): return _op(Op.DEALLOCATE, 'shh', stateid, offset, length)
def DELEGRETURN(stateid): return _op(Op.DELEGRETURN, 's', stateid)
def DESTROY_CLIENTID(clientid): return _op(Op.DESTROY_CLIENTID, 'h', clientid)
def DESTROY_SESSION(session): return _op(Op.DESTROY_SESSION, 'i', session)
def EXCHANGE_ID(owner, verifier, flags=0, domain='', impl='wire', protect=u32(0)):
    """domain and impl are the client's nfs_impl_id4; domain None sends none."""
    about = u32(0) if domain is None else enc('wnnhw', 1, domain, impl, 0, 0)
    return _op(Op.EXCHANGE_ID, 'vnwff', verifier, owner, flags, protect, about)
def FREE_STATEID(stateid): return _op(Op.FREE_STATEID, 's', stateid)
def GETATTR(*attrs): return _op(Op.GETATTR, 'm', attrs or ANSWERED)
def GETFH(): return _op(Op.GETFH)
def LINK(file): return _op(Op.LINK, 'n', file)
def LOCK(type, offset, length, stateid, owner=None, reclaim=False, open_seqid=0, seqid=0, clientid=0):
    """With an owner, stateid is the open's and a lock state is made; without, it is the lock state's."""
    who = enc('bsw', False, stateid, seqid) if owner is None else enc('bwswhn', True, open_seqid, stateid, seqid, clientid, owner)
    return _op(Op.LOCK, 'wbhhf', type, reclaim, offset, length, who)
def LOCKT(type, offset, length, owner, clientid=0): return _op(Op.LOCKT, 'whhhn', type, offset, length, clientid, owner)
def LOCKU(offset, length, stateid, type=WRITE_LT, seqid=0): return _op(Op.LOCKU, 'wwshh', type, seqid, stateid, offset, length)
def LOOKUP(file): return _op(Op.LOOKUP, 'n', file)
def LOOKUPP(): return _op(Op.LOOKUPP)
def NVERIFY(attrs): return _op(Op.NVERIFY, 'a', attrs)
def OPEN(file=None, access=SHARE_READ, deny=DENY_NONE, *, owner='owner', create=None, attrs={}, verifier=bytes(8), claim=None,
         delegation=0, seqid=0, clientid=0):
    """create: None or a createmode. claim: by default CLAIM_NULL with a file name, CLAIM_FH without. delegation: the type
    a CLAIM_PREVIOUS had, or the stateid of a CLAIM_DELEGATE_CUR or CLAIM_DELEG_CUR_FH. WANT_* bits (0x100 a read
    delegation, 0x400 none) go into access."""
    if claim is None: claim = CLAIM_FH if file is None else CLAIM_NULL
    how = u32(0) if create is None else enc('ww', 1, create) + {EXCLUSIVE: lambda: enc('v', verifier),
        EXCLUSIVE4_1: lambda: enc('va', verifier, attrs)}.get(create, lambda: fattr(attrs))()
    what = {CLAIM_NULL: 'n', CLAIM_DELEGATE_PREV: 'n', CLAIM_PREVIOUS: 'w', CLAIM_DELEGATE_CUR: 'sn', CLAIM_DELEG_CUR_FH: 's'}
    args = dict(n=file, w=delegation, s=delegation)
    return _op(Op.OPEN, 'wwwhnfw', seqid, access, deny, clientid, owner, how, claim) + b''.join(
        _put[c](args[c]) for c in what.get(claim, ''))
def OPENATTR(createdir=False): return _op(Op.OPENATTR, 'b', createdir)
def OPEN_DOWNGRADE(stateid, access, deny=DENY_NONE, seqid=0): return _op(Op.OPEN_DOWNGRADE, 'swww', stateid, seqid, access, deny)
def PUTFH(fh): return _op(Op.PUTFH, 'o', fh)
def PUTROOTFH(): return _op(Op.PUTROOTFH)
def READ(stateid=ANON, offset=0, count=1 << 20): return _op(Op.READ, 'shw', stateid, offset, count)
def READDIR(cookie=0, attrs=('type', 'fileid'), maxcount=8192, dircount=4096, verifier=bytes(8)):
    return _op(Op.READDIR, 'hvwwm', cookie, verifier, dircount, maxcount, attrs)
def READLINK(): return _op(Op.READLINK)
def READ_PLUS(stateid=ANON, offset=0, count=1 << 20): return _op(Op.READ_PLUS, 'shw', stateid, offset, count)
def RECLAIM_COMPLETE(one_fs=False): return _op(Op.RECLAIM_COMPLETE, 'b', one_fs)
def REMOVE(file): return _op(Op.REMOVE, 'n', file)
def RENAME(old, new): return _op(Op.RENAME, 'nn', old, new)
def RESTOREFH(): return _op(Op.RESTOREFH)
def SAVEFH(): return _op(Op.SAVEFH)
def SECINFO(file): return _op(Op.SECINFO, 'n', file)
def SECINFO_NO_NAME(style=0): return _op(Op.SECINFO_NO_NAME, 'w', style)
def SEEK(stateid, offset, hole=False): return _op(Op.SEEK, 'shw', stateid, offset, hole)
def SEQUENCE(session, seqid, slot=0, highest=None, cachethis=False):
    return _op(Op.SEQUENCE, 'iwwwb', session, seqid, slot, slot if highest is None else highest, cachethis)
def SETATTR(attrs, stateid=ANON): return _op(Op.SETATTR, 'sa', stateid, attrs)
def TEST_STATEID(*stateids): return _op(Op.TEST_STATEID, 'w', len(stateids)) + b''.join(map(_put['s'], stateids))
def VERIFY(attrs): return _op(Op.VERIFY, 'a', attrs)
def WRITE(data, stateid=ANON, offset=0, stable=FILE_SYNC): return _op(Op.WRITE, 'shwo', stateid, offset, stable, data)


# What a successful operation returns: a code string alone is the value itself, one with names an object with those fields.
def _open(u):
    out = _fields(u, 'scwm', 'stateid cinfo rflags attrset')
    out.delegation = None
    kind = u.word()
    if kind == 3:  # OPEN_DELEGATE_NONE_EXT
        out.why = u.word()
        if out.why in (1, 2): u.boolean()
    elif kind:
        out.delegation = _fields(u, 'sb', 'stateid recall')
        out.delegation.type = kind
        if kind == 2: out.delegation.limit = u.get('whw' if (by := u.word()) == 2 else 'h'), by
        out.delegation.ace = u.get('wwwn')
    return out
def _readdir(u):
    out = Fields(verifier=u.fixed(8), entries=[])
    while u.boolean(): out.entries.append(_fields(u, 'hna', 'cookie name attrs'))
    out.eof = u.boolean()
    return out
def _secinfo(u): return [(f, u.get('oww')) if f == 6 else f for f in (u.word() for _ in range(u.word()))]
def _read_plus(u):
    """contents: (offset, bytes) for data, (offset, length) for a hole."""
    return Fields(eof=u.boolean(), contents=[u.get('ho' if u.word() == 0 else 'hh') for _ in range(u.word())])
def _exchange_id(u):
    out = _fields(u, 'hwwwhoo', 'clientid seqid flags protect minor_id major_id scope')
    out.impl = u.list('nnhw')
    return out
def _copy(u):
    ids = u.list('s')
    out = _fields(u, 'hwvbb', 'count committed verifier consecutive synchronous')
    out.callback = ids
    return out
_results = {Op.ACCESS: ('ww', 'supported access'), Op.CLOSE: 's', Op.COMMIT: 'v', Op.CREATE: ('cm', 'cinfo attrset'), Op.GETATTR: 'a',
    Op.GETFH: 'o', Op.LINK: 'c', Op.LOCK: 's', Op.LOCKU: 's', Op.OPEN: _open, Op.OPEN_DOWNGRADE: 's', Op.READ: ('bo', 'eof data'),
    Op.READDIR: _readdir, Op.READLINK: 'n', Op.REMOVE: 'c', Op.RENAME: ('cc', 'source target'), Op.SECINFO: _secinfo,
    Op.SECINFO_NO_NAME: _secinfo, Op.WRITE: ('wwv', 'count committed verifier'), Op.BIND_CONN_TO_SESSION: ('iwb', 'session direction rdma'),
    Op.EXCHANGE_ID: _exchange_id, Op.CREATE_SESSION: ('iwwCC', 'session seqid flags fore back'),
    Op.SEQUENCE: ('iwwwww', 'session seqid slot highest target flags'), Op.TEST_STATEID: lambda u: u.list('e'), Op.COPY: _copy,
    Op.READ_PLUS: _read_plus, Op.SEEK: ('bh', 'eof offset')}

def _fields(u, codes, names): return Fields(**dict(zip(names.split(), u.get(codes), strict=True)))

def _decode(op, status, u):
    if op == Op.SETATTR: return u.bitmap()  # the attributes set, on failure too
    if status == Status.DENIED and op in (Op.LOCK, Op.LOCKT): return _fields(u, 'hhwhn', 'offset length type clientid owner')
    if status: return None
    how = _results.get(op, '')
    return how(u) if callable(how) else _fields(u, *how) if isinstance(how, tuple) else u.get(how) if how else None


class Result(NamedTuple):
    op: Op
    status: Status
    value: object = None

class Reply(list):
    """The Results of a compound, with its status and tag. A SEQUENCE that call() put in front and that succeeded is not
    in the list but in .sequence; .raw is the whole COMPOUND result."""
    def __init__(self, body):
        u = Unpacker(body)
        self.raw, self.sequence = body, None
        self.status, self.tag = u.get('eo')
        for _ in range(u.word()):
            op, status = _enum(Op, u.word()), u.get('e')
            self.append(Result(op, status, _decode(op, status, u)))
        u.end()
    def ok(self):
        if self.status: raise NfsError(self.status, self)
        return self
    @property
    def value(self): return self[-1].value
    def get(self, op):
        """The value of the last result of this operation."""
        return next(r.value for r in reversed(self) if r.op == op)


def _authsys(c): return enc('wnwww', 0, c.machine, c.uid, c.gid, len(c.gids)) + b''.join(map(u32, c.gids))

class Conn:
    """A TCP connection and the thread that reads it: a reply waits for its xid's caller, a callback goes to on_call."""
    def __init__(self, address, on_call, timeout, source=None):
        self.sock = socket.create_connection(address, timeout, source and (source, 0))
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.on_call, self.replies, self.error = on_call, defaultdict(deque), None
        self.news, self.sending = threading.Condition(), threading.Lock()
        threading.Thread(target=self._read, daemon=True).start()
    def send(self, record, fragment=None):
        """One record, in fragments of that many bytes if asked."""
        size = fragment or len(record) or 1
        parts = [record[i:i + size] for i in range(0, len(record), size)] or [b'']
        with self.sending:
            self.sock.sendall(b''.join(u32(len(p) | (i == len(parts)) << 31) + p for i, p in enumerate(parts, 1)))
    def wait(self, xid, timeout):
        with self.news:
            self.news.wait_for(lambda: self.replies[xid] or self.error, timeout)
            if self.replies[xid]: return self.replies[xid].popleft()
            if self.error: raise ConnectionResetError(f'connection lost: {self.error!r}') from self.error
        raise TimeoutError(f'no reply to xid {xid:#x} in {timeout} s')
    def close(self):
        try: self.sock.shutdown(socket.SHUT_RDWR)
        except OSError: pass
        self.sock.close()
    def _exact(self, n):
        out = bytearray()
        while len(out) < n:
            try: part = self.sock.recv(n - len(out))
            except TimeoutError: continue  # the timeout is for senders
            if not part: raise EOFError('closed by the server')
            out += part
        return bytes(out)
    def _read(self):
        try:
            while True:
                record, last = b'', False
                while not last:
                    mark = int.from_bytes(self._exact(4))
                    record, last = record + self._exact(mark & 0x7fffffff), mark >> 31
                if record[4:8] == u32(0): self.on_call(self, record)
                else:
                    with self.news: self.replies[int.from_bytes(record[:4])].append(record); self.news.notify_all()
        except Exception as e:
            with self.news: self.error = e; self.news.notify_all()


@dataclass
class Call:
    """A request sent: what finish() waits for and resend() sends again."""
    conn: Conn
    xid: int
    record: bytes
    slot: int | None
    seqid: int | None

@dataclass
class CbReply:
    """How to answer one callback: the status of CB_SEQUENCE (the rest runs only if OK) and of CB_RECALL, after delay
    seconds, or not at all."""
    sequence: int = 0
    recall: int = 0
    delay: float = 0
    drop: bool = False

_xids = itertools.count(int.from_bytes(os.urandom(3)) << 8)

class Client:
    """One client owner. Nothing is sent before mount(); the pieces of a mount are methods of their own.

    A slot's sequence id moves on when its reply arrives, so after a timeout or a lost connection the slot still owes that
    request: resend() it. callbacks lists every callback received; cb_script holds the CbReplys for the next ones, and
    cb_default answers when it is empty. Requests on different slots may run at once: start() them, then finish()."""
    def __init__(self, port, owner=None, *, host='127.0.0.1', minor=2, verifier=None, domain='', impl='wire', cred=Cred(), timeout=10,
                 source=None):
        """source is the address to connect from, of this client's later connections too."""
        self.address, self.minor, self.cred, self.timeout, self.source = (host, port), minor, cred, timeout, source
        self.owner = name(owner if owner is not None else f'wire-{os.urandom(6).hex()}')
        self.verifier, self.domain, self.impl = verifier or os.urandom(8), domain, impl
        self.clientid = self.create_seqid = self.session = self.root = self.last = None
        self.seqids, self.program = defaultdict(int), 0x40000000
        self.callbacks, self.cb_script, self.cb_default, self._recalls = [], deque(), CbReply(), queue.Queue()
        self.conns = []
        self.conn = self.connect()

    # connections
    def connect(self, source=None):
        """Another connection, for call(conn=...) or bind(); .conn stays the default one."""
        self.conns.append(conn := Conn(self.address, self._callback, self.timeout, source or self.source))
        return conn
    def reconnect(self, bind=False):
        """Drop every connection and make a new one, bound to the session for both channels if asked."""
        self.disconnect()
        self.conn = self.connect()
        if bind: self.bind()
        return self
    def disconnect(self):
        """Close the sockets and say nothing to the server."""
        for conn in self.conns: conn.close()
        self.conns = []
    def __enter__(self): return self
    def __exit__(self, *_): self.disconnect()

    # requests
    def rpc(self, args=b'', proc=1, prog=100003, vers=4, conn=None, fragment=None, slot=None, seqid=None):
        """Send one RPC call and return its Call."""
        xid = next(_xids) & 0xffffffff
        body = _authsys(self.cred) if self.cred.flavor == 1 else b''
        record = enc('wwwwwwwowo', xid, 0, 2, prog, vers, proc, self.cred.flavor, body, 0, b'') + args
        self.last = Call(conn or self.conn, xid, record, slot, seqid)
        self.last.conn.send(record, fragment)
        return self.last
    def result(self, call, timeout=None):
        """The body of the reply to an rpc(); RpcError unless it was accepted and a success."""
        u = Unpacker(call.conn.wait(call.xid, timeout or self.timeout))
        u.fixed(8)
        if u.word(): raise RpcError('RPC_MISMATCH' if u.word() == 0 else f'AUTH_ERROR {u.word()}')
        u.get('wo')
        if stat := u.word(): raise RpcError('SUCCESS PROG_UNAVAIL PROG_MISMATCH PROC_UNAVAIL GARBAGE_ARGS SYSTEM_ERR'.split()[stat])
        return u.data[u.at:]
    def start(self, ops, *, slot=0, seqid=None, cachethis=False, highest=None, minor=None, tag=b'', count=None, conn=None, fragment=None):
        """Send a COMPOUND, behind a SEQUENCE on the slot unless slot is None. count lies about the number of operations."""
        if slot is not None:
            seqid = (self.seqids[slot] + 1) & 0xffffffff if seqid is None else seqid
            ops = [SEQUENCE(self.session, seqid, slot, highest, cachethis), *ops]
        args = enc('oww', tag, self.minor if minor is None else minor, len(ops) if count is None else count) + b''.join(ops)
        return self.rpc(args, conn=conn, fragment=fragment, slot=slot, seqid=seqid)
    def finish(self, call, timeout=None):
        reply = Reply(self.result(call, timeout))
        if call.slot is not None and reply and reply[0][:2] == (Op.SEQUENCE, Status.OK):
            reply.sequence = reply.pop(0).value
            self.seqids[call.slot] = call.seqid
        return reply
    def call(self, ops, timeout=None, **how):
        """The Reply to these operations in one compound; how is start()'s."""
        return self.finish(self.start(ops, **how), timeout)
    def at(self, fh, *ops, **how): return self.call([PUTFH(fh), *ops], **how)
    def compound(self, ops, **how):
        """Without a SEQUENCE in front."""
        return self.call(ops, slot=None, **how)
    def resend(self, call=None, conn=None, timeout=None):
        """Send a request again, the last by default, byte for byte. If the first reply is still to come, this returns the
        first of the two to arrive, and finish(call) the other."""
        again = replace(call or self.last, conn=conn or self.conn)
        again.conn.send(again.record)
        return self.finish(again, timeout)

    # client and session
    def exchange_id(self, flags=0):
        r = self.compound([EXCHANGE_ID(self.owner, self.verifier, flags, self.domain, self.impl)]).ok().value
        self.clientid, self.create_seqid = r.clientid, r.seqid
        return r
    def create_session(self, flags=2, fore=Channel(), back=Channel(0, 4096, 4096, 0, 2, 1)):
        r = self.compound([CREATE_SESSION(self.clientid, self.create_seqid, flags, fore, back, self.program, self.cred)]).ok().value
        self.session, self.create_seqid = r.session, self.create_seqid + 1
        self.seqids.clear()
        return r
    def reclaim_complete(self): return self.call([RECLAIM_COMPLETE()]).ok()
    def mount(self, complete=True, **session):
        """EXCHANGE_ID, CREATE_SESSION, RECLAIM_COMPLETE unless complete is false, and the root handle."""
        self.exchange_id()
        self.create_session(**session)
        if complete: self.reclaim_complete()
        self.root = self.walk()
        return self
    def unmount(self):
        """DESTROY_SESSION, DESTROY_CLIENTID, then disconnect."""
        self.compound([DESTROY_SESSION(self.session)]).ok()
        self.compound([DESTROY_CLIENTID(self.clientid)]).ok()
        self.disconnect()
    def bind(self, direction=3, conn=None): return self.compound([BIND_CONN_TO_SESSION(self.session, direction)], conn=conn).ok().value

    # callbacks
    def recall(self, timeout=None):
        """The next CB_RECALL not yet taken by this method; TimeoutError if none comes."""
        try: return self._recalls.get(timeout=self.timeout if timeout is None else timeout)
        except queue.Empty: raise TimeoutError('no CB_RECALL') from None
    def _callback(self, conn, record):
        u = Unpacker(record)
        cb = _fields(u, 'wwwwww', 'xid type rpcvers program version proc')
        cb.conn, cb.time, cb.cred, _, cb.ops = conn, time.monotonic(), u.get('wo'), u.get('wo'), []
        accepted = u32(cb.xid) + u32(1) + bytes(16)
        if cb.proc == 0: return conn.send(accepted)
        cb.tag, cb.minor, _, n = u.get('owww')
        for _ in range(n):
            cb.ops.append(op := u.word())
            if op == 11:
                cb.session, cb.seqid, cb.slot, cb.highest, cb.cachethis = u.get('iwwwb')
                for _ in range(u.word()): u.fixed(16); u.list('ww')
            elif op == 4: cb.stateid, cb.truncate, cb.fh = u.get('sbo')
            else: break
        how = cb.answer = self.cb_script.popleft() if self.cb_script else self.cb_default
        self.callbacks.append(cb)
        results = [enc('ww', 11, how.sequence)]
        if how.sequence == 0:
            results = [enc('wwiwwww', 11, 0, cb.session, cb.seqid, cb.slot, cb.highest, cb.highest), enc('ww', 4, how.recall)]
        reply = accepted + enc('wow', how.sequence or how.recall, cb.tag, len(results)) + b''.join(results)
        def answer():
            try: conn.send(reply)
            except OSError: pass  # the connection went first
        if how.delay and not how.drop:
            timer = threading.Timer(how.delay, answer)
            timer.daemon = True
            timer.start()
        elif not how.drop: answer()
        if 4 in cb.ops: self._recalls.put(cb)

    # files
    def _to(self, path, start): return [PUTFH(start) if start else PUTROOTFH(), *(LOOKUP(p) for p in name(path).split(b'/') if p)]
    def walk(self, path='', start=None):
        """The handle of a path below the root, or below the handle start."""
        return self.call([*self._to(path, start), GETFH()]).ok().value
    def open(self, path, access=SHARE_READ, deny=DENY_NONE, start=None, **how):
        """OPEN by name; how is OPEN's. Returns its result (stateid, delegation, ...) with the handle as .fh, which the
        methods below take; they also take a bare handle, and use the anonymous stateid with it."""
        parent, _, file = name(path).rpartition(b'/')
        r = self.call([*self._to(parent, start), OPEN(file, access, deny, **how), GETFH()]).ok()
        f = r.get(Op.OPEN)
        f.fh = r.value
        return f
    @staticmethod
    def _file(f): return (f, ANON) if isinstance(f, bytes) else (f.fh, f.stateid)
    def close(self, f): return self.at(f.fh, CLOSE(f.stateid)).ok()
    def read(self, f, offset=0, count=None):
        """count bytes, or to the end of the file, in READs of up to 1 MiB."""
        (fh, sid), out, eof = self._file(f), bytearray(), False
        while not eof and (count is None or len(out) < count):
            r = self.at(fh, READ(sid, offset + len(out), min(1 << 20, (1 << 20) if count is None else count - len(out)))).ok().value
            if not r.data and not r.eof: raise XdrError('READ returned nothing before the end of the file')
            out, eof = out + r.data, r.eof
        return bytes(out)
    def write(self, f, data, offset=0, stable=FILE_SYNC):
        """One WRITE of up to 1 MiB."""
        fh, sid = self._file(f)
        return self.at(fh, WRITE(data, sid, offset, stable)).ok().value
    def getattr(self, fh, *attrs): return self.at(fh, GETATTR(*attrs)).ok().value
    def pages(self, fh, attrs=('type', 'fileid'), maxcount=8192, cookie=0):
        """The READDIR results of a directory, page by page."""
        while True:
            yield (page := self.at(fh, READDIR(cookie, attrs, maxcount)).ok().value)
            if page.eof: return
            if not page.entries: raise XdrError('READDIR returned no entry before the end of the directory')
            cookie = page.entries[-1].cookie
    def readdir(self, fh, attrs=('type', 'fileid'), maxcount=8192):
        return [e for page in self.pages(fh, attrs, maxcount) for e in page.entries]


class Server:
    """A barge process of its own: with Server(lease=5) as srv: ...

    srv.export and srv.state (its working directory: barge.key, barge.clients, log) are made under $TMPDIR and removed at
    the end; dirs are directories to make in the export first. exports is the text of an exports table, {export} in it
    standing for the export's path. barge's other arguments are the settings, which restart() may change."""
    def __init__(self, binary=None, *, port=None, dirs=(), exports=None, workers=4, slots=64, lease=90, writable=1, buffers=0, squash=0,
                 verbose=1, delegations=1, clients=0):
        binary = binary or os.environ.get('BARGE')
        if not binary: raise RuntimeError('set BARGE to the barge binary to test')
        self.binary, self.port, self._any_port, self.proc = Path(binary).resolve(), port, port is None, None
        self.settings = dict(exports=exports, workers=workers, slots=slots, lease=lease, writable=writable, buffers=buffers,
                             squash=squash, verbose=verbose, delegations=delegations, clients=clients)
        self._dirs, self._clients = dirs, []
    def __enter__(self):
        self.dir = Path(tempfile.mkdtemp(prefix='barge-'))
        self.export, self.state = self.dir / 'export', self.dir / 'state'
        self.dir.chmod(0o755)
        try:
            self.state.mkdir()
            for d in ('.', *self._dirs): (self.export / d).mkdir(parents=True, exist_ok=True)
            return self.start()
        except BaseException:
            self.__exit__(None, None, None)
            raise
    def __exit__(self, kind, error, trace):
        for c in self._clients: c.disconnect()
        self.kill()
        if error: error.add_note('the end of barge\'s log:\n' + '\n'.join(self.log.splitlines()[-40:]))
        shutil.rmtree(self.dir, ignore_errors=True)
    @property
    def log(self):
        """All barge printed, over every restart."""
        path = self.state / 'log'
        return path.read_text(errors='replace') if path.exists() else ''
    def start(self):
        s = dict(self.settings)
        exports, env = s.pop('exports'), dict(os.environ, BARGE_EXPORTS='0')
        if exports is not None:
            (self.state / 'exports').write_text(exports.replace('{export}', str(self.export)))
            env['BARGE_EXPORTS'] = str(self.state / 'exports')
        for _ in range(5):
            if self.port is None:
                with socket.create_server(('', 0)) as free: self.port = free.getsockname()[1]
            seen = len(self.log)
            with open(self.state / 'log', 'ab') as log:
                self.proc = subprocess.Popen([self.binary, str(self.port), self.export, *map(str, s.values())], cwd=self.state,
                                             env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
            end = time.monotonic() + 30
            while self.proc.poll() is None and time.monotonic() < end:
                if '] barge: NFSv4' in self.log[seen:]: self._any_port = False; return self  # printed once it listens
                time.sleep(0.01)
            said = self.log[seen:]
            self.kill()
            if not (self._any_port and 'AddressInUse' in said): break
            self.port = None
        raise RuntimeError(f'barge did not start:\n{said}')
    def kill(self, how=signal.SIGKILL):
        if self.proc: self.proc.send_signal(how); self.proc.wait(30); self.proc = None
    def pause(self):
        """Stop every thread; the kernel still accepts connections and data."""
        self.proc.send_signal(signal.SIGSTOP)
        os.waitpid(self.proc.pid, os.WUNTRACED)
    def resume(self): self.proc.send_signal(signal.SIGCONT)
    def wait_log(self, text, count=1, timeout=10):
        """Wait until the log has the text count times."""
        end = time.monotonic() + timeout
        while self.log.count(text) < count:
            if time.monotonic() > end: raise TimeoutError(f'not logged {count} time(s): {text}')
            time.sleep(0.01)
    def restart(self, **settings):
        """Kill it and start it on the same port and state, with these settings changed."""
        self.kill()
        self.settings |= settings
        return self.start()
    def client(self, owner=None, *, mount=True, complete=True, **how):
        """A Client of this server, mounted unless mount is false, disconnected at the end."""
        self._clients.append(c := Client(self.port, owner, **how))
        return c.mount(complete) if mount else c
