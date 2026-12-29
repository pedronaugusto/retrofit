//! Names: what stays inside the tree on every system, and git's quotes both ways.

const std = @import("std");
const shakedown = @import("shakedown");
const name = @import("../name.zig");
const testing = std.testing;
const expect = shakedown.expect;
const gen = shakedown.gen;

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

test "git's quotes: each escape it writes, and a byte in three octal digits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try name.unquote(a, "\"\\a\\b\\t\\n\\v\\f\\r\\\"\\\\\\303\\001 x\" after");
    try testing.expectEqualStrings("\x07\x08\t\n\x0b\x0c\r\"\\\xc3\x01 x", all.name);
    try testing.expectEqualStrings(" after", all.rest);
    for ([_][]const u8{ "", "x", "\"", "\"x", "\"\\", "\"\\\"", "\"\\x41\"", "\"\\400\"", "\"\\08\"", "\"\\1\"", "\"\\1_1\"" }) |text|
        try expect.failure(error.BadQuote, name.unquote(a, text));
}

test "a name is quoted when git quotes it" {
    const cases = [_]struct { name.Quoted, []const u8 }{
        .{ .{ .prefix = "a/", .name = "x y.c" }, "a/x y.c" },
        .{ .{ .prefix = "a/", .name = "q\"t\t.c" }, "\"a/q\\\"t\\t.c\"" },
        .{ .{ .prefix = "b/", .name = "\xc3\xa9.c" }, "\"b/\\303\\251.c\"" },
        .{ .{ .name = "\x01\x7f\\" }, "\"\\001\\177\\\\\"" },
        .{ name.shown("\xc3\xa9\n"), "\"\xc3\xa9\\n\"" },
    };
    for (cases) |case| try testing.expectFmt(case[1], "{f}", .{case[0]});
}

test "any name comes back out of its quotes" {
    try shakedown.check(testing.allocator, {}, struct {
        fn one(_: void, case: *shakedown.Case) anyerror!void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var bytes: [24]u8 = undefined;
            const drawn = gen.bytesInto(case.source, bytes[0..gen.intRange(case.source, usize, 0, bytes.len)]);
            const text = try a.print("{f}", .{name.Quoted{ .prefix = "a/", .name = drawn }});
            const back = if (text[0] == '"') try name.unquote(a, text) else name.Unquoted{ .name = text, .rest = "" };
            try testing.expectEqualStrings(drawn, back.name["a/".len..]);
            try testing.expectEqualStrings("", back.rest);
        }
    }.one, .{ .cases = 500 });
}
