const std = @import("std");

/// A project that has one package four times over: with each of its two series, and with each
/// of those in two ways, which patch the same tree. `--fuzz` needs a fuzz test to run.
pub fn build(b: *std.Build) void {
    const run = b.step("run", "Run each part, and the fuzz test");
    for ([_]struct { []const u8, c_int }{ .{ "two", 2 }, .{ "three", 3 } }) |series| for ([_]bool{ false, true }) |loud| {
        const part = b.addRunArtifact(b.dependency("part", .{ .series = series[0], .returns = series[1], .loud = loud }).artifact("part"));
        part.expectExitCode(0);
        run.dependOn(&part.step);
    };
    // Zig's own backend, which builds a Debug program for x86_64 Linux, records no coverage, and `--fuzz` fails on that.
    const fuzz = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("fuzz.zig"), .target = b.graph.host }),
        .use_llvm = true,
    });
    run.dependOn(&b.addRunArtifact(fuzz).step);
}
