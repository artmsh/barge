// This is a generated file! Please edit source .ksy file and use kaitai-struct-compiler to rebuild

const std = @import("std");
const kaitai = @import("kaitai");

pub const Nfs4Xdr = struct {
    /// The errors this type's `-error` keys name, its own and those of what it reads.
    pub const Named = error{};

    pub const AuthFlavor = enum(u32) {
        none = 0,
        sys = 1,
        gss = 6,
        _,
    };

    pub const AuthSys = struct {
        /// The errors this type's `-error` keys name, its own and those of what it reads.
        pub const Named = error{};

        machine: Nfs4Xdr.Opaque = undefined,
        uid: u32 = undefined,
        gid: u32 = undefined,
        gids: u32 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.AuthSys.Named)!Nfs4Xdr.AuthSys {
            var _self: Nfs4Xdr.AuthSys = undefined;
            try Nfs4Xdr.AuthSys.readInto(&_self, arena, io, parent, root);
            return _self;
        }

        pub fn readInto(self: *Nfs4Xdr.AuthSys, arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.AuthSys.Named)!void {
            _ = parent;
            _ = kaitai.load(u32, try io.take(4), .big);
            try Nfs4Xdr.Opaque.readInto(&self.machine, arena, io, self, root);
            {
                const _b = try io.take(12);
                self.uid = kaitai.load(u32, _b[0..][0..4], .big);
                self.gid = kaitai.load(u32, _b[4..][0..4], .big);
                self.gids = kaitai.load(u32, _b[8..][0..4], .big);
            }
        }
    };

    pub const BindConnArgs = struct {
        /// The errors this type's `-error` keys name, its own and those of what it reads.
        pub const Named = error{};

        sessionid: []const u8 = undefined,
        dir: u32 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.BindConnArgs.Named)!Nfs4Xdr.BindConnArgs {
            var _self: Nfs4Xdr.BindConnArgs = undefined;
            try Nfs4Xdr.BindConnArgs.readInto(&_self, arena, io, parent, root);
            return _self;
        }

        pub fn readInto(self: *Nfs4Xdr.BindConnArgs, arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.BindConnArgs.Named)!void {
            _ = parent;
            _ = root;
            _ = arena;
            {
                const _b = try io.take(24);
                self.sessionid = _b[0..][0..16];
                self.dir = kaitai.load(u32, _b[16..][0..4], .big);
            }
        }
    };

    pub const CallbackSecParms = struct {
        /// The errors this type's `-error` keys name, its own and those of what it reads.
        pub const Named = error{};

        flavor: Nfs4Xdr.AuthFlavor = undefined,
        sys: ?Nfs4Xdr.AuthSys = null,
        _unnamed4: ?Nfs4Xdr.Opaque = null,
        _unnamed5: ?Nfs4Xdr.Opaque = null,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.CallbackSecParms.Named)!Nfs4Xdr.CallbackSecParms {
            var _self: Nfs4Xdr.CallbackSecParms = undefined;
            try Nfs4Xdr.CallbackSecParms.readInto(&_self, arena, io, parent, root);
            return _self;
        }

        pub fn readInto(self: *Nfs4Xdr.CallbackSecParms, arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.CallbackSecParms.Named)!void {
            _ = parent;
            self.sys = null;
            self._unnamed4 = null;
            self._unnamed5 = null;
            self.flavor = @as(Nfs4Xdr.AuthFlavor, @fromBackingInt(@intCast(kaitai.load(u32, try io.take(4), .big))));
            if (!((self.flavor == Nfs4Xdr.AuthFlavor.none) or (self.flavor == Nfs4Xdr.AuthFlavor.sys) or (self.flavor == Nfs4Xdr.AuthFlavor.gss))) return error.ValidationNotAnyOf;
            if ((self.flavor == Nfs4Xdr.AuthFlavor.sys)) {
                self.sys = @as(Nfs4Xdr.AuthSys, undefined);
                try Nfs4Xdr.AuthSys.readInto(&self.sys.?, arena, io, self, root);
            }
            if ((self.flavor == Nfs4Xdr.AuthFlavor.sys)) {
                _ = try io.readBytes(try kaitai.usizeOf((kaitai.int((if (self.sys) |*_p| _p else return error.NullValue).gids) *% 4)));
            }
            if ((self.flavor == Nfs4Xdr.AuthFlavor.gss)) {
                _ = kaitai.load(u32, try io.take(4), .big);
            }
            if ((self.flavor == Nfs4Xdr.AuthFlavor.gss)) {
                self._unnamed4 = @as(Nfs4Xdr.Opaque, undefined);
                try Nfs4Xdr.Opaque.readInto(&self._unnamed4.?, arena, io, self, root);
            }
            if ((self.flavor == Nfs4Xdr.AuthFlavor.gss)) {
                self._unnamed5 = @as(Nfs4Xdr.Opaque, undefined);
                try Nfs4Xdr.Opaque.readInto(&self._unnamed5.?, arena, io, self, root);
            }
        }
    };

    pub const ChannelAttrs = struct {
        /// The errors this type's `-error` keys name, its own and those of what it reads.
        pub const Named = error{};

        headerpadsize: u32 = undefined,
        maxrequestsize: u32 = undefined,
        maxresponsesize: u32 = undefined,
        maxresponsesize_cached: u32 = undefined,
        maxoperations: u32 = undefined,
        maxrequests: u32 = undefined,
        num_rdma_ird: u32 = undefined,
        rdma_ird: ?u32 = null,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*Nfs4Xdr.CreateSessionArgs, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.ChannelAttrs.Named)!Nfs4Xdr.ChannelAttrs {
            var _self: Nfs4Xdr.ChannelAttrs = undefined;
            try Nfs4Xdr.ChannelAttrs.readInto(&_self, arena, io, parent, root);
            return _self;
        }

        pub fn readInto(self: *Nfs4Xdr.ChannelAttrs, arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*Nfs4Xdr.CreateSessionArgs, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.ChannelAttrs.Named)!void {
            _ = parent;
            _ = root;
            _ = arena;
            self.rdma_ird = null;
            {
                const _b = try io.take(28);
                self.headerpadsize = kaitai.load(u32, _b[0..][0..4], .big);
                self.maxrequestsize = kaitai.load(u32, _b[4..][0..4], .big);
                self.maxresponsesize = kaitai.load(u32, _b[8..][0..4], .big);
                self.maxresponsesize_cached = kaitai.load(u32, _b[12..][0..4], .big);
                self.maxoperations = kaitai.load(u32, _b[16..][0..4], .big);
                self.maxrequests = kaitai.load(u32, _b[20..][0..4], .big);
                self.num_rdma_ird = kaitai.load(u32, _b[24..][0..4], .big);
                if (!(self.num_rdma_ird <= 1)) return error.ValidationGreaterThan;
            }
            if ((self.num_rdma_ird == 1)) {
                self.rdma_ird = kaitai.load(u32, try io.take(4), .big);
            }
        }
    };

    pub const CompoundHeader = struct {
        /// The errors this type's `-error` keys name, its own and those of what it reads.
        pub const Named = error{};

        tag: Nfs4Xdr.Opaque = undefined,
        minorversion: u32 = undefined,
        nops: u32 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.CompoundHeader.Named)!Nfs4Xdr.CompoundHeader {
            var _self: Nfs4Xdr.CompoundHeader = undefined;
            try Nfs4Xdr.CompoundHeader.readInto(&_self, arena, io, parent, root);
            return _self;
        }

        pub fn readInto(self: *Nfs4Xdr.CompoundHeader, arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.CompoundHeader.Named)!void {
            _ = parent;
            try Nfs4Xdr.Opaque.readInto(&self.tag, arena, io, self, root);
            {
                const _b = try io.take(8);
                self.minorversion = kaitai.load(u32, _b[0..][0..4], .big);
                self.nops = kaitai.load(u32, _b[4..][0..4], .big);
            }
        }
    };

    pub const CreateSessionArgs = struct {
        /// The errors this type's `-error` keys name, its own and those of what it reads.
        pub const Named = error{};

        clientid: u64 = undefined,
        seq: u32 = undefined,
        flags: u32 = undefined,
        fore: Nfs4Xdr.ChannelAttrs = undefined,
        back: Nfs4Xdr.ChannelAttrs = undefined,
        cb_program: u32 = undefined,
        num_sec_parms: u32 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.CreateSessionArgs.Named)!Nfs4Xdr.CreateSessionArgs {
            var _self: Nfs4Xdr.CreateSessionArgs = undefined;
            try Nfs4Xdr.CreateSessionArgs.readInto(&_self, arena, io, parent, root);
            return _self;
        }

        pub fn readInto(self: *Nfs4Xdr.CreateSessionArgs, arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.CreateSessionArgs.Named)!void {
            _ = parent;
            {
                const _b = try io.take(16);
                self.clientid = kaitai.load(u64, _b[0..][0..8], .big);
                self.seq = kaitai.load(u32, _b[8..][0..4], .big);
                self.flags = kaitai.load(u32, _b[12..][0..4], .big);
            }
            try Nfs4Xdr.ChannelAttrs.readInto(&self.fore, arena, io, self, root);
            try Nfs4Xdr.ChannelAttrs.readInto(&self.back, arena, io, self, root);
            {
                const _b = try io.take(8);
                self.cb_program = kaitai.load(u32, _b[0..][0..4], .big);
                self.num_sec_parms = kaitai.load(u32, _b[4..][0..4], .big);
            }
        }
    };

    pub const ExchangeIdArgs = struct {
        /// The errors this type's `-error` keys name, its own and those of what it reads.
        pub const Named = error{};

        verifier: []const u8 = undefined,
        ownerid: Nfs4Xdr.Opaque = undefined,
        flags: u32 = undefined,
        state_protect: u32 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.ExchangeIdArgs.Named)!Nfs4Xdr.ExchangeIdArgs {
            var _self: Nfs4Xdr.ExchangeIdArgs = undefined;
            try Nfs4Xdr.ExchangeIdArgs.readInto(&_self, arena, io, parent, root);
            return _self;
        }

        pub fn readInto(self: *Nfs4Xdr.ExchangeIdArgs, arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.ExchangeIdArgs.Named)!void {
            _ = parent;
            self.verifier = try io.readBytes(8);
            try Nfs4Xdr.Opaque.readInto(&self.ownerid, arena, io, self, root);
            {
                const _b = try io.take(8);
                self.flags = kaitai.load(u32, _b[0..][0..4], .big);
                self.state_protect = kaitai.load(u32, _b[4..][0..4], .big);
            }
        }
    };

    pub const ImplId = struct {
        /// The errors this type's `-error` keys name, its own and those of what it reads.
        pub const Named = error{};

        num_impl_ids: u32 = undefined,
        domain: ?Nfs4Xdr.Opaque = null,
        name: ?Nfs4Xdr.Opaque = null,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.ImplId.Named)!Nfs4Xdr.ImplId {
            var _self: Nfs4Xdr.ImplId = undefined;
            try Nfs4Xdr.ImplId.readInto(&_self, arena, io, parent, root);
            return _self;
        }

        pub fn readInto(self: *Nfs4Xdr.ImplId, arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.ImplId.Named)!void {
            _ = parent;
            self.domain = null;
            self.name = null;
            self.num_impl_ids = kaitai.load(u32, try io.take(4), .big);
            if (!(self.num_impl_ids <= 1)) return error.ValidationGreaterThan;
            if ((self.num_impl_ids == 1)) {
                self.domain = @as(Nfs4Xdr.Opaque, undefined);
                try Nfs4Xdr.Opaque.readInto(&self.domain.?, arena, io, self, root);
            }
            if ((self.num_impl_ids == 1)) {
                self.name = @as(Nfs4Xdr.Opaque, undefined);
                try Nfs4Xdr.Opaque.readInto(&self.name.?, arena, io, self, root);
            }
            if ((self.num_impl_ids == 1)) {
                _ = try io.readBytes(12);
            }
        }
    };

    pub const Opaque = struct {
        /// The errors this type's `-error` keys name, its own and those of what it reads.
        pub const Named = error{};

        len: u32 = undefined,
        value: []const u8 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.Opaque.Named)!Nfs4Xdr.Opaque {
            var _self: Nfs4Xdr.Opaque = undefined;
            try Nfs4Xdr.Opaque.readInto(&_self, arena, io, parent, root);
            return _self;
        }

        pub fn readInto(self: *Nfs4Xdr.Opaque, arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.Opaque.Named)!void {
            _ = parent;
            _ = root;
            _ = arena;
            self.len = kaitai.load(u32, try io.take(4), .big);
            self.value = try io.readBytes(try kaitai.usizeOf(self.len));
            _ = try io.readBytes(try kaitai.usizeOf(@mod((4 -% @mod(kaitai.int(self.len), 4)), 4)));
        }
    };

    pub const RpcCall = struct {
        /// The errors this type's `-error` keys name, its own and those of what it reads.
        pub const Named = error{ BadCall, RpcVersion };

        pub const CredVariant = union(enum) {
            auth_sys: Nfs4Xdr.AuthSys,
            bytes: []const u8,
        };

        xid: u32 = undefined,
        msg_type: u32 = undefined,
        rpc_version: u32 = undefined,
        prog: u32 = undefined,
        vers: u32 = undefined,
        proc: u32 = undefined,
        flavor: Nfs4Xdr.AuthFlavor = undefined,
        len_cred: u32 = undefined,
        cred: Nfs4Xdr.RpcCall.CredVariant = undefined,
        verf: Nfs4Xdr.Opaque = undefined,
        args: []const u8 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.RpcCall.Named)!Nfs4Xdr.RpcCall {
            var _self: Nfs4Xdr.RpcCall = undefined;
            try Nfs4Xdr.RpcCall.readInto(&_self, arena, io, parent, root);
            return _self;
        }

        pub fn readInto(self: *Nfs4Xdr.RpcCall, arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.RpcCall.Named)!void {
            _ = parent;
            {
                const _b = try io.take(8);
                self.xid = kaitai.load(u32, _b[0..][0..4], .big);
                self.msg_type = kaitai.load(u32, _b[4..][0..4], .big);
                if (!(self.msg_type == 0)) return error.BadCall;
            }
            self.rpc_version = kaitai.load(u32, try io.take(4), .big);
            if (!(self.rpc_version == 2)) return error.RpcVersion;
            {
                const _b = try io.take(20);
                self.prog = kaitai.load(u32, _b[0..][0..4], .big);
                self.vers = kaitai.load(u32, _b[4..][0..4], .big);
                self.proc = kaitai.load(u32, _b[8..][0..4], .big);
                self.flavor = @as(Nfs4Xdr.AuthFlavor, @fromBackingInt(@intCast(kaitai.load(u32, _b[12..][0..4], .big))));
                self.len_cred = kaitai.load(u32, _b[16..][0..4], .big);
            }
            {
                const _on = self.flavor;
                const _raw_cred = try io.readBytes(try kaitai.usizeOf(self.len_cred));
                if ((_on == Nfs4Xdr.AuthFlavor.sys)) {
                    var _io_cred = kaitai.Stream.init(_raw_cred);
                    self.cred = .{ .auth_sys = undefined };
                    try Nfs4Xdr.AuthSys.readInto(&self.cred.auth_sys, arena, &_io_cred, self, root);
                } else {
                    self.cred = .{ .bytes = _raw_cred };
                }
            }
            _ = try io.readBytes(try kaitai.usizeOf(@mod((4 -% @mod(kaitai.int(self.len_cred), 4)), 4)));
            _ = kaitai.load(u32, try io.take(4), .big);
            try Nfs4Xdr.Opaque.readInto(&self.verf, arena, io, self, root);
            self.args = io.readBytesFull();
        }
    };

    pub const SequenceArgs = struct {
        /// The errors this type's `-error` keys name, its own and those of what it reads.
        pub const Named = error{};

        sessionid: []const u8 = undefined,
        sequenceid: u32 = undefined,
        slotid: u32 = undefined,
        highest: u32 = undefined,
        cachethis: u32 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.SequenceArgs.Named)!Nfs4Xdr.SequenceArgs {
            var _self: Nfs4Xdr.SequenceArgs = undefined;
            try Nfs4Xdr.SequenceArgs.readInto(&_self, arena, io, parent, root);
            return _self;
        }

        pub fn readInto(self: *Nfs4Xdr.SequenceArgs, arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.SequenceArgs.Named)!void {
            _ = parent;
            _ = root;
            _ = arena;
            {
                const _b = try io.take(32);
                self.sessionid = _b[0..][0..16];
                self.sequenceid = kaitai.load(u32, _b[16..][0..4], .big);
                self.slotid = kaitai.load(u32, _b[20..][0..4], .big);
                self.highest = kaitai.load(u32, _b[24..][0..4], .big);
                self.cachethis = kaitai.load(u32, _b[28..][0..4], .big);
            }
        }
    };

    pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.Named)!*Nfs4Xdr {
        const self = try arena.create(Nfs4Xdr);
        try Nfs4Xdr.readInto(self, arena, io, parent, root);
        return self;
    }

    pub fn readInto(self: *Nfs4Xdr, arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) (kaitai.Error || Nfs4Xdr.Named)!void {
        _ = io;
        _ = parent;
        _ = root;
        _ = arena;
        self.* = .{};
    }
};
