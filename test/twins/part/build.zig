const std = @import("std");
const retrofit = @import("retrofit");

/// A package that builds an upstream as one of its two series leaves it.
pub fn build(b: *std.Build) void {
    const series = b.option([]const u8, "series", "The directory of patches").?; // safe: the project gives it
    const options = b.addOptions();
    options.addOption(c_int, "returns", b.option(c_int, "returns", "What the patched f returns").?); // safe: the project gives it
    const module = b.createModule(.{ .root_source_file = b.path("main.zig"), .target = b.graph.host, .link_libc = true });
    module.addOptions("options", options);
    if (b.option(bool, "loud", "Compile the upstream in another way") orelse false) module.addCMacro("LOUD", "1");
    const tree = retrofit.patched(b, b.dependency("upstream", .{}).path(""), b.path(series));
    module.addCSourceFile(.{ .file = tree.path(b, "lib.c") });
    b.installArtifact(b.addExecutable(.{ .name = "part", .root_module = module }));
}
