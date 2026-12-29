//! Source layers, lowest first. Every production source has one place.
const gantry = @import("gantry");

pub const layers: []const gantry.rules.Layer = &.{
    .{ .name = "names", .patterns = &.{"src/name.zig"} },
    .{ .name = "input", .patterns = &.{"src/input.zig"} },
    .{ .name = "a binary change", .patterns = &.{"src/binary.zig"} },
    .{ .name = "a patch read", .patterns = &.{"src/series.zig"} },
    .{ .name = "hunks applied", .patterns = &.{"src/hunks.zig"} },
    .{ .name = "the patched tree", .patterns = &.{"src/tree.zig"} },
    .{ .name = "the output folder", .patterns = &.{"src/place.zig"} },
    .{ .name = "a patch written", .patterns = &.{"src/edit/write.zig"} },
    .{ .name = "a patch edited", .patterns = &.{"src/edit/session.zig"} },
    .{ .name = "the programs", .patterns = &.{ "src/main.zig", "src/edit.zig" } },
};

pub const entries: []const []const u8 = &.{ "src/main.zig", "src/edit.zig" };

pub const modules: []const gantry.NamedModule = &.{};

/// Durable writes go through airlock; the patched tree is the build cache's, which is made
/// again when it is lost, so retrofit makes none.
pub const owned: []const gantry.rules.TokenRule = &durability;

pub const references: []const gantry.rules.ReferenceRule = &.{
    .{ .name = "named dependencies", .unresolved_only = true, .except_targets = &.{ "std", "aegis", "parallax", "shakedown", "builtin" } },
    .{ .name = "source siblings", .suffix = ".zig", .relative = true, .except_targets = &.{"src/**"} },
};

pub const required = [_][]const u8{
    "src/name.zig",
    "src/input.zig",
    "src/binary.zig",
    "src/series.zig",
    "src/hunks.zig",
    "src/tree.zig",
    "src/place.zig",
    "src/edit/write.zig",
    "src/edit/session.zig",
    "src/edit.zig",
    "src/main.zig",
    "src/tests.zig",
};

const durability = [_]gantry.rules.TokenRule{.{
    .name = "durability belongs to airlock",
    .sequences = &.{
        &.{ ".", "sync", "(" },
        &.{ ".", "syncFile", "(" },
        &.{ ".", "syncDir", "(" },
        &.{ "createFileAtomic", "(" },
        &.{ "fsync", "(" },
        &.{ "fdatasync", "(" },
        &.{ "FlushFileBuffers", "(" },
    },
}};
