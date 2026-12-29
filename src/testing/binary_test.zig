//! git's binary patch both ways: base 85, object ids, literals and deltas, against bytes git
//! wrote and deltas written by hand from gitformat-pack; and what is refused of a damaged one.

const std = @import("std");
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const binary = @import("../binary.zig");
const testing = std.testing;
const expect = shakedown.expect;
const gen = shakedown.gen;

fn lines(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    var rest = std.mem.splitScalar(u8, text, '\n');
    while (rest.next()) |line| try all.append(arena, line);
    return all.items;
}

/// Reads the hunks of `text`, which follow `GIT binary patch`.
fn read(arena: std.mem.Allocator, old: []const u8, new: []const u8, text: []const u8) !binary.Change {
    var reading: binary.Reading = .{ .arena = arena, .lines = try lines(arena, text), .limit = .fromRaw(1 << 20) };
    return .{ .old = old, .new = new, .forward = (try reading.next()).?, .back = try reading.next() };
}

fn apply(arena: std.mem.Allocator, change: binary.Change, base: []const u8) !binary.Outcome {
    var room: aegis.units.Bytes(u64) = .fromRaw(1 << 20);
    return binary.apply(testing.allocator, arena, change, base, &room);
}

fn applyDelta(arena: std.mem.Allocator, base: []const u8, data: []const u8) !?[]const u8 {
    const delta = binary.Delta.of(data) orelse return null;
    return delta.apply(arena, base);
}

test "an object's id is git's, by either hash" {
    var buffer: binary.IdBuffer = undefined;
    try testing.expectEqualStrings("e69de29bb2d1d6434b8b29ae775ad8c2e48c5391", binary.idOf("", false, &buffer));
    try testing.expectEqualStrings("f2ba8f84ab5c1bce84a7b441cb1959cfc7093b7f", binary.idOf("abc", false, &buffer));
    try testing.expectEqualStrings("c1cf6e465077930e88dc5136641d402f72a229ddd996f627d60e9639eaba35a6", binary.idOf("abc", true, &buffer));
}

test "a line is a letter for its length and five digits for four bytes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 0xffffffff is 82*85^4 + 23*85^3 + 54*85^2 + 12*85 + 0: `|NsC0`. A fifth 0xff is
    // filled up to 0xff000000, 81*85^4 + 81*85^3 + 27*85^2 + 3*85 + 0: `{{R30`.
    var reading: binary.Reading = .{ .arena = a, .lines = try lines(a, "literal 4\nD|NsC0\n\ndelta 5\nE|NsC0{{R30\n\n"), .limit = .fromRaw(64) };
    const first = (try reading.next()).?;
    try expect.equal(binary.Hunk.Method.literal, first.method);
    try expect.equal(4, first.size);
    try testing.expectEqualStrings("\xff\xff\xff\xff", first.data);
    const second = (try reading.next()) orelse return error.TestUnexpectedResult;
    try expect.equal(binary.Hunk.Method.delta, second.method);
    try testing.expectEqualStrings("\xff\xff\xff\xff\xff", second.data);
    try expect.equal(null, try reading.next());
}

test "a hunk that is no hunk is refused by what is wrong with it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "literal x\nD|NsC0\n\n", "a hunk's size is no number" },
        .{ "literal 99999999999\nD|NsC0\n\n", "a hunk's size is no number" },
        .{ "literal 65\nD|NsC0\n\n", "above what a file is read to" },
        .{ "literal 4\nD|NsC0", "cut short" },
        .{ "literal 4\nD|NsC\n\n", "no line of git's base 85" },
        .{ "literal 4\nE|NsC0\n\n", "no line of git's base 85" },
        .{ "literal 4\n4|NsC0\n\n", "no line of git's base 85" },
        // One above the largest four bytes hold, a character that is no digit.
        .{ "literal 4\nD|NsC1\n\n", "no line of git's base 85" },
        .{ "literal 4\nD|Ns 0\n\n", "no line of git's base 85" },
    }) |case| {
        var reading: binary.Reading = .{ .arena = a, .lines = try lines(a, case[0]), .limit = .fromRaw(64) };
        try expect.failure(error.Malformed, reading.next());
        try testing.expect(std.mem.find(u8, reading.why, case[1]) != null);
    }
    // More than deflate can make of the bytes there are: refused before it is allocated for.
    var reading: binary.Reading = .{ .arena = a, .lines = try lines(a, "literal 1000000\nD|NsC0\n\n"), .limit = .fromRaw(1 << 20) };
    try expect.failure(error.Malformed, reading.next());
}

test "a change is held to both its ids and to its hunk back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none = "0000000000000000000000000000000000000000";
    const four = "eaf36c1daccfdf325514461cd1a2ffbc139b5464";
    // git's own, of the file 00 01 02 03 made.
    const made = "literal 4\nLcmZQzWMT#Y01f~L\n\n";
    const empty = "literal 0\nHcmV?d00001\n\n";
    const change = try read(a, none, four, made ++ empty);
    try testing.expectEqualStrings("\x00\x01\x02\x03", (try apply(a, change, "")).made);
    // git's hunk back may be left out; the change back is the same hunks the other way.
    try testing.expectEqualStrings("\x00\x01\x02\x03", (try apply(a, try read(a, none, four, made), "")).made);
    try testing.expectEqualStrings("", (try apply(a, try read(a, four, none, empty ++ made), "\x00\x01\x02\x03")).made);

    const damaged = [_]struct { binary.Change, []const u8, []const u8 }{
        .{ change, "x", "not the file the patch was made from" },
        .{ try read(a, none, "f2ba8f84ab5c1bce84a7b441cb1959cfc7093b7f", made), "", "does not make the file its `index` line names" },
        .{ try read(a, none, four, made ++ made), "", "hunk back does not make the file" },
        .{ try read(a, none, four, "literal 5\nLcmZQzWMT#Y01f~L\n\n"), "", "does not inflate to its size" },
        .{ try read(a, none, four, "literal 3\nLcmZQzWMT#Y01f~L\n\n"), "", "does not inflate to its size" },
        .{ try read(a, none, four, "delta 4\nLcmZQzWMT#Y01f~L\n\n"), "", "delta is not one over the file" },
    };
    for (damaged) |case| try testing.expect(std.mem.find(u8, (try apply(a, case[0], case[1])).refused, case[2]) != null);
}

test "the changes of a patch make no more together than there is room for" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none = "0000000000000000000000000000000000000000";
    const four = "eaf36c1daccfdf325514461cd1a2ffbc139b5464";
    const literal = try read(a, none, four, "literal 4\nLcmZQzWMT#Y01f~L\n\n");
    var room: aegis.units.Bytes(u64) = .fromRaw(7);
    try testing.expectEqualStrings("\x00\x01\x02\x03", (try binary.apply(testing.allocator, a, literal, "", &room)).made);
    try testing.expect(room.eql(.fromRaw(3)));
    try testing.expect(std.mem.find(u8, (try binary.apply(testing.allocator, a, literal, "", &room)).refused, "make more than a patch may") != null);

    // A delta over 64 bytes that says it makes 2^40, in a stored block (RFC 1951, 3.2.4) as
    // zlib wraps one: refused by what it says, before memory is taken for it.
    const old: [64]u8 = @splat('o');
    var ids: [2]binary.IdBuffer = undefined;
    const delta: binary.Change = .{
        .old = binary.idOf(&old, false, &ids[0]),
        .new = binary.idOf("new", false, &ids[1]),
        .forward = .{ .method = .delta, .size = 7, .data = "\x78\x01\x01\x07\x00\xf8\xff\x40\x80\x80\x80\x80\x80\x20\x0b\xe7\x02\xe1" },
    };
    room = .fromRaw(1 << 30);
    try testing.expect(std.mem.find(u8, (try binary.apply(testing.allocator, a, delta, &old, &room)).refused, "make more than a patch may") != null);
}

test "a delta copies and adds as it says, and one that reaches past anything is none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Copy three from the third byte (one byte of offset, one of size), then add two.
    try testing.expectEqualStrings("cdexy", (try applyDelta(a, "abcdef", "\x06\x05\x91\x02\x03\x02xy")).?);
    // A size left out is 0x10000.
    const long: [0x10000]u8 = @splat('l');
    try expect.equal(0x10000, (try applyDelta(a, &long, "\x80\x80\x04\x80\x80\x04\x80")).?.len);
    for ([_][]const u8{
        "", "\x06", "\x05\x05\x91\x02\x03\x02xy", // no sizes; another base
        "\x06\x05\x91\x04\x03\x02xy", "\x06\x05\x91\x02", // past the base; cut in a copy
        "\x06\x05\x91\x02\x03\x03xy", "\x06\x04\x91\x02\x03\x02xy", // cut in an add; more than the size
        "\x06\x06\x91\x02\x03\x02xy", "\x06\x05\x91\x02\x03\x00xy", // less than the size; the command 0
        "\x86\x80\x80\x80\x80\x80\x80\x80\x80\x80\x00\x05", // a size of more digits than one has
    }) |delta| try expect.equal(null, try applyDelta(a, "abcdef", delta));
}

test "what is written reads back as the change, whatever the two files hold" {
    try shakedown.check(testing.allocator, {}, struct {
        fn one(_: void, case: *shakedown.Case) anyerror!void {
            const s = case.source;
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            // The new file is pieces of the old one with other bytes between them.
            const old = try a.alloc(u8, gen.intRange(s, usize, 0, 400));
            for (old) |*byte| byte.* = gen.int(s, u8);
            var new: std.ArrayList(u8) = .empty;
            for (0..gen.intRange(s, usize, 0, 5)) |_| {
                if (gen.boolean(s) and old.len != 0) {
                    const from = gen.intRange(s, usize, 0, old.len - 1);
                    try new.appendSlice(a, old[from..gen.intRange(s, usize, from, old.len)]);
                } else try new.appendNTimes(a, gen.int(s, u8), gen.intRange(s, usize, 0, 200));
            }
            try testing.expectEqualSlices(u8, new.items, (try applyDelta(a, old, try binary.makeDelta(a, old, new.items))).?);

            var out: std.Io.Writer.Allocating = .init(a);
            try binary.write(a, &out.writer, old, new.items);
            var ids: [2]binary.IdBuffer = undefined;
            const text = std.mem.cutPrefix(u8, out.written(), "GIT binary patch\n") orelse return error.TestUnexpectedResult;
            const change = try read(a, binary.idOf(old, false, &ids[0]), binary.idOf(new.items, false, &ids[1]), text);
            try testing.expect(change.back != null);
            try testing.expectEqualSlices(u8, new.items, (try apply(a, change, old)).made);
        }
    }.one, .{ .cases = 300 });
}

test "a run longer than one copy, and one the files share both before and after a block, is copied whole" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try a.alloc(u8, 200_000);
    // No block of it comes twice: a copy could begin at the first of two and end early.
    var prng: std.Random.DefaultPrng = .init(0x5e7);
    prng.random().bytes(old);
    const new = try std.mem.concat(a, u8, &.{ "head", old[7..], "tail" });
    const delta = try binary.makeDelta(a, old, new);
    try testing.expectEqualSlices(u8, new, (try applyDelta(a, old, delta)).?);
    try testing.expect(delta.len < 64);
}

test "memory that runs out while a change is read, applied or written is said" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn one(gpa: std.mem.Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var out: std.Io.Writer.Allocating = .init(a);
            binary.write(a, &out.writer, "0123456789abcdef0123", "0123456789abcdef4567") catch |err| switch (err) {
                error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
            };
            const change = try read(a, "0000000000000000000000000000000000000000", "eaf36c1daccfdf325514461cd1a2ffbc139b5464", "literal 4\nLcmZQzWMT#Y01f~L\n\n");
            var room: aegis.units.Bytes(u64) = .fromRaw(4);
            if (try binary.apply(gpa, a, change, "", &room) != .made) return error.TestUnexpectedResult;
        }
    }.one, .{});
}
