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
    pub fn readBytes(self: *Stream, count: usize) error{EndOfStream}![]const u8 {
        if (count > self.bytes.len - self.offset) return error.EndOfStream;
        const end = self.offset + count;
        const result = self.bytes[self.offset..end];
        self.offset = end;
        self.alignToByte();
        return result;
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

    fn readInt(self: *Stream, comptime T: type, comptime endian: std.builtin.Endian) error{EndOfStream}!T {
        const n = @divExact(@typeInfo(T).int.bits, 8);
        return std.mem.readInt(T, (try self.readBytes(n))[0..n], endian);
    }

    pub fn readU1(self: *Stream) error{EndOfStream}!u8 {
        return (try self.readBytes(1))[0];
    }
    pub fn readS1(self: *Stream) error{EndOfStream}!i8 {
        return @bitCast((try self.readBytes(1))[0]);
    }
    pub fn readU2le(self: *Stream) error{EndOfStream}!u16 {
        return self.readInt(u16, .little);
    }
    pub fn readU2be(self: *Stream) error{EndOfStream}!u16 {
        return self.readInt(u16, .big);
    }
    pub fn readU4le(self: *Stream) error{EndOfStream}!u32 {
        return self.readInt(u32, .little);
    }
    pub fn readU4be(self: *Stream) error{EndOfStream}!u32 {
        return self.readInt(u32, .big);
    }
    pub fn readU8le(self: *Stream) error{EndOfStream}!u64 {
        return self.readInt(u64, .little);
    }
    pub fn readU8be(self: *Stream) error{EndOfStream}!u64 {
        return self.readInt(u64, .big);
    }
    pub fn readS2le(self: *Stream) error{EndOfStream}!i16 {
        return self.readInt(i16, .little);
    }
    pub fn readS2be(self: *Stream) error{EndOfStream}!i16 {
        return self.readInt(i16, .big);
    }
    pub fn readS4le(self: *Stream) error{EndOfStream}!i32 {
        return self.readInt(i32, .little);
    }
    pub fn readS4be(self: *Stream) error{EndOfStream}!i32 {
        return self.readInt(i32, .big);
    }
    pub fn readS8le(self: *Stream) error{EndOfStream}!i64 {
        return self.readInt(i64, .little);
    }
    pub fn readS8be(self: *Stream) error{EndOfStream}!i64 {
        return self.readInt(i64, .big);
    }
    pub fn readF4le(self: *Stream) error{EndOfStream}!f32 {
        return @bitCast(try self.readInt(u32, .little));
    }
    pub fn readF4be(self: *Stream) error{EndOfStream}!f32 {
        return @bitCast(try self.readInt(u32, .big));
    }
    pub fn readF8le(self: *Stream) error{EndOfStream}!f64 {
        return @bitCast(try self.readInt(u64, .little));
    }
    pub fn readF8be(self: *Stream) error{EndOfStream}!f64 {
        return @bitCast(try self.readInt(u64, .big));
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

/// Storage for a repeated field: room for `count` items, capped by what the
/// stream could still hold so that a hostile count cannot reserve memory the
/// input never backs.
pub fn listCapacity(io: *const Stream, count: usize) usize {
    return @min(count, io.size() - io.pos());
}
