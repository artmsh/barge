//! The bridge to the parsers generated from `ksy/nfs4_xdr.ksy`.
const kaitai = @import("kaitai");
const Xdr = @import("xdr.zig");

pub const Gen = @import("gen/nfs4_xdr.zig").Nfs4Xdr;

/// Which decoder the build selected (`-Dxdr`): the generated one, or the
/// hand-written `Xdr.Reader` sequences it replaced.
pub const generated = @import("build_options").xdr == .kaitai;

/// Reads one generated structure `T` from where `r` stands, moves `r` past
/// it, and hands it over as an `Out`, field by field. Arguments that ran
/// out are `Truncated`; a check the description gives a name (`-error`)
/// fails with that name; anything else is `BadLength`. Nothing here
/// allocates: no type of the description holds a list.
pub fn decode(comptime Out: type, comptime T: type, r: *Xdr.Reader) (Xdr.Error || T.Named)!Out {
    var io: kaitai.Stream = .{ .bytes = r.buf, .offset = r.pos };
    const value = T.read(.failing, &io, null, null) catch |err| return switch (err) {
        error.EndOfStream => error.Truncated,
        else => kaitai.errorIn(T.Named, err) orelse error.BadLength,
    };
    r.pos = io.offset;
    return kaitai.into(Out, value);
}
