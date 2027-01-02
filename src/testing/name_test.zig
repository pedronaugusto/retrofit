//! Names: what stays inside the tree on every system, and how a message shows one.

const std = @import("std");
const shakedown = @import("shakedown");
const name = @import("../name.zig");
const testing = std.testing;
const expect = shakedown.expect;

test "a path is inside the tree when every system has it there" {
    const longest: [name.limits.step_bytes]u8 = @splat('x');
    for ([_][]const u8{ "a", "a/b.c", "..a/b..", "a b", ".git", "\xc3\xa9", "a\tb", &longest }) |path| _ = try name.inside(path);
    const longer: [name.limits.step_bytes + 1]u8 = @splat('x');
    const steps: [name.limits.path_depth][2]u8 = @splat("a/".*);
    const deep = std.mem.asBytes(&steps) ++ "a";
    for ([_][]const u8{ "", "/a", "a/", "a//b", ".", "a/./b", "..", "a/../b", "a\\b", "c:a", "a\x00", &longer, deep }) |path|
        try expect.failure(error.PathOutsideTree, name.inside(path));
}

test "a link's target is inside the tree when it climbs no further than its root, before it goes down" {
    for ([_][2][]const u8{ .{ "l", "a" }, .{ "l", "./a/b" }, .{ "a/l", "../b" }, .{ "a/b/l", "../../c" }, .{ "a/l", ".." }, .{ "l", "." } }) |link|
        try testing.expect(name.leadsInside(link[0], link[1]));
    const long: [name.limits.target_bytes + 1]u8 = @splat('a');
    for ([_][2][]const u8{ .{ "l", "" }, .{ "l", "/a" }, .{ "l", "../a" }, .{ "a/l", "../../a" }, .{ "a/l", "b/../c" }, .{ "a/l", "..\\..\\c" }, .{ "l", "C:a" }, .{ "l", "a\x00" }, .{ "l", &long } }) |link|
        try testing.expect(!name.leadsInside(link[0], link[1]));
}

test "a message shows a name in git's quotes, with bytes past ASCII as they are" {
    for ([_][2][]const u8{ .{ "x y.c", "x y.c" }, .{ "q\"t\t.c", "\"q\\\"t\\t.c\"" }, .{ "\xc3\xa9\n", "\"\xc3\xa9\\n\"" } }) |case|
        try testing.expectFmt(case[1], "{f}", .{name.shown(case[0])});
}
