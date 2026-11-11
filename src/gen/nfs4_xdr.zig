// This is a generated file! Please edit source .ksy file and use kaitai-struct-compiler to rebuild

const std = @import("std");
const kaitai = @import("kaitai");

/// The XDR structures barge decodes before it can route a request: the RPC
/// call header with its AUTH_SYS credential, the COMPOUND header, and the
/// arguments of the operations that set up and use a session.
///
/// This file is a library of types. A COMPOUND is decoded one operation at
/// a time, because an operation that fails ends the compound and what
/// follows it is never looked at, so each type is read on its own from the
/// position the previous one left.
///
/// Limits the protocol puts on a field are `valid` keys, each of a
/// different kind, so that the caller can tell them apart by the error.
pub const Nfs4Xdr = struct {
    pub const AuthFlavor = enum(u32) {
        none = 0,
        sys = 1,
        _,
    };

    /// RFC 5531 appendix A. The group list itself is not read, only its length.
    pub const AuthSys = struct {
        stamp: u32 = undefined,
        machine: Nfs4Xdr.Opaque = undefined,
        uid: u32 = undefined,
        gid: u32 = undefined,
        num_gids: u32 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*Nfs4Xdr.RpcCall, root: ?*Nfs4Xdr) kaitai.Error!Nfs4Xdr.AuthSys {
            _ = parent;
            var _self: Nfs4Xdr.AuthSys = .{};
            const self = &_self;
            self.stamp = try io.readU4be();
            self.machine = try Nfs4Xdr.Opaque.read(arena, io, self, root);
            self.uid = try io.readU4be();
            self.gid = try io.readU4be();
            self.num_gids = try io.readU4be();
            return _self;
        }
    };

    /// BIND_CONN_TO_SESSION4args (section 18.34).
    pub const BindConnArgs = struct {
        sessionid: []const u8 = undefined,
        dir: u32 = undefined,
        use_conn_in_rdma_mode: u32 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) kaitai.Error!Nfs4Xdr.BindConnArgs {
            _ = parent;
            _ = root;
            _ = arena;
            var _self: Nfs4Xdr.BindConnArgs = .{};
            const self = &_self;
            self.sessionid = try io.readBytes(16);
            self.dir = try io.readU4be();
            self.use_conn_in_rdma_mode = try io.readU4be();
            return _self;
        }
    };

    /// authsys_parms in line, group list included.
    pub const CallbackAuthSys = struct {
        stamp: u32 = undefined,
        machine: Nfs4Xdr.Opaque = undefined,
        uid: u32 = undefined,
        gid: u32 = undefined,
        num_gids: u32 = undefined,
        gids: []u32 = &.{},

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*Nfs4Xdr.CallbackSecParms, root: ?*Nfs4Xdr) kaitai.Error!Nfs4Xdr.CallbackAuthSys {
            _ = parent;
            var _self: Nfs4Xdr.CallbackAuthSys = .{};
            const self = &_self;
            self.stamp = try io.readU4be();
            self.machine = try Nfs4Xdr.Opaque.read(arena, io, self, root);
            self.uid = try io.readU4be();
            self.gid = try io.readU4be();
            self.num_gids = try io.readU4be();
            {
                const _n = try kaitai.usizeOf(self.num_gids);
                var _list = try std.ArrayList(u32).initCapacity(arena, kaitai.listCapacity(io, _n));
                self.gids = _list.items;
                var _i: usize = 0;
                while (_i < _n) : (_i += 1) {
                    try _list.append(arena, try io.readU4be());
                    self.gids = _list.items;
                }
            }
            return _self;
        }
    };

    /// callback_sec_parms4, for the flavors barge accepts.
    pub const CallbackSecParms = struct {
        flavor: Nfs4Xdr.AuthFlavor = undefined,
        sys: ?Nfs4Xdr.CallbackAuthSys = null,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*Nfs4Xdr.CreateSessionArgs, root: ?*Nfs4Xdr) kaitai.Error!Nfs4Xdr.CallbackSecParms {
            _ = parent;
            var _self: Nfs4Xdr.CallbackSecParms = .{};
            const self = &_self;
            self.flavor = @as(Nfs4Xdr.AuthFlavor, @enumFromInt(try io.readU4be()));
            if (!((self.flavor == Nfs4Xdr.AuthFlavor.none) or (self.flavor == Nfs4Xdr.AuthFlavor.sys))) return error.ValidationNotAnyOf;
            if ((self.flavor == Nfs4Xdr.AuthFlavor.sys)) {
                self.sys = try Nfs4Xdr.CallbackAuthSys.read(arena, io, self, root);
            }
            return _self;
        }
    };

    /// channel_attrs4 (section 18.36).
    pub const ChannelAttrs = struct {
        headerpadsize: u32 = undefined,
        maxrequestsize: u32 = undefined,
        maxresponsesize: u32 = undefined,
        maxresponsesize_cached: u32 = undefined,
        maxoperations: u32 = undefined,
        maxrequests: u32 = undefined,
        num_rdma_ird: u32 = undefined,
        rdma_ird: []u32 = &.{},

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*Nfs4Xdr.CreateSessionArgs, root: ?*Nfs4Xdr) kaitai.Error!Nfs4Xdr.ChannelAttrs {
            _ = parent;
            _ = root;
            var _self: Nfs4Xdr.ChannelAttrs = .{};
            const self = &_self;
            self.headerpadsize = try io.readU4be();
            self.maxrequestsize = try io.readU4be();
            self.maxresponsesize = try io.readU4be();
            self.maxresponsesize_cached = try io.readU4be();
            self.maxoperations = try io.readU4be();
            self.maxrequests = try io.readU4be();
            self.num_rdma_ird = try io.readU4be();
            if (!(self.num_rdma_ird <= 1)) return error.ValidationGreaterThan;
            {
                const _n = try kaitai.usizeOf(self.num_rdma_ird);
                var _list = try std.ArrayList(u32).initCapacity(arena, kaitai.listCapacity(io, _n));
                self.rdma_ird = _list.items;
                var _i: usize = 0;
                while (_i < _n) : (_i += 1) {
                    try _list.append(arena, try io.readU4be());
                    self.rdma_ird = _list.items;
                }
            }
            return _self;
        }
    };

    /// COMPOUND4args up to the first operation.
    pub const CompoundHeader = struct {
        tag: Nfs4Xdr.Opaque = undefined,
        minorversion: u32 = undefined,
        num_ops: u32 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) kaitai.Error!Nfs4Xdr.CompoundHeader {
            _ = parent;
            var _self: Nfs4Xdr.CompoundHeader = .{};
            const self = &_self;
            self.tag = try Nfs4Xdr.Opaque.read(arena, io, self, root);
            self.minorversion = try io.readU4be();
            self.num_ops = try io.readU4be();
            return _self;
        }
    };

    /// CREATE_SESSION4args (section 18.36).
    pub const CreateSessionArgs = struct {
        clientid: u64 = undefined,
        sequence: u32 = undefined,
        flags: u32 = undefined,
        fore_chan_attrs: Nfs4Xdr.ChannelAttrs = undefined,
        back_chan_attrs: Nfs4Xdr.ChannelAttrs = undefined,
        cb_program: u32 = undefined,
        num_sec_parms: u32 = undefined,
        sec_parms: []Nfs4Xdr.CallbackSecParms = &.{},

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) kaitai.Error!Nfs4Xdr.CreateSessionArgs {
            _ = parent;
            var _self: Nfs4Xdr.CreateSessionArgs = .{};
            const self = &_self;
            self.clientid = try io.readU8be();
            self.sequence = try io.readU4be();
            self.flags = try io.readU4be();
            self.fore_chan_attrs = try Nfs4Xdr.ChannelAttrs.read(arena, io, self, root);
            self.back_chan_attrs = try Nfs4Xdr.ChannelAttrs.read(arena, io, self, root);
            self.cb_program = try io.readU4be();
            self.num_sec_parms = try io.readU4be();
            {
                const _n = try kaitai.usizeOf(self.num_sec_parms);
                var _list = try std.ArrayList(Nfs4Xdr.CallbackSecParms).initCapacity(arena, kaitai.listCapacity(io, _n));
                self.sec_parms = _list.items;
                var _i: usize = 0;
                while (_i < _n) : (_i += 1) {
                    try _list.append(arena, try Nfs4Xdr.CallbackSecParms.read(arena, io, self, root));
                    self.sec_parms = _list.items;
                }
            }
            return _self;
        }
    };

    /// EXCHANGE_ID4args (section 18.35), for a client that asks for no state
    /// protection and names at most one implementation.
    pub const ExchangeIdArgs = struct {
        verifier: []const u8 = undefined,
        ownerid: Nfs4Xdr.Opaque = undefined,
        flags: u32 = undefined,
        /// SP4_NONE
        state_protect: u32 = undefined,
        num_impl_ids: u32 = undefined,
        impl_ids: []Nfs4Xdr.ImplId = &.{},

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) kaitai.Error!Nfs4Xdr.ExchangeIdArgs {
            _ = parent;
            var _self: Nfs4Xdr.ExchangeIdArgs = .{};
            const self = &_self;
            self.verifier = try io.readBytes(8);
            self.ownerid = try Nfs4Xdr.Opaque.read(arena, io, self, root);
            self.flags = try io.readU4be();
            self.state_protect = try io.readU4be();
            if (!(self.state_protect == 0)) return error.ValidationNotEqual;
            self.num_impl_ids = try io.readU4be();
            if (!(self.num_impl_ids <= 1)) return error.ValidationGreaterThan;
            {
                const _n = try kaitai.usizeOf(self.num_impl_ids);
                var _list = try std.ArrayList(Nfs4Xdr.ImplId).initCapacity(arena, kaitai.listCapacity(io, _n));
                self.impl_ids = _list.items;
                var _i: usize = 0;
                while (_i < _n) : (_i += 1) {
                    try _list.append(arena, try Nfs4Xdr.ImplId.read(arena, io, self, root));
                    self.impl_ids = _list.items;
                }
            }
            return _self;
        }
    };

    pub const ImplId = struct {
        domain: Nfs4Xdr.Opaque = undefined,
        name: Nfs4Xdr.Opaque = undefined,
        date_seconds: u64 = undefined,
        date_nseconds: u32 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*Nfs4Xdr.ExchangeIdArgs, root: ?*Nfs4Xdr) kaitai.Error!Nfs4Xdr.ImplId {
            _ = parent;
            var _self: Nfs4Xdr.ImplId = .{};
            const self = &_self;
            self.domain = try Nfs4Xdr.Opaque.read(arena, io, self, root);
            self.name = try Nfs4Xdr.Opaque.read(arena, io, self, root);
            self.date_seconds = try io.readU8be();
            self.date_nseconds = try io.readU4be();
            return _self;
        }
    };

    /// Variable-length opaque data, padded with zeroes to a multiple of four bytes.
    pub const Opaque = struct {
        len: u32 = undefined,
        data: []const u8 = undefined,
        padding: []const u8 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) kaitai.Error!Nfs4Xdr.Opaque {
            _ = parent;
            _ = root;
            _ = arena;
            var _self: Nfs4Xdr.Opaque = .{};
            const self = &_self;
            self.len = try io.readU4be();
            self.data = try io.readBytes(try kaitai.usizeOf(self.len));
            self.padding = try io.readBytes(try kaitai.usizeOf((try kaitai.mod((4 -% (try kaitai.mod(kaitai.int(self.len), 4))), 4))));
            return _self;
        }
    };

    /// RFC 5531 section 9, up to the procedure's own arguments.
    pub const RpcCall = struct {
        pub const CredVariant = union(enum) {
            auth_sys: Nfs4Xdr.AuthSys,
            bytes: []const u8,
        };

        xid: u32 = undefined,
        /// CALL
        msg_type: u32 = undefined,
        rpc_version: u32 = undefined,
        prog: u32 = undefined,
        vers: u32 = undefined,
        procedure: u32 = undefined,
        cred_flavor: Nfs4Xdr.AuthFlavor = undefined,
        len_cred: u32 = undefined,
        cred: Nfs4Xdr.RpcCall.CredVariant = undefined,
        cred_padding: []const u8 = undefined,
        verf_flavor: u32 = undefined,
        verf: Nfs4Xdr.Opaque = undefined,
        args: []const u8 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) kaitai.Error!Nfs4Xdr.RpcCall {
            _ = parent;
            var _self: Nfs4Xdr.RpcCall = .{};
            const self = &_self;
            self.xid = try io.readU4be();
            self.msg_type = try io.readU4be();
            if (!(self.msg_type == 0)) return error.ValidationNotEqual;
            self.rpc_version = try io.readU4be();
            if (!(self.rpc_version >= 2)) return error.ValidationLessThan;
            if (!(self.rpc_version <= 2)) return error.ValidationGreaterThan;
            self.prog = try io.readU4be();
            self.vers = try io.readU4be();
            self.procedure = try io.readU4be();
            self.cred_flavor = @as(Nfs4Xdr.AuthFlavor, @enumFromInt(try io.readU4be()));
            self.len_cred = try io.readU4be();
            {
                const _on = self.cred_flavor;
                if ((_on == Nfs4Xdr.AuthFlavor.sys)) {
                    var _io_cred = kaitai.Stream.init(try io.readBytes(try kaitai.usizeOf(self.len_cred)));
                    self.cred = .{ .auth_sys = try Nfs4Xdr.AuthSys.read(arena, &_io_cred, self, root) };
                } else {
                    self.cred = .{ .bytes = try io.readBytes(try kaitai.usizeOf(self.len_cred)) };
                }
            }
            self.cred_padding = try io.readBytes(try kaitai.usizeOf((try kaitai.mod((4 -% (try kaitai.mod(kaitai.int(self.len_cred), 4))), 4))));
            self.verf_flavor = try io.readU4be();
            self.verf = try Nfs4Xdr.Opaque.read(arena, io, self, root);
            self.args = io.readBytesFull();
            return _self;
        }
    };

    /// SEQUENCE4args (RFC 8881 section 18.46).
    pub const SequenceArgs = struct {
        sessionid: []const u8 = undefined,
        sequenceid: u32 = undefined,
        slotid: u32 = undefined,
        highest_slotid: u32 = undefined,
        cachethis: u32 = undefined,

        pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) kaitai.Error!Nfs4Xdr.SequenceArgs {
            _ = parent;
            _ = root;
            _ = arena;
            var _self: Nfs4Xdr.SequenceArgs = .{};
            const self = &_self;
            self.sessionid = try io.readBytes(16);
            self.sequenceid = try io.readU4be();
            self.slotid = try io.readU4be();
            self.highest_slotid = try io.readU4be();
            self.cachethis = try io.readU4be();
            return _self;
        }
    };


    pub fn read(arena: std.mem.Allocator, io: *kaitai.Stream, parent: ?*anyopaque, root: ?*Nfs4Xdr) kaitai.Error!*Nfs4Xdr {
        _ = io;
        _ = parent;
        _ = root;
        const self = try arena.create(Nfs4Xdr);
        self.* = .{};
        return self;
    }
};

