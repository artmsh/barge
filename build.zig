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
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run barge").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    const install_tests = b.addInstallArtifact(tests, .{});
    b.step("test-build", "Build a transferable regression executable").dependOn(&install_tests.step);
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}
