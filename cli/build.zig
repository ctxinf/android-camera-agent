const std = @import("std");
const zon = @import("build.zig.zon");

/// The CLI ships in the same release and version as the app, so the
/// single source of truth is ../version.properties (versionName).
/// When cli/ is built standalone without the parent file, fall back
/// to the version in build.zig.zon and say so.
fn resolveVersion(b: *std.Build) []const u8 {
    const content = std.fs.cwd().readFileAlloc(b.allocator, "../version.properties", 4096) catch {
        std.debug.print("warning: ../version.properties not found; falling back to build.zig.zon version {s}\n", .{zon.version});
        return zon.version;
    };
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "versionName=")) {
            const value = std.mem.trim(u8, trimmed["versionName=".len..], " \t\r");
            if (value.len > 0) return value;
        }
    }
    std.debug.print("warning: versionName not found in ../version.properties; falling back to build.zig.zon version {s}\n", .{zon.version});
    return zon.version;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const options = b.addOptions();
    options.addOption([]const u8, "version", resolveVersion(b));

    const strip = b.option(bool, "strip", "Strip debug info from the binary") orelse false;

    const exe = b.addExecutable(.{
        .name = "camera-agent",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
        }),
    });
    exe.root_module.addOptions("build_options", options);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run camera-agent");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{ .root_module = exe.root_module });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
}
