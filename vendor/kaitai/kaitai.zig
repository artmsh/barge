//! Kaitai Struct runtime for Zig.
//!
//! A `Stream` is a cursor over bytes it does not own. Every read returns either a
//! value or a slice into the caller's buffer, so parsing copies nothing; the buffer
//! must stay alive and unchanged for as long as any stream, parsed structure or
//! slice taken from it is in use.
//!
//! Two policies hold for every operation in this file:
//!
//! - A failed read consumes nothing. The cursor (byte offset and pending bits) is
//!   committed only after the request is known to fit.
//! - The cursor never leaves `[0, size()]`. Seeking past the end is an error rather
//!   than a position from which the next read fails.
//!
//! The functions outside `Stream` are what generated parsers call to evaluate
//! Kaitai Struct expressions. They turn the conditions that would be undefined
//! behaviour in an optimised build (division by zero, out-of-range index or size,
//! narrowing overflow) into errors, because the operands come from untrusted input.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Everything a generated parser can fail with. One closed set, named explicitly
/// by every generated function, so that recursive formats do not need inferred
/// error sets.
pub const Error = error{
    /// A read asked for more bytes or bits than remain in the stream.
    EndOfStream,
    /// A seek targeted a position past the end of the stream.
    InvalidSeek,
    /// An integer does not fit where the format uses it: a negative size or
    /// position, or a value too large for the declared type.
    IntegerOverflow,
    DivisionByZero,
    IndexOutOfBounds,
    /// An expression used a conditional field whose condition was false.
    NullValue,
    /// A switched field was used as a type other than the one that was parsed.
    InvalidCast,
    /// Bytes are not valid in the encoding the format declares for them.
    InvalidEncoding,
    /// A string is not a number in the requested base.
    InvalidNumber,
    /// A `process` routine rejected its input.
    ProcessFailed,
    UndecidedEndianness,
    ValidationNotEqual,
    ValidationLessThan,
    ValidationGreaterThan,
    ValidationNotAnyOf,
    ValidationNotInEnum,
    ValidationExpr,
    OutOfMemory,
};

/// The allocator a parse is given: memory that is released all at once.
///
/// It is not thread-safe, which is what makes it cheaper than
/// `std.heap.ArenaAllocator`: an allocation is an add and a compare. It can
/// start in a buffer of the caller's (usually on the stack), so a small tree
/// never reaches the heap, and `reset` empties it for the next item of a
/// caller that reads items one at a time.
pub const Arena = struct {
    child: Allocator,
    /// The chunk being filled, and how much of it is used.
    chunk: []u8 = &.{},
    used: usize = 0,
    /// Heap chunks, newest first; each starts with its header.
    chunks: ?*Chunk = null,
    next_len: usize = 2048,

    const Chunk = struct { next: ?*Chunk, len: usize };

    pub fn init(child: Allocator) Arena {
        return .{ .child = child };
    }

    /// Starts in `buffer`; the heap is used only for what does not fit.
    pub fn initBuffer(child: Allocator, buffer: []u8) Arena {
        return .{ .child = child, .chunk = buffer };
    }

    pub fn deinit(self: *Arena) void {
        var chunk = self.chunks;
        while (chunk) |c| {
            chunk = c.next;
            self.child.rawFree(@as([*]u8, @ptrCast(c))[0..c.len], .of(Chunk), @returnAddress());
        }
        self.* = undefined;
    }

    /// Releases everything and starts over in `buffer`, the one the arena
    /// was given (or an empty one): for a caller that reads items one at a
    /// time and is done with each before it asks for the next.
    pub fn reset(self: *Arena, buffer: []u8) void {
        const child = self.child;
        self.deinit();
        self.* = .{ .child = child, .chunk = buffer };
    }

    pub fn allocator(self: *Arena) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn bump(self: *Arena, len: usize, alignment: std.mem.Alignment) ?[*]u8 {
        const base = @intFromPtr(self.chunk.ptr);
        const start = alignment.forward(base + self.used) - base;
        if (start > self.chunk.len or len > self.chunk.len - start) return null;
        self.used = start + len;
        return self.chunk.ptr + start;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Arena = @ptrCast(@alignCast(ctx));
        if (self.bump(len, alignment)) |p| return p;
        const room = std.math.add(usize, len, @sizeOf(Chunk) + alignment.toByteUnits()) catch return null;
        const want = @max(self.next_len, room);
        const raw = self.child.rawAlloc(want, .of(Chunk), ra) orelse return null;
        const c: *Chunk = @ptrCast(@alignCast(raw));
        c.* = .{ .next = self.chunks, .len = want };
        self.chunks = c;
        self.chunk = raw[0..want];
        self.used = @sizeOf(Chunk);
        self.next_len = @min(self.next_len * 2, 1 << 16);
        return self.bump(len, alignment);
    }

    fn isLast(self: *Arena, memory: []u8) bool {
        return self.chunk.len != 0 and memory.ptr + memory.len == self.chunk.ptr + self.used;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        _ = alignment;
        _ = ra;
        const self: *Arena = @ptrCast(@alignCast(ctx));
        if (!self.isLast(memory)) return new_len <= memory.len;
        const start = @intFromPtr(memory.ptr) - @intFromPtr(self.chunk.ptr);
        if (new_len > self.chunk.len - start) return false;
        self.used = start + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        _ = alignment;
        _ = ra;
        const self: *Arena = @ptrCast(@alignCast(ctx));
        if (self.isLast(memory)) self.used -= memory.len;
    }
};

pub const Stream = struct {
    bytes: []const u8,
    offset: usize = 0,
    /// Bits already taken from the stream but not yet handed out, in the low
    /// `bits_left` bits. Non-zero only between two bit-sized reads.
    bits: u8 = 0,
    bits_left: u8 = 0,

    pub fn init(bytes: []const u8) Stream {
        return .{ .bytes = bytes };
    }

    // Positioning

    pub fn pos(self: *const Stream) usize {
        return self.offset;
    }

    pub fn size(self: *const Stream) usize {
        return self.bytes.len;
    }

    /// True when no further bit or byte can be read. Derived from the cursor, so
    /// it never needs a failed read to become true.
    pub fn isEof(self: *const Stream) bool {
        return self.offset == self.bytes.len and self.bits_left == 0;
    }

    /// Moves to an absolute position in this stream. `size()` is a valid target.
    pub fn seek(self: *Stream, position: usize) error{InvalidSeek}!void {
        if (position > self.bytes.len) return error.InvalidSeek;
        self.offset = position;
        self.alignToByte();
    }

    /// A second cursor over the same bytes, placed at `position`. Reading through
    /// it leaves this stream's cursor alone, which is how positioned (`pos:`)
    /// fields are read without save-and-restore.
    pub fn at(self: *const Stream, position: usize) error{InvalidSeek}!Stream {
        var cursor = Stream.init(self.bytes);
        try cursor.seek(position);
        return cursor;
    }

    /// Reserves the next `count` bytes and returns them as a stream of their own,
    /// with its own origin and limit. The parent advances by `count` whether or
    /// not the child is read to its end.
    pub fn substream(self: *Stream, count: usize) error{EndOfStream}!Stream {
        return Stream.init(try self.readBytes(count));
    }

    pub fn alignToByte(self: *Stream) void {
        self.bits = 0;
        self.bits_left = 0;
    }

    // Byte arrays

    /// Exactly `count` bytes, borrowed from the underlying buffer.
    pub inline fn readBytes(self: *Stream, count: usize) error{EndOfStream}![]const u8 {
        if (count > self.bytes.len - self.offset) return error.EndOfStream;
        const end = self.offset + count;
        const result = self.bytes[self.offset..end];
        self.offset = end;
        self.alignToByte();
        return result;
    }

    /// Exactly `n` bytes as an array: the storage of a run of fixed-size fields.
    pub inline fn take(self: *Stream, comptime n: usize) error{EndOfStream}!*const [n]u8 {
        return (try self.readBytes(n))[0..n];
    }

    /// Leaves `left` bits of `byte` pending, as a bit-sized read that stopped
    /// inside it would: the low bits when read most significant bit first, the
    /// high bits otherwise.
    pub fn pendBits(self: *Stream, byte: u8, comptime left: u4, comptime msb_first: bool) void {
        self.bits_left = left;
        self.bits = if (msb_first) byte & ((@as(u8, 1) << left) - 1) else byte >> (8 - left);
    }

    /// Everything up to the end of the stream.
    pub fn readBytesFull(self: *Stream) []const u8 {
        const result = self.bytes[self.offset..];
        self.offset = self.bytes.len;
        self.alignToByte();
        return result;
    }

    /// Bytes up to a terminator byte. Without a terminator in the remaining
    /// bytes, either fails (`eos_error`) or returns the rest of the stream.
    pub fn readBytesTerm(self: *Stream, term: u8, include: bool, consume: bool, eos_error: bool) error{EndOfStream}![]const u8 {
        const rest = self.bytes[self.offset..];
        const found = std.mem.findScalar(u8, rest, term) orelse {
            if (eos_error) return error.EndOfStream;
            return self.readBytesFull();
        };
        self.offset += if (consume or include) found + 1 else found;
        self.alignToByte();
        return rest[0 .. found + @intFromBool(include)];
    }

    /// Like `readBytesTerm` for a terminator of several bytes, matched only at
    /// whole multiples of its length (a UTF-16 NUL is `00 00` at an even offset).
    pub fn readBytesTermMulti(self: *Stream, term: []const u8, include: bool, consume: bool, eos_error: bool) error{EndOfStream}![]const u8 {
        const rest = self.bytes[self.offset..];
        const unit = term.len;
        var i: usize = 0;
        while (unit != 0 and rest.len - i >= unit) : (i += unit) {
            if (!std.mem.eql(u8, rest[i..][0..unit], term)) continue;
            self.offset += if (consume or include) i + unit else i;
            self.alignToByte();
            return rest[0 .. if (include) i + unit else i];
        }
        if (eos_error) return error.EndOfStream;
        return self.readBytesFull();
    }

    // Integers and floats

    inline fn readInt(self: *Stream, comptime T: type, comptime endian: std.builtin.Endian) error{EndOfStream}!T {
        const n = @divExact(@typeInfo(T).int.bits, 8);
        return load(T, (try self.readBytes(n))[0..n], endian);
    }

    pub inline fn readU1(self: *Stream) error{EndOfStream}!u8 {
        return (try self.readBytes(1))[0];
    }
    pub inline fn readS1(self: *Stream) error{EndOfStream}!i8 {
        return @bitCast((try self.readBytes(1))[0]);
    }
    pub inline fn readU2le(self: *Stream) error{EndOfStream}!u16 {
        return self.readInt(u16, .little);
    }
    pub inline fn readU2be(self: *Stream) error{EndOfStream}!u16 {
        return self.readInt(u16, .big);
    }
    pub inline fn readU4le(self: *Stream) error{EndOfStream}!u32 {
        return self.readInt(u32, .little);
    }
    pub inline fn readU4be(self: *Stream) error{EndOfStream}!u32 {
        return self.readInt(u32, .big);
    }
    pub inline fn readU8le(self: *Stream) error{EndOfStream}!u64 {
        return self.readInt(u64, .little);
    }
    pub inline fn readU8be(self: *Stream) error{EndOfStream}!u64 {
        return self.readInt(u64, .big);
    }
    pub inline fn readS2le(self: *Stream) error{EndOfStream}!i16 {
        return self.readInt(i16, .little);
    }
    pub inline fn readS2be(self: *Stream) error{EndOfStream}!i16 {
        return self.readInt(i16, .big);
    }
    pub inline fn readS4le(self: *Stream) error{EndOfStream}!i32 {
        return self.readInt(i32, .little);
    }
    pub inline fn readS4be(self: *Stream) error{EndOfStream}!i32 {
        return self.readInt(i32, .big);
    }
    pub inline fn readS8le(self: *Stream) error{EndOfStream}!i64 {
        return self.readInt(i64, .little);
    }
    pub inline fn readS8be(self: *Stream) error{EndOfStream}!i64 {
        return self.readInt(i64, .big);
    }
    pub inline fn readF4le(self: *Stream) error{EndOfStream}!f32 {
        return @bitCast(try self.readInt(u32, .little));
    }
    pub inline fn readF4be(self: *Stream) error{EndOfStream}!f32 {
        return @bitCast(try self.readInt(u32, .big));
    }
    pub inline fn readF8le(self: *Stream) error{EndOfStream}!f64 {
        return @bitCast(try self.readInt(u64, .little));
    }
    pub inline fn readF8be(self: *Stream) error{EndOfStream}!f64 {
        return @bitCast(try self.readInt(u64, .big));
    }

    /// An unsigned integer of `width` bytes, a width only the input knows.
    /// `allowed` has bit n set for every n the format accepts; any other size
    /// reads nothing and gives null.
    pub fn readSized(self: *Stream, comptime endian: std.builtin.Endian, width: i64, allowed: u16) error{EndOfStream}!?u64 {
        if (width < 0 or width > 8 or (@as(u16, 1) << @intCast(width)) & allowed == 0) return null;
        return try self.readUint(endian, @intCast(width));
    }

    /// An unsigned integer of `width` bytes (at most 8), for a field whose
    /// width the input decides: one read whatever the width turns out to be.
    pub fn readUint(self: *Stream, comptime endian: std.builtin.Endian, width: usize) error{EndOfStream}!u64 {
        const bytes = try self.readBytes(width);
        var value: u64 = 0;
        for (bytes, 0..) |b, i| {
            value = if (endian == .big) value << 8 | b else value | @as(u64, b) << @intCast(8 * i);
        }
        return value;
    }

    /// One byte at an absolute position, without moving the cursor.
    pub fn readU1At(self: *const Stream, position: usize) error{ EndOfStream, InvalidSeek }!u8 {
        var cursor = try self.at(position);
        return cursor.readU1();
    }

    // Bit-sized integers

    /// The whole bytes a bit read of `n` bits has to pull in, given the bits
    /// already pending. Fails before anything is consumed.
    fn bitBytes(self: *const Stream, n: u7) error{EndOfStream}![]const u8 {
        std.debug.assert(n <= 64);
        if (n <= self.bits_left) return self.bytes[self.offset..self.offset];
        const need = (@as(usize, n) - self.bits_left + 7) / 8;
        if (need > self.bytes.len - self.offset) return error.EndOfStream;
        return self.bytes[self.offset..][0..need];
    }

    /// `n` bits (at most 64), most significant bit first.
    pub fn readBitsIntBe(self: *Stream, n: u7) error{EndOfStream}!u64 {
        const fresh = try self.bitBytes(n);
        var acc: u128 = self.bits;
        for (fresh) |b| acc = acc << 8 | b;
        const have = self.bits_left + 8 * fresh.len;
        const left: u7 = @intCast(have - n);
        self.offset += fresh.len;
        self.bits_left = left;
        self.bits = @intCast(acc & ((@as(u128, 1) << left) - 1));
        return @intCast(acc >> left);
    }

    /// `n` bits (at most 64), least significant bit first.
    pub fn readBitsIntLe(self: *Stream, n: u7) error{EndOfStream}!u64 {
        const fresh = try self.bitBytes(n);
        var acc: u128 = self.bits;
        var shift: u7 = @intCast(self.bits_left);
        for (fresh) |b| {
            acc |= @as(u128, b) << shift;
            shift += 8;
        }
        const left: u7 = shift - n;
        self.offset += fresh.len;
        self.bits_left = left;
        self.bits = @intCast(acc >> n);
        return @intCast(acc & ((@as(u128, 1) << n) - 1));
    }
};

// Byte array post-processing

pub fn bytesStripRight(bytes: []const u8, pad: u8) []const u8 {
    return std.mem.trimEnd(u8, bytes, &.{pad});
}

pub fn bytesTerminate(bytes: []const u8, term: u8, include: bool) []const u8 {
    const found = std.mem.findScalar(u8, bytes, term) orelse return bytes;
    return bytes[0 .. found + @intFromBool(include)];
}

pub fn bytesTerminateMulti(bytes: []const u8, term: []const u8, include: bool) []const u8 {
    const unit = term.len;
    var i: usize = 0;
    while (unit != 0 and bytes.len - i >= unit) : (i += unit) {
        if (std.mem.eql(u8, bytes[i..][0..unit], term)) return bytes[0 .. if (include) i + unit else i];
    }
    return bytes;
}

pub fn processXorOne(arena: Allocator, data: []const u8, key: u8) error{OutOfMemory}![]const u8 {
    const out = try arena.alloc(u8, data.len);
    for (out, data) |*o, d| o.* = d ^ key;
    return out;
}

pub fn processXorMany(arena: Allocator, data: []const u8, key: []const u8) error{OutOfMemory}![]const u8 {
    if (key.len == 0) return data;
    const out = try arena.alloc(u8, data.len);
    for (out, data, 0..) |*o, d, i| o.* = d ^ key[i % key.len];
    return out;
}

/// Rotates every byte left by `amount` bits; a right rotation by `n` is a left
/// rotation by `8 - n`.
pub fn processRotateLeft(arena: Allocator, data: []const u8, amount: i64) error{OutOfMemory}![]const u8 {
    const out = try arena.alloc(u8, data.len);
    const by: u3 = @intCast(@mod(amount, 8));
    for (out, data) |*o, d| o.* = std.math.rotl(u8, d, by);
    return out;
}

pub fn processZlib(arena: Allocator, data: []const u8) error{ OutOfMemory, ProcessFailed }![]const u8 {
    var input: std.Io.Reader = .fixed(data);
    var decompress: std.compress.flate.Decompress = .init(&input, .zlib, &.{});
    var out: std.Io.Writer.Allocating = .init(arena);
    _ = decompress.reader.streamRemaining(&out.writer) catch |err| switch (err) {
        // The only way an allocating writer fails is by running out of memory.
        error.WriteFailed => return error.OutOfMemory,
        error.ReadFailed => return error.ProcessFailed,
    };
    return out.written();
}

// Strings. A Kaitai Struct string is text, held here as UTF-8.

/// Decodes `bytes` from `encoding` (a canonical Kaitai Struct encoding name).
/// UTF-8 and ASCII input is validated and returned as it is, without a copy;
/// other encodings are transcoded into the arena.
pub fn bytesToStr(arena: Allocator, bytes: []const u8, comptime encoding: []const u8) error{ OutOfMemory, InvalidEncoding }![]const u8 {
    const eq = std.ascii.eqlIgnoreCase;
    if (comptime eq(encoding, "UTF-8")) {
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidEncoding;
        return bytes;
    }
    if (comptime eq(encoding, "ASCII")) {
        for (bytes) |c| if (c >= 0x80) return error.InvalidEncoding;
        return bytes;
    }
    if (comptime (eq(encoding, "UTF-16LE") or eq(encoding, "UTF-16BE"))) {
        const endian: std.builtin.Endian = comptime if (eq(encoding, "UTF-16LE")) .little else .big;
        if (bytes.len % 2 != 0) return error.InvalidEncoding;
        const units = try arena.alloc(u16, bytes.len / 2);
        for (units, 0..) |*u, i| u.* = std.mem.readInt(u16, bytes[2 * i ..][0..2], endian);
        return std.unicode.utf16LeToUtf8Alloc(arena, units) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return error.InvalidEncoding,
        };
    }
    if (comptime (eq(encoding, "UTF-32LE") or eq(encoding, "UTF-32BE"))) {
        const endian: std.builtin.Endian = comptime if (eq(encoding, "UTF-32LE")) .little else .big;
        if (bytes.len % 4 != 0) return error.InvalidEncoding;
        var out: std.ArrayList(u8) = try .initCapacity(arena, bytes.len);
        var i: usize = 0;
        while (i < bytes.len) : (i += 4) {
            const cp = std.math.cast(u21, std.mem.readInt(u32, bytes[i..][0..4], endian)) orelse return error.InvalidEncoding;
            try appendCodepoint(arena, &out, cp);
        }
        return out.items;
    }
    if (comptime eq(encoding, "Shift_JIS")) return decodeShiftJis(arena, bytes);
    const table: *const [128]u16 = comptime blk: {
        if (eq(encoding, "ISO-8859-1")) break :blk &latin1_high;
        for (&encodings.single_byte) |*e| {
            if (eq(encoding, e.name)) break :blk &e.high;
        }
        @compileError("kaitai: unsupported string encoding '" ++ encoding ++ "'");
    };
    return decodeSingleByte(arena, bytes, table);
}

const encodings = @import("encodings.zig");

const latin1_high: [128]u16 = blk: {
    var t: [128]u16 = undefined;
    for (&t, 0..) |*e, i| e.* = 0x80 + i;
    break :blk t;
};

fn decodeShiftJis(arena: Allocator, bytes: []const u8) error{ OutOfMemory, InvalidEncoding }![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, bytes.len + bytes.len / 2);
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const c = bytes[i];
        const lead: usize = switch (c) {
            0x00...0x7f => {
                try out.append(arena, c);
                continue;
            },
            // Half-width katakana.
            0xa1...0xdf => {
                try appendCodepoint(arena, &out, 0xff61 + @as(u21, c - 0xa1));
                continue;
            },
            0x81...0x9f => c - 0x81,
            0xe0...0xfc => c - 0xe0 + 0x1f,
            else => return error.InvalidEncoding,
        };
        i += 1;
        if (i == bytes.len) return error.InvalidEncoding;
        const trail: usize = switch (bytes[i]) {
            0x40...0x7e => |t| t - 0x40,
            0x80...0xfc => |t| t - 0x80 + 0x3f,
            else => return error.InvalidEncoding,
        };
        const cp = encodings.shift_jis[lead * 188 + trail];
        if (cp == 0) return error.InvalidEncoding;
        try appendCodepoint(arena, &out, cp);
    }
    return out.items;
}

fn appendCodepoint(arena: Allocator, out: *std.ArrayList(u8), cp: u21) error{ OutOfMemory, InvalidEncoding }!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidEncoding;
    try out.appendSlice(arena, buf[0..n]);
}

/// A single-byte encoding whose low half is ASCII. A zero table entry marks a
/// byte the encoding leaves undefined.
fn decodeSingleByte(arena: Allocator, bytes: []const u8, high: *const [128]u16) error{ OutOfMemory, InvalidEncoding }![]const u8 {
    for (bytes) |c| {
        if (c >= 0x80) break;
    } else return bytes;
    var out: std.ArrayList(u8) = try .initCapacity(arena, bytes.len + bytes.len / 2);
    for (bytes) |c| {
        if (c < 0x80) {
            try out.append(arena, c);
        } else {
            const cp = high[c - 0x80];
            if (cp == 0) return error.InvalidEncoding;
            try appendCodepoint(arena, &out, cp);
        }
    }
    return out.items;
}

/// Encodes a string for `to_b`. Only the encodings whose byte form is the UTF-8
/// text itself are available.
pub fn strToBytes(s: []const u8, comptime encoding: []const u8) []const u8 {
    const eq = std.ascii.eqlIgnoreCase;
    if (comptime !(eq(encoding, "UTF-8") or eq(encoding, "ASCII")))
        @compileError("kaitai: to_b is unsupported for encoding '" ++ encoding ++ "'");
    return s;
}

/// Length in characters (Unicode code points), as `length` means in expressions.
pub fn strLength(s: []const u8) i64 {
    var n: i64 = 0;
    for (s) |c| n += @intFromBool(c & 0xc0 != 0x80);
    return n;
}

fn charOffset(s: []const u8, index: usize) ?usize {
    var seen: usize = 0;
    for (s, 0..) |c, i| {
        if (c & 0xc0 == 0x80) continue;
        if (seen == index) return i;
        seen += 1;
    }
    return if (seen == index) s.len else null;
}

/// Characters `[from, to)`, borrowed from `s`.
pub fn strSubstring(s: []const u8, from: i64, to: i64) error{IndexOutOfBounds}![]const u8 {
    if (from < 0 or to < from) return error.IndexOutOfBounds;
    const a = charOffset(s, @intCast(from)) orelse return error.IndexOutOfBounds;
    const b = charOffset(s, @intCast(to)) orelse return error.IndexOutOfBounds;
    return s[a..b];
}

pub fn strReverse(arena: Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    const out = try arena.alloc(u8, s.len);
    var end = s.len;
    var w: usize = 0;
    while (end > 0) {
        var start = end - 1;
        while (start > 0 and s[start] & 0xc0 == 0x80) start -= 1;
        @memcpy(out[w..][0 .. end - start], s[start..end]);
        w += end - start;
        end = start;
    }
    return out;
}

pub fn strConcat(arena: Allocator, a: []const u8, b: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.concat(arena, u8, &.{ a, b });
}

pub fn strToInt(s: []const u8, base: i64) error{InvalidNumber}!i64 {
    if (base < 2 or base > 36) return error.InvalidNumber;
    return std.fmt.parseInt(i64, s, @intCast(base)) catch error.InvalidNumber;
}

pub fn intToStr(arena: Allocator, value: anytype) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{d}", .{value});
}

// Expression arithmetic. Computed integers are `i64`; arithmetic wraps like the
// 64-bit integers of the other Kaitai Struct targets.

/// Any integer as the `i64` expressions compute in. A `u64` above the signed
/// range keeps its bit pattern.
pub fn int(value: anytype) i64 {
    return switch (@typeInfo(@TypeOf(value))) {
        .comptime_int => if (value > std.math.maxInt(i64)) @bitCast(@as(u64, value)) else value,
        .int => |info| if (info.signedness == .unsigned and info.bits >= 64) @bitCast(@as(u64, @truncate(value))) else value,
        else => @compileError("kaitai.int: not an integer: " ++ @typeName(@TypeOf(value))),
    };
}

/// A checked conversion to the integer type a format declares or a read needs.
pub fn cast(comptime T: type, value: anytype) error{IntegerOverflow}!T {
    return std.math.cast(T, value) orelse error.IntegerOverflow;
}

/// A byte count or stream position from an expression.
pub fn usizeOf(value: anytype) error{IntegerOverflow}!usize {
    return cast(usize, value);
}

/// Integer division rounding toward negative infinity, as in Kaitai Struct.
pub fn div(a: i64, b: i64) error{DivisionByZero}!i64 {
    if (b == 0) return error.DivisionByZero;
    if (b == -1) return 0 -% a;
    return @divFloor(a, b);
}

/// Remainder with the sign of a positive divisor: `-5 % 3 == 1`.
pub fn mod(a: i64, b: i64) error{DivisionByZero}!i64 {
    if (b <= 0) return error.DivisionByZero;
    return @mod(a, b);
}

pub fn fmod(a: f64, b: f64) f64 {
    return a - b * @floor(a / b);
}

pub fn shl(a: i64, n: i64) i64 {
    return std.math.shl(i64, a, n);
}

pub fn shr(a: i64, n: i64) i64 {
    if (n >= 64) return if (a < 0) -1 else 0;
    return std.math.shr(i64, a, n);
}

pub fn floatToInt(value: f64) error{IntegerOverflow}!i64 {
    if (!(value > -9.3e18 and value < 9.3e18)) return error.IntegerOverflow;
    return @intFromFloat(value);
}

// Sequences: repeated fields and byte arrays are slices.

fn Elem(comptime Slice: type) type {
    const child = @typeInfo(Slice).pointer.child;
    return switch (@typeInfo(child)) {
        .array => |array| array.child,
        else => child,
    };
}

pub fn at(slice: anytype, index: anytype) error{IndexOutOfBounds}!Elem(@TypeOf(slice)) {
    const i = std.math.cast(usize, index) orelse return error.IndexOutOfBounds;
    if (i >= slice.len) return error.IndexOutOfBounds;
    return slice[i];
}

/// Pointer to the item at `index`, for lists whose items are stored by value.
pub fn ptrAt(slice: anytype, index: anytype) error{IndexOutOfBounds}!*Elem(@TypeOf(slice)) {
    const i = std.math.cast(usize, index) orelse return error.IndexOutOfBounds;
    if (i >= slice.len) return error.IndexOutOfBounds;
    return &slice[i];
}

/// Pointer to the last item of a list whose items are stored by value.
pub fn lastPtr(slice: anytype) error{IndexOutOfBounds}!*Elem(@TypeOf(slice)) {
    if (slice.len == 0) return error.IndexOutOfBounds;
    return &slice[slice.len - 1];
}

pub fn first(slice: anytype) error{IndexOutOfBounds}!Elem(@TypeOf(slice)) {
    return at(slice, 0);
}

pub fn last(slice: anytype) error{IndexOutOfBounds}!Elem(@TypeOf(slice)) {
    if (slice.len == 0) return error.IndexOutOfBounds;
    return slice[slice.len - 1];
}

fn lessThan(a: anytype, b: @TypeOf(a)) bool {
    return switch (@typeInfo(@TypeOf(a))) {
        .pointer => std.mem.order(u8, a, b) == .lt,
        else => a < b,
    };
}

pub fn min(slice: anytype) error{IndexOutOfBounds}!Elem(@TypeOf(slice)) {
    var best = try first(slice);
    for (slice) |v| {
        if (lessThan(v, best)) best = v;
    }
    return best;
}

pub fn max(slice: anytype) error{IndexOutOfBounds}!Elem(@TypeOf(slice)) {
    var best = try first(slice);
    for (slice) |v| {
        if (lessThan(best, v)) best = v;
    }
    return best;
}

/// Position of the first `byte`, or -1.
pub fn bytesIndexOf(bytes: []const u8, byte: i64) i64 {
    const b = std.math.cast(u8, byte) orelse return -1;
    return if (std.mem.findScalar(u8, bytes, b)) |i| @intCast(i) else -1;
}

/// A list of a given length that was not read: the stream at its first item
/// that is still to come, and how many are. The generated `next<Name>` reads
/// one.
pub const Counted = struct {
    left: usize,
    io: Stream,
};

/// Storage for a repeated field: room for `count` items, capped by what the
/// stream could still hold so that a hostile count cannot reserve memory the
/// input never backs.
pub fn listCapacity(io: *const Stream, count: usize) usize {
    return @min(count, io.size() - io.pos());
}

// Storage for repeated fields that does not multiply with the item type: the
// allocation and growth below are compiled once, whatever a parser repeats.

noinline fn allocErased(arena: Allocator, count: usize, item_size: usize, alignment: std.mem.Alignment) error{OutOfMemory}![*]u8 {
    const bytes = std.math.mul(usize, count, item_size) catch return error.OutOfMemory;
    if (bytes == 0) return @ptrFromInt(alignment.toByteUnits());
    return arena.rawAlloc(bytes, alignment, @returnAddress()) orelse error.OutOfMemory;
}

noinline fn growErased(arena: Allocator, ptr: *[*]u8, capacity: *usize, item_size: usize, alignment: std.mem.Alignment) error{OutOfMemory}!void {
    const old = capacity.*;
    const new = old + old / 2 + 4;
    const old_mem = ptr.*[0 .. old * item_size];
    const new_bytes = std.math.mul(usize, new, item_size) catch return error.OutOfMemory;
    if (old != 0 and arena.rawResize(old_mem, alignment, new_bytes, @returnAddress())) {
        capacity.* = new;
        return;
    }
    const fresh = arena.rawAlloc(new_bytes, alignment, @returnAddress()) orelse return error.OutOfMemory;
    @memcpy(fresh[0..old_mem.len], old_mem);
    if (old != 0) arena.rawFree(old_mem, alignment, @returnAddress());
    ptr.* = fresh;
    capacity.* = new;
}

/// A repeated field being read when its length is not known in advance.
pub fn List(comptime T: type) type {
    return struct {
        items: []T = &.{},
        capacity: usize = 0,

        const Self = @This();
        pub const empty: Self = .{};

        pub fn initCapacity(arena: Allocator, capacity: usize) error{OutOfMemory}!Self {
            if (@sizeOf(T) == 0) return .{};
            const ptr: [*]T = @ptrCast(@alignCast(try allocErased(arena, capacity, @sizeOf(T), .of(T))));
            return .{ .items = ptr[0..0], .capacity = capacity };
        }

        pub fn append(self: *Self, arena: Allocator, item: T) error{OutOfMemory}!void {
            (try self.addOne(arena)).* = item;
        }

        /// Makes room for one more item and returns where it goes.
        pub fn addOne(self: *Self, arena: Allocator) error{OutOfMemory}!*T {
            if (@sizeOf(T) != 0 and self.items.len == self.capacity) {
                var ptr: [*]u8 = @ptrCast(self.items.ptr);
                try growErased(arena, &ptr, &self.capacity, @sizeOf(T), .of(T));
                self.items.ptr = @ptrCast(@alignCast(ptr));
            }
            self.items.len += 1;
            return &self.items[self.items.len - 1];
        }
    };
}

/// Storage for exactly `count` items that take at least `min_size` bytes of
/// input each. A count the rest of the stream cannot back is the end-of-stream
/// error the reads would run into, reported before anything is reserved.
/// `min_size` is zero when an item can be empty; the generator only says so
/// for a count that is small by its type.
pub fn allocItems(comptime T: type, arena: Allocator, io: *const Stream, count: usize, comptime min_size: usize) error{ EndOfStream, OutOfMemory }![]T {
    if (min_size != 0 and count > (io.size() - io.pos()) / min_size) return error.EndOfStream;
    const ptr: [*]T = @ptrCast(@alignCast(try allocErased(arena, count, @sizeOf(T), .of(T))));
    return ptr[0..count];
}

fn readWords(comptime U: type, comptime endian: std.builtin.Endian, arena: Allocator, io: *Stream, count: usize) error{ EndOfStream, OutOfMemory }![]U {
    const size = @sizeOf(U);
    if (count > (io.size() - io.pos()) / size) return error.EndOfStream;
    const ptr: [*]U = @ptrCast(@alignCast(try allocErased(arena, count, size, .of(U))));
    const out = ptr[0..count];
    @memcpy(std.mem.sliceAsBytes(out), io.readBytes(count * size) catch unreachable);
    if (size > 1 and endian != @import("builtin").cpu.arch.endian()) {
        for (out) |*v| v.* = @byteSwap(v.*);
    }
    return out;
}

/// `count` integers or floats in one go: one bounds check, one allocation.
pub fn readArray(comptime T: type, comptime endian: std.builtin.Endian, arena: Allocator, io: *Stream, count: usize) error{ EndOfStream, OutOfMemory }![]T {
    const U = @Int(.unsigned, @bitSizeOf(T));
    return @ptrCast(try readWords(U, endian, arena, io, count));
}

/// `count` integers or floats as a list that is the input itself when the
/// input already holds them the way this machine does, and a decoded copy
/// otherwise. Either way the items may be unaligned.
pub fn readInts(comptime T: type, comptime endian: std.builtin.Endian, arena: Allocator, io: *Stream, count: usize) error{ EndOfStream, OutOfMemory }![]align(1) const T {
    const size = @sizeOf(T);
    if (size > 1 and endian != @import("builtin").cpu.arch.endian()) return readArray(T, endian, arena, io, count);
    if (count > (io.size() - io.pos()) / size) return error.EndOfStream;
    return std.mem.bytesAsSlice(T, io.readBytes(count * size) catch unreachable);
}

// Fixed-layout runs: consecutive fields of known size are taken from the
// stream with one bounds check and picked out of the array.

/// The integer that `bytes` spell. For 1, 2, 4 and 8 bytes this is one
/// unaligned load: `std.mem.readInt` goes through an array-to-integer
/// `@bitCast`, which stays a loop over the bytes unless the optimiser unrolls
/// it, and ReleaseSmall does not.
pub inline fn load(comptime T: type, bytes: *const [@divExact(@bitSizeOf(T), 8)]u8, comptime endian: std.builtin.Endian) T {
    if (@sizeOf(T) * 8 != @bitSizeOf(T)) return std.mem.readInt(T, bytes, endian);
    const value = @as(*align(1) const T, @ptrCast(bytes)).*;
    return if (endian == @import("builtin").cpu.arch.endian()) value else @byteSwap(value);
}

/// Bits `[shift, shift + width)` counted from the least significant end of the
/// big-endian integer that `bytes` spell: a bit field read most significant
/// bit first.
pub inline fn bitsBe(comptime n: usize, bytes: *const [n]u8, comptime shift: comptime_int, comptime width: comptime_int) u64 {
    const U = @Int(.unsigned, 8 * n);
    return @as(u64, load(U, bytes, .big) >> shift) & bitMask(width);
}

/// The same for a bit field read least significant bit first.
pub inline fn bitsLe(comptime n: usize, bytes: *const [n]u8, comptime shift: comptime_int, comptime width: comptime_int) u64 {
    const U = @Int(.unsigned, 8 * n);
    return @as(u64, load(U, bytes, .little) >> shift) & bitMask(width);
}

fn bitMask(comptime width: comptime_int) u64 {
    return if (width >= 64) std.math.maxInt(u64) else (@as(u64, 1) << width) - 1;
}

// Handing a parsed value to the application.

/// `src` as a `T`, field by field. A struct takes the fields of `src` that
/// have its field names and keeps its defaults for the rest; a field `src`
/// has and `T` lacks is dropped. Along the way an integer widens, becomes a
/// `bool` (non-zero) or an enum of the same value, an absent optional leaves
/// the default, and a struct with a field named `value` stands for that
/// value, which is how a wrapper such as a length-prefixed string unwraps.
/// Nothing is copied or checked at run time: slices still point where they
/// did, and a conversion that could lose something does not compile.
pub fn into(comptime T: type, src: anytype) T {
    const S = @TypeOf(src);
    if (S == T) return src;
    const s = @typeInfo(S);
    switch (@typeInfo(T)) {
        .optional => |o| return if (s == .optional) (if (src) |v| into(o.child, v) else null) else into(o.child, src),
        .bool => if (s == .int) return src != 0,
        .int => |ti| if (s == .int and ti.signedness == s.int.signedness and ti.bits >= s.int.bits) return src,
        .@"enum" => |e| switch (s) {
            .int => return @enumFromInt(into(e.tag_type, src)),
            .@"enum" => return @enumFromInt(into(e.tag_type, @intFromEnum(src))),
            else => {},
        },
        .@"struct" => |st| if (s == .@"struct") {
            var out: T = undefined;
            inline for (st.field_names, st.field_types, st.field_attrs) |name, F, attrs| {
                const have = @hasField(S, name);
                const absent = have and @typeInfo(@FieldType(S, name)) == .optional and @typeInfo(F) != .optional;
                if (have and !absent) {
                    @field(out, name) = into(F, @field(src, name));
                } else {
                    const default = attrs.defaultValue(F) orelse @compileError(@typeName(S) ++ " has nothing for " ++ @typeName(T) ++ "." ++ name);
                    @field(out, name) = if (absent) (if (@field(src, name)) |v| into(F, v) else default) else default;
                }
            }
            return out;
        },
        else => {},
    }
    if (s == .@"struct" and @hasField(S, "value")) return into(T, src.value);
    @compileError("no conversion from " ++ @typeName(S) ++ " to " ++ @typeName(T));
}

/// Sets the fields of `dst` that `src` has by the same name, each converted
/// as `into` converts it.
pub fn update(dst: anytype, src: anytype) void {
    const D = @TypeOf(dst.*);
    inline for (@typeInfo(@TypeOf(src)).@"struct".field_names) |name| {
        if (@hasField(D, name)) @field(dst, name) = into(@FieldType(D, name), @field(src, name));
    }
}

/// `err` as a member of `Set`, or null when it is not one. Lets a caller
/// pass on the errors a description names (`-error`) and fold the rest.
pub fn errorIn(comptime Set: type, err: anyerror) ?Set {
    inline for (@typeInfo(Set).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return @field(anyerror, name);
    }
    return null;
}
