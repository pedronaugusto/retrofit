//! A C program built from its upstream and one patch over it.
// --- README:use ---
const std = @import("std");
const retrofit = @import("retrofit");

pub fn build(b: *std.Build) void {
    // The upstream its hash pins, with every patch in `patches/greet` over it.
    const upstream = b.dependency("greet", .{}).path("");
    const greet = retrofit.patched(b, upstream, b.path("patches/greet"));

    // `zig build edit -- 0001-spell-world.patch` lays the patch out in `edit/greet`, and
    // `zig build renew` writes it, and those after it, from what was made of it there.
    const editing = retrofit.editing(b, upstream, b.path("patches/greet"), b.path("edit/greet"));
    b.step("edit", "Lay out a patch of greet to edit").dependOn(editing.edit);
    b.step("renew", "Write the patch of greet that was edited").dependOn(editing.renew);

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
