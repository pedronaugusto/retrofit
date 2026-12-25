const std = @import("std");

/// A project whose dependency patches its upstream: `patched` is called by a package that is not
/// the one being built.
pub fn build(b: *std.Build) void {
    const run = b.addRunArtifact(b.dependency("consumer", .{}).artifact("consumer"));
    run.expectExitCode(0);
    b.step("run", "Run the dependency's patched upstream").dependOn(&run.step);
}
