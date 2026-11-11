//! ONC RPC record framing, credentials and reply headers.
const std = @import("std");
const Io = std.Io;
const Xdr = @import("xdr.zig");
const wire = @import("wire.zig");

pub const version = 2;

pub const MsgType = enum(u32) { call = 0, reply = 1 };
pub const ReplyStat = enum(u32) { accepted = 0, denied = 1 };
pub const AcceptStat = enum(u32) { success = 0, prog_unavail = 1, prog_mismatch = 2, proc_unavail = 3, garbage_args = 4, system_err = 5 };
pub const RejectStat = enum(u32) { rpc_mismatch = 0, auth_error = 1 };
pub const AuthFlavor = enum(u32) { none = 0, sys = 1, _ };

pub const Cred = struct {
    flavor: AuthFlavor,
    uid: u32 = 0,
    gid: u32 = 0,
    gids: u32 = 0,
    machine: []const u8 = "",
};

pub const Call = struct {
    xid: u32,
    prog: u32,
    vers: u32,
    proc: u32,
    cred: Cred,
    /// Everything after the verifier: the procedure's own arguments.
    args: []const u8,
};

pub const Error = error{ RpcVersion, BadCall, RecordTooBig, EndOfStream } || Xdr.Error || Io.Reader.Error;

/// One RPC message is one record; a record is one or more fragments,
/// each a four-byte mark (last-fragment bit, 31-bit length) then data.
pub fn readRecord(in: *Io.Reader, buf: []u8) Error![]u8 {
    var total: usize = 0;
    while (true) {
        const mark = in.takeInt(u32, .big) catch |err| switch (err) {
            error.EndOfStream => return if (total == 0) error.EndOfStream else error.Truncated,
            else => |e| return e,
        };
        const len: usize = mark & 0x7fff_ffff;
        if (total + len > buf.len) return error.RecordTooBig;
        try in.readSliceAll(buf[total .. total + len]);
        total += len;
        if (mark & 0x8000_0000 != 0) return buf[0..total];
    }
}

pub fn writeRecord(out: *Io.Writer, body: []const u8) !void {
    var mark: [4]u8 = undefined;
    std.mem.writeInt(u32, &mark, 0x8000_0000 | @as(u32, @intCast(body.len)), .big);
    try out.writeAll(&mark);
    try out.writeAll(body);
    try out.flush();
}
/// The call header of one record. With `-Dxdr=kaitai` (the default) it is
/// read by the parser generated from `ksy/nfs4_xdr.ksy`, whose `valid` keys
/// are what tells a reply from a call and RPC version 2 from any other.
pub fn parseCall(record: []const u8) Error!Call {
    if (!wire.generated) return parseCallPure(record);
    var r: Xdr.Reader = .{ .buf = record };
    const c = wire.decode(wire.Nfs4Xdr.RpcCall, &r, .failing) catch |err| return switch (err) {
        error.ValidationNotEqual => error.BadCall,
        error.ValidationLessThan, error.ValidationGreaterThan => error.RpcVersion,
        else => wire.garbage(err),
    };
    const flavor: AuthFlavor = @fromBackingInt(@intFromEnum(c.cred_flavor));
    const cred: Cred = switch (c.cred) {
        .auth_sys => |a| .{ .flavor = flavor, .uid = a.uid, .gid = a.gid, .gids = a.num_gids, .machine = a.machine.data },
        .bytes => .{ .flavor = flavor },
    };
    return .{ .xid = c.xid, .prog = c.prog, .vers = c.vers, .proc = c.procedure, .cred = cred, .args = c.args };
}

pub fn parseCallPure(record: []const u8) Error!Call {
    var r: Xdr.Reader = .{ .buf = record };
    const xid = try r.word();
    if (try r.word() != @backingInt(MsgType.call)) return error.BadCall;
    if (try r.word() != version) return error.RpcVersion;
    const prog = try r.word();
    const vers = try r.word();
    const proc = try r.word();
    const cred = try parseCred(&r);
    _ = try r.word(); // verifier flavor
    _ = try r.bytes(); // verifier body
    return .{ .xid = xid, .prog = prog, .vers = vers, .proc = proc, .cred = cred, .args = record[r.pos..] };
}

pub fn parseCred(r: *Xdr.Reader) Error!Cred {
    const flavor: AuthFlavor = @fromBackingInt(@intCast(try r.word()));
    const body = try r.bytes();
    if (flavor != .sys) return .{ .flavor = flavor };
    var c: Xdr.Reader = .{ .buf = body };
    _ = try c.word(); // stamp
    const machine = try c.bytes();
    const uid = try c.word();
    const gid = try c.word();
    const gids = try c.word();
    return .{ .flavor = flavor, .uid = uid, .gid = gid, .gids = gids, .machine = machine };
}

/// REPLY, MSG_ACCEPTED, a null verifier, then the accept status.
pub fn accepted(w: *Xdr.Writer, xid: u32, stat: AcceptStat) Xdr.Error!void {
    try w.word(xid);
    try w.word(@backingInt(MsgType.reply));
    try w.word(@backingInt(ReplyStat.accepted));
    try w.word(@backingInt(AuthFlavor.none));
    try w.word(0);
    try w.word(@backingInt(stat));
}

pub fn denied(w: *Xdr.Writer, xid: u32, stat: RejectStat) Xdr.Error!void {
    try w.word(xid);
    try w.word(@backingInt(MsgType.reply));
    try w.word(@backingInt(ReplyStat.denied));
    try w.word(@backingInt(stat));
    if (stat == .rpc_mismatch) {
        try w.word(version);
        try w.word(version);
    }
}
