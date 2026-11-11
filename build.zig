const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "barge",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // keel: the NFSv4 numbers barge shares with tender (docs/shared-core.md)
    const keel = b.dependency("keel", .{ .target = target, .optimize = optimize });
    exe.root_module.addImport("keel", keel.module("keel"));

    // The decoder of the RPC call header and the session arguments: generated
    // from ksy/nfs4_xdr.ksy, or the hand-written reads it replaced.
    const XdrDecoder = enum { kaitai, pure, none, stub };
    const xdr = b.option(XdrDecoder, "xdr", "which request decoder to build with (default: kaitai)") orelse .kaitai;
    const options = b.addOptions();
    options.addOption(XdrDecoder, "xdr", xdr);
    const kaitai = b.createModule(.{
        .root_source_file = b.path("vendor/kaitai/kaitai.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe.root_module.addImport("build_options", options.createModule());
    exe.root_module.addImport("kaitai", kaitai);
    b.installArtifact(exe);

    // xdr-bench: the cost of decoding one request's headers with the selected decoder.
    const bench = b.addExecutable(.{
        .name = "xdr-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/xdr_bench.zig"),
            .target = target,
            .optimize = optimize,
            .strip = b.option(bool, "bench-strip", "strip the benchmark") orelse true,
        }),
    });
    bench.root_module.addImport("keel", keel.module("keel"));
    bench.root_module.addImport("build_options", options.createModule());
    bench.root_module.addImport("kaitai", kaitai);
    b.step("bench", "Build the request decoder benchmark").dependOn(&b.addInstallArtifact(bench, .{}).step);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run barge").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    const install_tests = b.addInstallArtifact(tests, .{});
    b.step("test-build", "Build a transferable regression executable").dependOn(&install_tests.step);
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}
