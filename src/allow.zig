//! Which hosts may connect (#14): the client list nfsd took from
//! /etc/exports. IPv4 networks in CIDR form, separated by commas or
//! spaces; a bare address is one host. An empty list lets every host
//! connect, which is what barge did before the list existed; main warns
//! about it at start. barge listens on IPv4 only, so an IPv6 peer never
//! matches a non-empty list.
const std = @import("std");
const Io = std.Io;
const Allow = @This();

pub const max = 32;

pub const Net = struct { addr: u32, mask: u32 };

nets: [max]Net = undefined,
len: usize = 0,

pub const ParseError = error{ TooManyClients, InvalidPrefix, HostBitsSet } || Io.net.Ip4Address.ParseError || std.fmt.ParseIntError;

/// "192.168.88.10,192.168.88.30/32 10.1.0.0/16". A network with host bits
/// set (192.168.88.5/24) is refused rather than widened: it is more likely
/// a typo for one host than a request for the whole network.
pub fn parse(text: []const u8) ParseError!Allow {
    var a: Allow = .{};
    var items = std.mem.tokenizeAny(u8, text, ", ");
    while (items.next()) |item| {
        if (a.len == max) return error.TooManyClients;
        const slash = std.mem.indexOfScalar(u8, item, '/');
        const bits: u8 = if (slash) |i| try std.fmt.parseInt(u8, item[i + 1 ..], 10) else 32;
        if (bits > 32) return error.InvalidPrefix;
        const ip = try Io.net.Ip4Address.parse(item[0 .. slash orelse item.len], 0);
        const mask: u32 = if (bits == 0) 0 else ~@as(u32, 0) << @intCast(32 - bits);
        const addr = std.mem.readInt(u32, &ip.bytes, .big);
        if (addr & ~mask != 0) return error.HostBitsSet;
        a.nets[a.len] = .{ .addr = addr, .mask = mask };
        a.len += 1;
    }
    return a;
}

pub fn permits(a: *const Allow, peer: Io.net.IpAddress) bool {
    if (a.len == 0) return true;
    const ip = switch (peer) {
        .ip4 => |v4| v4,
        .ip6 => return false,
    };
    const addr = std.mem.readInt(u32, &ip.bytes, .big);
    for (a.nets[0..a.len]) |net| if (addr & net.mask == net.addr) return true;
    return false;
}

pub fn format(a: *const Allow, w: *Io.Writer) Io.Writer.Error!void {
    for (a.nets[0..a.len], 0..) |net, i| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, net.addr, .big);
        try w.print("{s}{d}.{d}.{d}.{d}/{d}", .{ if (i == 0) "" else ",", bytes[0], bytes[1], bytes[2], bytes[3], @popCount(net.mask) });
    }
}
