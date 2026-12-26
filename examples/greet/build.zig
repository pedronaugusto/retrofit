//! A C program built from its upstream and one patch over it.
// --- README:use ---
const std = @import("std");
const retrofit = @import("retrofit");

pub fn build(b: *std.Build) void {
    // The upstream its hash pins, with every patch in `patches/greet` over it.
    const greet = retrofit.patched(b, b.dependency("greet", .{}).path(""), b.path("patches/greet"));

    const exe = b.addExecutable(.{ .name = "greet", .root_module = b.createModule(.{
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
        .link_libc = true,
    }) });
    exe.root_module.addCSourceFile(.{ .file = greet.path(b, "greet.c") });
    b.installArtifact(exe);
    b.step("run", "Greet").dependOn(&b.addRunArtifact(exe).step);
}
// --- README:use ---
