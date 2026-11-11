//! The bridge to the parsers generated from `ksy/nfs4_xdr.ksy`.
const std = @import("std");
const kaitai = @import("kaitai");
const Xdr = @import("xdr.zig");

pub const Nfs4Xdr = @import("gen/nfs4_xdr.zig").Nfs4Xdr;

/// Which decoder the build selected (`-Dxdr`): the generated one, or the
/// hand-written `Xdr.Reader` sequences it replaced.
pub const generated = @import("build_options").xdr == .kaitai;

/// Reads one generated structure from where `r` stands and moves `r` past
/// it. `arena` holds the structure's lists; one that has none never
/// allocates and can be given `.failing`.
pub fn decode(comptime T: type, r: *Xdr.Reader, arena: std.mem.Allocator) kaitai.Error!T {
    var io: kaitai.Stream = .{ .bytes = r.buf, .offset = r.pos };
    const value = try T.read(arena, &io, null, null);
    r.pos = io.offset;
    return value;
}

/// What a decoding failure is to the RPC layer: arguments that ran out are
/// `Truncated`, anything else about them is `BadLength`; both are answered
/// with GARBAGE_ARGS.
pub fn garbage(err: kaitai.Error) Xdr.Error {
    return switch (err) {
        error.EndOfStream => error.Truncated,
        else => error.BadLength,
    };
}
