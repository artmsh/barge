//! Cost of decoding a request's headers: `zig build bench -Dxdr=pure|kaitai|none`,
//! then `zig-out/bin/xdr-bench <iterations>`.
//!
//! Two requests, built here the way a Linux client sends them: `call` is
//! the start of every compound (RPC header with an AUTH_SYS credential,
//! COMPOUND header, SEQUENCE), `setup` is EXCHANGE_ID followed by
//! CREATE_SESSION.
const std = @import("std");
const support = @import("bench_support.zig");
const decoder = @import("build_options").xdr;
const Xdr = @import("xdr.zig");
const Rpc = @import("rpc.zig");
const args = @import("nfs/args.zig");

fn authSys(w: *Xdr.Writer, with_gids: bool) !void {
    try w.word(0x5eed);
    try w.bytes("client.example.net");
    try w.word(1000);
    try w.word(1000);
    try w.word(3);
    if (with_gids) for ([_]u32{ 4, 24, 1000 }) |g| try w.word(g);
}

fn header(w: *Xdr.Writer, nops: u32) !void {
    try w.word(0x1234_5678); // xid
    try w.word(0); // CALL
    try w.word(2);
    try w.word(100003);
    try w.word(4);
    try w.word(1); // COMPOUND
    try w.word(1); // AUTH_SYS
    var cred_buf: [128]u8 = undefined;
    var cred: Xdr.Writer = .{ .buf = &cred_buf };
    try authSys(&cred, true);
    try w.bytes(cred.written());
    try w.word(0); // AUTH_NONE verifier
    try w.word(0);
    try w.bytes("");
    try w.word(2); // minorversion
    try w.word(nops);
}

fn buildCall(buf: []u8) ![]u8 {
    var w: Xdr.Writer = .{ .buf = buf };
    try header(&w, 3);
    try w.word(53); // SEQUENCE
    try w.fixed(&@as([16]u8, @splat(0xab)));
    try w.word(77);
    try w.word(3);
    try w.word(15);
    try w.word(0);
    // PUTFH and READ follow in a real request; they are not decoded here
    try w.word(22);
    try w.bytes(&@as([32]u8, @splat(0xcd)));
    return w.written();
}

fn buildSetup(buf: []u8) ![]u8 {
    var w: Xdr.Writer = .{ .buf = buf };
    try header(&w, 2);
    try w.word(42); // EXCHANGE_ID
    try w.fixed(&@as([8]u8, @splat(0x11)));
    try w.bytes("Linux NFSv4.2 client.example.net");
    try w.word(0x0103);
    try w.word(0); // SP4_NONE
    try w.word(1);
    try w.bytes("kernel.org");
    try w.bytes("Linux 6.12.0 #1 SMP x86_64");
    try w.hyper(0);
    try w.word(0);
    try w.word(43); // CREATE_SESSION
    try w.hyper(0x0102_0304_0506_0708);
    try w.word(1);
    try w.word(3);
    for (0..2) |_| {
        try w.word(0);
        try w.word(1049620);
        try w.word(1049480);
        try w.word(3428);
        try w.word(8);
        try w.word(64);
        try w.word(0);
    }
    try w.word(0x4000_0000);
    try w.word(1);
    try w.word(1); // AUTH_SYS callback credentials
    try authSys(&w, true);
    return w.written();
}

fn decodeCall(_: std.mem.Allocator, record: []const u8) anyerror!u64 {
    var sum: u64 = record.len;
    if (decoder == .none) return support.fold(sum, record[record.len / 2]);
    const call = try Rpc.parseCall(record);
    sum = support.fold(sum, call.xid);
    sum = support.fold(sum, call.proc);
    sum = support.fold(sum, call.cred.uid);
    sum = support.fold(sum, call.cred.gids);
    sum = support.fold(sum, call.cred.machine.len);
    var r: Xdr.Reader = .{ .buf = call.args };
    const h = try args.compoundHeader(&r);
    sum = support.fold(sum, h.minorversion);
    sum = support.fold(sum, h.nops);
    sum = support.fold(sum, try r.word());
    const s = try args.sequence(&r);
    sum = support.fold(sum, s.sessionid[3]);
    sum = support.fold(sum, s.sequenceid);
    sum = support.fold(sum, s.slotid);
    sum = support.fold(sum, s.highest);
    sum = support.fold(sum, @intFromBool(s.cachethis));
    return support.fold(sum, r.pos);
}

fn decodeSetup(_: std.mem.Allocator, record: []const u8) anyerror!u64 {
    var sum: u64 = record.len;
    if (decoder == .none) return support.fold(sum, record[record.len / 2]);
    const call = try Rpc.parseCall(record);
    var r: Xdr.Reader = .{ .buf = call.args };
    const h = try args.compoundHeader(&r);
    sum = support.fold(sum, h.nops);
    sum = support.fold(sum, try r.word());
    const e = try args.exchangeId(&r);
    sum = support.fold(sum, e.flags);
    sum = support.fold(sum, e.ownerid.len);
    sum = support.fold(sum, e.domain.len);
    sum = support.fold(sum, e.name.len);
    sum = support.fold(sum, try r.word());
    const c = try args.createSession(&r);
    sum = support.fold(sum, c.clientid);
    sum = support.fold(sum, c.fore.maxrequestsize);
    sum = support.fold(sum, c.back.maxrequests);
    sum = support.fold(sum, c.cb_program);
    return support.fold(sum, r.pos);
}

pub fn main(init: std.process.Init) !void {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (argv.len != 2) {
        std.debug.print("usage: xdr-bench <iterations>\n", .{});
        std.process.exit(2);
    }
    const iterations = try std.fmt.parseInt(usize, argv[1], 10);
    @import("log.zig").verbose = false;
    var call_buf: [512]u8 = undefined;
    var setup_buf: [512]u8 = undefined;
    try support.run(init.io, @tagName(decoder) ++ " call ", try buildCall(&call_buf), iterations, decodeCall);
    try support.run(init.io, @tagName(decoder) ++ " setup", try buildSetup(&setup_buf), iterations, decodeSetup);
}
