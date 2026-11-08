//! XDR readers and writers.
const std = @import("std");

pub const Error = error{ Truncated, NoSpace, BadLength };

pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn remaining(r: *const Reader) usize {
        return r.buf.len - r.pos;
    }

    pub fn fixed(r: *Reader, n: usize) Error![]const u8 {
        if (r.remaining() < n) return error.Truncated;
        const out = r.buf[r.pos .. r.pos + n];
        r.pos += n;
        return out;
    }

    pub fn word(r: *Reader) Error!u32 {
        return std.mem.readInt(u32, (try r.fixed(4))[0..4], .big);
    }

    pub fn hyper(r: *Reader) Error!u64 {
        return std.mem.readInt(u64, (try r.fixed(8))[0..8], .big);
    }

    pub fn boolean(r: *Reader) Error!bool {
        return (try r.word()) != 0;
    }

    /// Variable-length opaque: a length word, the bytes, then zero
    /// padding up to the next multiple of four.
    pub fn bytes(r: *Reader) Error![]const u8 {
        const len = try r.word();
        const out = try r.fixed(len);
        _ = try r.fixed(padding(len));
        return out;
    }
};
pub const Writer = struct {
    buf: []u8,
    pos: usize = 0,

    pub fn written(w: *const Writer) []u8 {
        return w.buf[0..w.pos];
    }

    pub fn fixed(w: *Writer, data: []const u8) Error!void {
        if (w.buf.len - w.pos < data.len) return error.NoSpace;
        @memcpy(w.buf[w.pos .. w.pos + data.len], data);
        w.pos += data.len;
    }

    pub fn word(w: *Writer, v: u32) Error!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .big);
        try w.fixed(&b);
    }

    pub fn hyper(w: *Writer, v: u64) Error!void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .big);
        try w.fixed(&b);
    }

    pub fn bytes(w: *Writer, data: []const u8) Error!void {
        try w.word(@intCast(data.len));
        try w.fixed(data);
        const zeros = [4]u8{ 0, 0, 0, 0 };
        try w.fixed(zeros[0..padding(data.len)]);
    }

    /// The unwritten remainder of the buffer, for data that is read
    /// straight into the reply instead of through a copy.
    pub fn room(w: *Writer) []u8 {
        return w.buf[w.pos..];
    }

    /// Commit `n` bytes placed in `room` as the body of an opaque, padded.
    pub fn advance(w: *Writer, n: usize) Error!void {
        w.pos += n;
        const zeros = [4]u8{ 0, 0, 0, 0 };
        try w.fixed(zeros[0..padding(n)]);
    }

    /// Reserve a word now, fill it in later.
    pub fn hole(w: *Writer) Error!usize {
        const at = w.pos;
        try w.word(0);
        return at;
    }

    pub fn patch(w: *Writer, at: usize, v: u32) void {
        std.mem.writeInt(u32, w.buf[at..][0..4], v, .big);
    }
};

pub fn padding(len: usize) usize {
    return (4 - (len % 4)) % 4;
}
