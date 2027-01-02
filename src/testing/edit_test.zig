//! A patch made and renewed: the difference of two trees written as git writes it, a tree laid
//! out and taken back, the patches after a changed one, and what is refused to keep somebody's
//! work.

const std = @import("std");
const builtin = @import("builtin");
const shakedown = @import("shakedown");
const binary = @import("../binary.zig");
const git = @import("git_test.zig");
const series = @import("../series.zig");
const session = @import("../edit/session.zig");
const tree = @import("../tree.zig");
const write = @import("../edit/write.zig");
const testing = std.testing;
const expect = shakedown.expect;
const gen = shakedown.gen;
const Io = std.Io;

/// `text` without the lines of its binary hunks, whose bytes deflate leaves open.
fn withoutData(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var data = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "diff --git ")) data = false;
        if (!data) try out.print(arena, "{s}\n", .{line});
        if (std.mem.eql(u8, line, "GIT binary patch")) data = true;
    }
    return out.items;
}

test "the difference of two trees is what git writes of them" {
    // Windows makes a link only for a privileged user, and has no name with a quote.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try git.lay(tmp.dir, "before", &git.before);
    try git.lay(tmp.dir, "after", &git.after);
    try tmp.dir.setFilePermissions(testing.io, "after/run.sh", .fromMode(0o755), .{});
    var dirs: [2]Io.Dir = .{ try tmp.dir.openDir(testing.io, "before", .{ .iterate = true }), try tmp.dir.openDir(testing.io, "after", .{ .iterate = true }) };
    defer for (&dirs) |*dir| dir.close(testing.io);
    var diagnostic: tree.Diagnostic = .{};
    const before: tree.Tree = try .read(testing.io, a, a, dirs[0], .{ .permissions = true }, &diagnostic);
    const after: tree.Tree = try .read(testing.io, a, a, dirs[1], .{ .permissions = true }, &diagnostic);
    var out: Io.Writer.Allocating = .init(a);
    try expect.equal(12, try write.write(a, &out.writer, &before, &after, &.{}));

    const text = try git.patch(a);
    const diff = text[series.layoutOf(text).diff..];
    const signature = std.mem.find(u8, diff, "-- \n2.56.1\n").?;
    try testing.expectEqualStrings(try withoutData(a, diff[0..signature]), try withoutData(a, out.written()));
}

test "the difference of any two trees makes the one of the other" {
    try shakedown.check(testing.allocator, {}, struct {
        const paths = [_][]const u8{ "a.c", "d/b.c", "d/e/c.h", "z", "\xc3\xa9 x.c" };

        fn draw(s: *shakedown.Source, a: std.mem.Allocator, dir: Io.Dir) !void {
            for (paths) |path| if (gen.intRange(s, u8, 0, 3) != 0) try one(s, a, dir, path);
            // A file in one tree and a directory of its name in the other.
            switch (gen.intRange(s, u8, 0, 2)) {
                0 => {},
                1 => try one(s, a, dir, "s"),
                else => try one(s, a, dir, "s/t.c"),
            }
        }

        fn one(s: *shakedown.Source, a: std.mem.Allocator, dir: Io.Dir, path: []const u8) !void {
            var text: std.ArrayList(u8) = .empty;
            const words = [_][]const u8{ "one\n", "two\n", "\n", "int f(void)\n", "x\r\n", "-- \n", "\x00\x01", "end" };
            for (0..gen.intRange(s, usize, 0, 12)) |_| try text.appendSlice(a, gen.oneOf(s, []const u8, &words));
            if (Io.Dir.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
            try dir.writeFile(testing.io, .{ .sub_path = path, .data = text.items });
            if (comptime Io.File.Permissions.has_executable_bit) try dir.setFilePermissions(testing.io, path, .fromMode(if (gen.boolean(s)) 0o755 else 0o644), .{});
        }

        fn property(_: void, case: *shakedown.Case) anyerror!void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var from = try tmp.dir.createDirPathOpen(testing.io, "from", .{ .open_options = .{ .iterate = true } });
            defer from.close(testing.io);
            var to = try tmp.dir.createDirPathOpen(testing.io, "to", .{ .open_options = .{ .iterate = true } });
            defer to.close(testing.io);
            try draw(case.source, a, from);
            try draw(case.source, a, to);
            var diagnostic: tree.Diagnostic = .{};
            var made: tree.Tree = try .read(testing.io, a, a, from, .{ .permissions = true }, &diagnostic);
            const wanted: tree.Tree = try .read(testing.io, a, a, to, .{ .permissions = true }, &diagnostic);
            var out: Io.Writer.Allocating = .init(a);
            if (try write.write(a, &out.writer, &made, &wanted, &.{}) == 0) return;

            errdefer std.debug.print("{s}\n", .{out.written()});
            var why: series.Diagnostic = .{};
            const patch = try series.read(a, .init(out.written()), &why);
            var findings: tree.Findings = .{ .arena = a };
            try made.apply("p", patch.changes, .assumed, &findings);
            try expect.equal(0, findings.lines.items.len);
            var again: Io.Writer.Allocating = .init(a);
            try expect.equal(0, try write.write(a, &again.writer, &made, &wanted, &.{}));
        }
    }.property, .{ .cases = 200 });
}

test "a rename the patch had stays one though its text changes, and says how much of it is the same" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try git.lay(tmp.dir, "before", &.{.{ .path = "a.c", .data = "111\n222\n333\n444\n" }});
    try git.lay(tmp.dir, "after", &.{.{ .path = "b.c", .data = "111\n222\n333\n555\n" }});
    var from = try tmp.dir.openDir(testing.io, "before", .{ .iterate = true });
    defer from.close(testing.io);
    var to = try tmp.dir.openDir(testing.io, "after", .{ .iterate = true });
    defer to.close(testing.io);
    var diagnostic: tree.Diagnostic = .{};
    const before: tree.Tree = try .read(testing.io, a, a, from, .{}, &diagnostic);
    const after: tree.Tree = try .read(testing.io, a, a, to, .{}, &diagnostic);
    var why: series.Diagnostic = .{};
    const old = try series.read(a, .init("diff --git a/a.c b/b.c\nsimilarity index 100%\nrename from a.c\nrename to b.c\n"), &why);
    var out: Io.Writer.Allocating = .init(a);
    try expect.equal(1, try write.write(a, &out.writer, &before, &after, old.changes));
    try testing.expect(std.mem.startsWith(u8, out.written(), "diff --git a/a.c b/b.c\nsimilarity index 75%\nrename from a.c\nrename to b.c\nindex "));
    // Without it the two are a deletion and a creation.
    try expect.equal(2, try write.write(a, &out.writer, &before, &after, &.{}));
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    says: []const u8 = "",
    message: []const u8 = "",

    const one = head ++ " a.c | 2 +-\n 1 file changed, 1 insertion(+), 1 deletion(-)\n\n" ++ names ++ "index 1111111..2222222 100644\n--- a/a.c\n+++ b/a.c\n@@ -1,5 +1,5 @@\n 1\n-2\n+two\n 3\n 4\n 5\n" ++ tail;
    const two = names ++ "--- a/a.c\n+++ b/a.c\n@@ -7,7 +7,7 @@\n 7\n 8\n 9\n-10\n+ten\n 11\n 12\n 13\n";
    const three = names ++ "--- a/a.c\n+++ b/a.c\n@@ -18,3 +18,4 @@\n 18\n 19\n 20\n+21\n";
    const head = "From 1111111111111111111111111111111111111111 Mon Sep 17 00:00:00 2001\nFrom: A <a@example.org>\nSubject: [PATCH] one\n\n 2 files changed is prose here.\n---\nA note for who applies it.\n\n";
    const tail = "-- \n2.43.0\n\n";
    const names = "diff --git a/a.c b/a.c\n";

    fn init() !Fixture {
        var f: Fixture = .{ .arena = .init(testing.allocator), .tmp = testing.tmpDir(.{}) };
        try f.write("upstream/a.c", try f.lines(&.{}));
        try f.write("patches/0001-one.patch", one);
        try f.write("patches/0002-two.patch", two);
        try f.write("patches/0003-three.patch", three);
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
        f.arena.deinit();
    }

    /// The numbers from 1 to 20, a line for each, with other text on the lines given.
    fn lines(f: *Fixture, others: []const struct { usize, []const u8 }) ![]const u8 {
        const a = f.arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        for (1..21) |number| {
            const other = for (others) |line| {
                if (line[0] == number) break line[1];
            } else null;
            if (other) |text| try out.appendSlice(a, text) else try out.print(a, "{d}\n", .{number});
        }
        return out.items;
    }

    fn write(f: *Fixture, path: []const u8, data: []const u8) !void {
        if (Io.Dir.path.dirname(path)) |parent| try f.tmp.dir.createDirPath(testing.io, parent);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn read(f: *Fixture, path: []const u8) ![]const u8 {
        return f.tmp.dir.readFileAlloc(testing.io, path, f.arena.allocator(), .limited(1 << 20));
    }

    const Verb = union(enum) { edit: ?[]const u8, renew };

    fn run(f: *Fixture, io: Io, gpa: std.mem.Allocator, says: *Io.Writer, diagnostic: *tree.Diagnostic, verb: Verb) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var dirs: [3]Io.Dir = undefined;
        var opened: usize = 0;
        defer for (dirs[0..opened]) |*dir| dir.close(testing.io);
        for (&dirs, [_][]const u8{ "upstream", "patches", "work" }) |*dir, path| {
            dir.* = try f.tmp.dir.createDirPathOpen(testing.io, path, .{ .open_options = .{ .iterate = true } });
            opened += 1;
        }
        const work: session.Session = .{
            .io = io,
            .gpa = gpa,
            .arena = arena.allocator(),
            .diagnostic = diagnostic,
            .upstream = .of(dirs[0]),
            .patches = .of(dirs[1]),
            .folder = .of(dirs[2]),
            .folder_name = "work",
            .says = says,
        };
        switch (verb) {
            .edit => |named| try work.edit(named),
            .renew => try work.renew(),
        }
    }

    fn does(f: *Fixture, verb: Verb) !void {
        const a = f.arena.allocator();
        var says: Io.Writer.Allocating = .init(a);
        var diagnostic: tree.Diagnostic = .{};
        errdefer std.debug.print("{s}\n", .{diagnostic.message});
        try f.run(testing.io, a, &says.writer, &diagnostic, verb);
        f.says = says.written();
    }

    fn refused(f: *Fixture, verb: Verb, expected: anyerror, message: []const u8) !void {
        const a = f.arena.allocator();
        var says: Io.Writer.Allocating = .init(a);
        var diagnostic: tree.Diagnostic = .{};
        try expect.failure(expected, f.run(testing.io, a, &says.writer, &diagnostic, verb));
        if (std.mem.find(u8, diagnostic.message, message) == null) {
            std.debug.print("message: {s}\n", .{diagnostic.message});
            return error.TestUnexpectedResult;
        }
    }

    /// Renews with the `nth` rename refused, which has to fail and say `message`.
    fn stopped(f: *Fixture, nth: u32, message: []const u8) !void {
        const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirRename, .n = nth } }, .fault = .{ .fail = error.AccessDenied } }} });
        defer fio.deinit();
        var says: Io.Writer.Discarding = .init(&.{});
        var diagnostic: tree.Diagnostic = .{};
        try expect.failure(error.AccessDenied, f.run(fio.io(), f.arena.allocator(), &says.writer, &diagnostic, .renew));
        try testing.expectEqualStrings(message, diagnostic.message);
    }

    /// `head` and one hunk of a.c, from `was` to `is`, the words around the hunk as given.
    fn patch(f: *Fixture, before: []const u8, was: []const u8, is: []const u8, hunk: []const u8, after: []const u8) ![]const u8 {
        var ids: [2]binary.IdBuffer = undefined;
        return f.arena.allocator().print("{s}{s}index {s}..{s} 100644\n--- a/a.c\n+++ b/a.c\n{s}{s}", .{ before, names, binary.idOf(was, false, &ids[0])[0..7], binary.idOf(is, false, &ids[1])[0..7], hunk, after });
    }
};

test "a patch changed in the middle is written anew with its message, and the ones after it follow" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.does(.{ .edit = "0001-one.patch" });
    try testing.expectEqualStrings("0001-one.patch is laid out in work/tree: edit it there, then renew\n", f.says);
    try testing.expectEqualStrings(try f.lines(&.{.{ 2, "two\n" }}), try f.read("work/tree/a.c"));

    const texts = [_][]const u8{
        try f.lines(&.{}),
        try f.lines(&.{ .{ 1, "0\n1\n" }, .{ 2, "two\n" } }),
        try f.lines(&.{ .{ 1, "0\n1\n" }, .{ 2, "two\n" }, .{ 10, "ten\n" } }),
        try f.lines(&.{ .{ 1, "0\n1\n" }, .{ 2, "two\n" }, .{ 10, "ten\n" }, .{ 20, "20\n21\n" } }),
    };
    try f.write("work/tree/a.c", texts[1]);
    try f.does(.renew);
    try testing.expectEqualStrings("0001-one.patch is written: 1 file changed\n0002-two.patch is written: 1 file changed\n0003-three.patch is written: 1 file changed\nthe series applies\n", f.says);
    // The first without its diffstat, the others a line further down.
    const expected = [_]struct { []const u8, []const u8 }{
        .{ "patches/0001-one.patch", try f.patch(Fixture.head, texts[0], texts[1], "@@ -1,5 +1,6 @@\n+0\n 1\n-2\n+two\n 3\n 4\n 5\n", Fixture.tail) },
        .{ "patches/0002-two.patch", try f.patch("", texts[1], texts[2], "@@ -8,7 +8,7 @@ two\n 7\n 8\n 9\n-10\n+ten\n 11\n 12\n 13\n", "") },
        .{ "patches/0003-three.patch", try f.patch("", texts[2], texts[3], "@@ -19,3 +19,4 @@ ten\n 18\n 19\n 20\n+21\n", "") },
    };
    for (expected) |file| try testing.expectEqualStrings(file[1], try f.read(file[0]));

    // Laid out again and left alone, nothing is written.
    try f.does(.{ .edit = "0002-two.patch" });
    try f.does(.renew);
    try testing.expectEqualStrings("0002-two.patch is as it was\nthe series applies\n", f.says);
    for (expected) |file| try testing.expectEqualStrings(file[1], try f.read(file[0]));
}

test "a patch after the changed one that still applies stays byte for byte" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.does(.{ .edit = "0001-one.patch" });
    try f.write("work/tree/a.c", try f.lines(&.{.{ 2, "TWO\n" }}));
    try f.does(.renew);
    try testing.expectEqualStrings("0001-one.patch is written: 1 file changed\nthe series applies\n", f.says);
    try testing.expectEqualStrings(Fixture.two, try f.read("patches/0002-two.patch"));
    try testing.expectEqualStrings(Fixture.three, try f.read("patches/0003-three.patch"));
}

test "a patch that conflicts stays as it was and is named, laid out without what does not apply, and mended" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.does(.{ .edit = "0001-one.patch" });
    try f.write("work/tree/a.c", try f.lines(&.{ .{ 2, "two\n" }, .{ 10, "X\n" } }));
    try f.does(.renew);
    try testing.expect(std.mem.startsWith(u8, f.says, "0001-one.patch is written: 1 file changed\n0002-two.patch: a.c: hunk 1 `@@ -7,7 +7,7 @@` does not apply at line 7: line 10 is `X`, the patch expects `10`\n0002-two.patch no longer applies"));
    try testing.expectEqualStrings(Fixture.two, try f.read("patches/0002-two.patch"));

    // Named by none, the first that does not apply.
    try f.does(.{ .edit = null });
    try testing.expect(std.mem.startsWith(u8, f.says, "left out: 0002-two.patch: a.c: hunk 1 "));
    try testing.expectEqualStrings(try f.lines(&.{ .{ 2, "two\n" }, .{ 10, "X\n" } }), try f.read("work/tree/a.c"));
    const texts = [_][]const u8{ try f.lines(&.{ .{ 2, "two\n" }, .{ 10, "X\n" } }), try f.lines(&.{ .{ 2, "two\n" }, .{ 10, "ten\n" } }) };
    try f.write("work/tree/a.c", texts[1]);
    try f.does(.renew);
    try testing.expectEqualStrings("0002-two.patch is written: 1 file changed\nthe series applies\n", f.says);
    try testing.expectEqualStrings(try f.patch("", texts[0], texts[1], "@@ -7,7 +7,7 @@ two\n 7\n 8\n 9\n-X\n+ten\n 11\n 12\n 13\n", ""), try f.read("patches/0002-two.patch"));
    try testing.expectEqualStrings(Fixture.three, try f.read("patches/0003-three.patch"));
}

test "a later patch whose whole change the edited one takes over is named, to be deleted" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.does(.{ .edit = "0001-one.patch" });
    try f.write("work/tree/a.c", try f.lines(&.{ .{ 2, "two\n" }, .{ 10, "ten\n" } }));
    try f.does(.renew);
    try testing.expect(std.mem.find(u8, f.says, "the edited tree has all of its change already: delete the patch\n0002-two.patch no longer applies") != null);
}

test "a new patch takes its name's place, with files made, moved and deleted, and bytes that are no text" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/gone.c", "gone\n");
    try f.write("upstream/in/moved.c", "moved\n");
    try f.does(.{ .edit = "0002-use-files.patch" });
    // The tree has the patches before it, and not the one after.
    try testing.expectEqualStrings(try f.lines(&.{ .{ 2, "two\n" }, .{ 10, "ten\n" } }), try f.read("work/tree/a.c"));
    try f.tmp.dir.deleteFile(testing.io, "work/tree/gone.c");
    try f.tmp.dir.deleteTree(testing.io, "work/tree/in");
    try f.write("work/tree/out/moved.c", "moved\n");
    try f.write("work/tree/new.bin", "\x00\x01\x02\x03");
    try f.write("work/tree/empty.h", "");
    try f.does(.renew);
    try testing.expectEqualStrings("0002-use-files.patch is written: 4 files changed\nthe series applies\n", f.says);
    const text = try f.read("patches/0002-use-files.patch");
    const head = "From 0000000000000000000000000000000000000000 Mon Sep 17 00:00:00 2001\nSubject: [PATCH] use files\n\n---\n\n" ++
        "diff --git a/empty.h b/empty.h\nnew file mode 100644\nindex 0000000..e69de29\n" ++
        "diff --git a/gone.c b/gone.c\ndeleted file mode 100644\nindex ";
    try testing.expect(std.mem.startsWith(u8, text, head));
    try testing.expect(std.mem.endsWith(u8, text, "diff --git a/in/moved.c b/out/moved.c\nsimilarity index 100%\nrename from in/moved.c\nrename to out/moved.c\n"));

    // Changed again, its message is kept.
    const mine = try std.mem.replaceOwned(u8, f.arena.allocator(), text, "---\n\n", "Why it is so.\n---\n\n");
    try f.write("patches/0002-use-files.patch", mine);
    try f.does(.{ .edit = "0002-use-files.patch" });
    try f.write("work/tree/empty.h", "full\n");
    try f.does(.renew);
    try testing.expect(std.mem.find(u8, try f.read("patches/0002-use-files.patch"), "Subject: [PATCH] use files\n\nWhy it is so.\n---\n\ndiff --git a/empty.h") != null);
}

test "the same trees make the same bytes on every system" {
    var f: Fixture = try .init();
    defer f.deinit();
    // Bytes deflate finds little in, then the same with some put in, changed and left out.
    var before: [90_000]u8 = undefined;
    var state: u32 = 1;
    for (&before) |*byte| {
        state = state *% 1664525 +% 1013904223;
        byte.* = @truncate(state >> 24);
    }
    const arena = f.arena.allocator();
    const after = try std.mem.concat(arena, u8, &.{ before[0..20_000], "put in\x00", before[20_000..50_001], "\xff", before[50_002..70_000], before[70_100..] });
    try f.write("upstream/data.bin", &before);
    try f.write("upstream/gone.bin", before[0..300]);
    try f.write("upstream/in/moved.c", "moved\n");
    try f.does(.{ .edit = "0002-use-files.patch" });
    try f.write("work/tree/data.bin", after);
    try f.tmp.dir.deleteFile(testing.io, "work/tree/gone.bin");
    try f.tmp.dir.deleteTree(testing.io, "work/tree/in");
    try f.write("work/tree/in.c/moved.c", "moved\n");
    try f.write("work/tree/in-data.bin", before[100..1_000]);
    try f.write("work/tree/Z.h", "upper case comes first\n");
    try f.does(.renew);
    const text = try f.read("patches/0002-use-files.patch");
    try testing.expect(std.mem.find(u8, text, "\ndelta ") != null and std.mem.find(u8, text, "\nliteral ") != null);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    // Every system's run compares with this one. Another Zig's deflate may write other bytes: then
    // it is taken anew, once.
    try testing.expectEqualStrings("3b90a584c3dc8107ee1ba785d01f5bec7a3e7540a83b2813d03ed2859e98d167", &std.fmt.bytesToHex(digest, .lower));
}

test "work in the tree is never written over, nor taken for a patch it is not" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.refused(.renew, error.NothingToEdit, "no patch is laid out in work");
    try f.refused(.{ .edit = null }, error.NothingToEdit, "every patch applies: name the one to edit");
    for ([_][]const u8{ "0001-one", "a/b.patch", "c:x.patch", "x\\y.patch", "x\ny.patch" }) |name| try f.refused(.{ .edit = name }, error.BadPatchName, "is no name of a patch");

    try f.does(.{ .edit = "0002-two.patch" });
    try f.write("work/tree/a.c", "mine\n");
    try f.refused(.{ .edit = "0001-one.patch" }, error.UnrenewedChanges, "work/tree holds changes to 0002-two.patch that no patch has");
    try testing.expectEqualStrings("mine\n", try f.read("work/tree/a.c"));
    // The tree before the patch is another by now.
    try f.write("upstream/b.c", "b\n");
    try f.refused(.renew, error.BaseChanged, "the upstream or a patch before 0002-two.patch is not what it was");
    try f.tmp.dir.deleteFile(testing.io, "upstream/b.c");
    try f.write("work/tree/a.c", try f.lines(&.{.{ 2, "two\n" }}));
    try f.refused(.renew, error.NoChange, "the tree is what it is without 0002-two.patch");
    try testing.expectEqualStrings(Fixture.two, try f.read("patches/0002-two.patch"));
    try f.tmp.dir.deleteFile(testing.io, "work/editing");
    try f.refused(.{ .edit = "0001-one.patch" }, error.UnrenewedChanges, "no record beside it says what it is of");
    // Deleted, another is laid out.
    try f.tmp.dir.deleteTree(testing.io, "work/tree");
    try f.does(.{ .edit = "0001-one.patch" });
}

test "a patch before the one to edit has to apply, and one of several mails is not written anew" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/a.c", try f.lines(&.{.{ 2, "deux\n" }}));
    try f.refused(.{ .edit = "0003-three.patch" }, error.HunkFailed, "0001-one.patch: a.c: hunk 1 ");
    try f.write("upstream/a.c", try f.lines(&.{}));
    const other = try std.mem.replaceOwned(u8, f.arena.allocator(), Fixture.one, "a.c", "b.c");
    try f.write("upstream/b.c", try f.lines(&.{}));
    try f.write("patches/0001-one.patch", try std.mem.concat(f.arena.allocator(), u8, &.{ Fixture.one, other }));
    try f.does(.{ .edit = "0001-one.patch" });
    try f.write("work/tree/a.c", "mine\n");
    try f.refused(.renew, error.BadPatchName, "0001-one.patch holds 2 mails");
}

test "renewed patches that cannot be written whole leave the series as it was" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.does(.{ .edit = "0001-one.patch" });
    try f.write("work/tree/a.c", try f.lines(&.{.{ 2, "TWO\n" }}));
    try f.stopped(1, "the renewed patches cannot be written in work");
    try testing.expectEqualStrings(Fixture.one, try f.read("patches/0001-one.patch"));
    try f.does(.renew);
    try testing.expectEqualStrings("0001-one.patch is written: 1 file changed\nthe series applies\n", f.says);
    try testing.expect(std.mem.find(u8, try f.read("patches/0001-one.patch"), "+TWO\n") != null);
}

test "a renewing stopped between two patches is finished by the next step, whichever it is" {
    for ([_]Fixture.Verb{ .renew, .{ .edit = "0003-three.patch" } }) |verb| {
        var f: Fixture = try .init();
        defer f.deinit();
        try f.does(.{ .edit = "0001-one.patch" });
        try f.write("work/tree/a.c", try f.lines(&.{ .{ 1, "0\n1\n" }, .{ 2, "two\n" } }));
        // The folder is given its last name, the first patch is moved, and the second is not.
        try f.stopped(3, "0002-two.patch is written, and cannot be put in the series: the next edit or renew puts it there");
        try testing.expect(std.mem.find(u8, try f.read("patches/0001-one.patch"), "+0\n") != null);
        try testing.expectEqualStrings(Fixture.two, try f.read("patches/0002-two.patch"));

        try f.does(verb);
        const done = "a renewing that was cut short is finished: its patches are in the series\n";
        try testing.expectEqualStrings(if (verb == .renew) done ++ "0001-one.patch is as it was\nthe series applies\n" else done ++ "0003-three.patch is laid out in work/tree: edit it there, then renew\n", f.says);
        try testing.expect(std.mem.find(u8, try f.read("patches/0002-two.patch"), "@@ -8,7 +8,7 @@") != null);
        try testing.expect(std.mem.find(u8, try f.read("patches/0003-three.patch"), "@@ -19,3 +19,4 @@") != null);
        try expect.failure(error.FileNotFound, f.tmp.dir.statFile(testing.io, "work/renewed", .{}));
    }
}

test "the folder names no patch out of the series" {
    var f: Fixture = try .init();
    defer f.deinit();
    const digest: [64]u8 = @splat('0');
    try f.write("work/editing", try f.arena.allocator().print("patch ../0001-one.patch\nbefore {s}\ntree {s}\n", .{ &digest, &digest }));
    try f.refused(.renew, error.NothingToEdit, "no patch is laid out in work");
    try f.write("work/renewed/notes.txt", "mine\n");
    try f.refused(.renew, error.BadPatchName, "notes.txt in work/renewed is no patch");
    try testing.expectEqualStrings("mine\n", try f.read("work/renewed/notes.txt"));
}

test "after a moved pin, a hunk whose lines stand at one other place is put there and said, in every patch" {
    var f: Fixture = try .init();
    defer f.deinit();
    const texts = [_][]const u8{
        try f.lines(&.{.{ 1, "0\n1\n" }}),
        try f.lines(&.{ .{ 1, "0\n1\n" }, .{ 2, "two\n" } }),
        try f.lines(&.{ .{ 1, "0\n1\n" }, .{ 2, "two\n" }, .{ 10, "ten\n" } }),
        try f.lines(&.{ .{ 1, "0\n1\n" }, .{ 2, "two\n" }, .{ 10, "ten\n" }, .{ 20, "20\n21\n" } }),
    };
    try f.write("upstream/a.c", texts[0]);
    try f.does(.{ .edit = null });
    try testing.expectEqualStrings("moved: 0001-one.patch: a.c: hunk 1 `@@ -1,5 +1,5 @@` does not apply at line 1: line 1 is `0`, the patch expects `1`; the lines it expects stand at line 2\n" ++
        "0001-one.patch is laid out in work/tree: edit it there, then renew\n", f.says);
    try testing.expectEqualStrings(texts[1], try f.read("work/tree/a.c"));
    try f.does(.renew);
    try testing.expectEqualStrings("0001-one.patch is written: 1 file changed\n" ++
        "moved: 0002-two.patch: a.c: hunk 1 `@@ -7,7 +7,7 @@` does not apply at line 7: line 7 is `6`, the patch expects `7`; the lines it expects stand at line 8\n" ++
        "0002-two.patch is written: 1 file changed\n" ++
        "moved: 0003-three.patch: a.c: hunk 1 `@@ -18,3 +18,4 @@` does not apply at line 18: line 18 is `17`, the patch expects `18`; the lines it expects stand at line 19\n" ++
        "0003-three.patch is written: 1 file changed\nthe series applies\n", f.says);
    for ([_]struct { []const u8, []const u8 }{
        .{ "patches/0001-one.patch", try f.patch(Fixture.head, texts[0], texts[1], "@@ -1,6 +1,6 @@\n 0\n 1\n-2\n+two\n 3\n 4\n 5\n", Fixture.tail) },
        .{ "patches/0002-two.patch", try f.patch("", texts[1], texts[2], "@@ -8,7 +8,7 @@ two\n 7\n 8\n 9\n-10\n+ten\n 11\n 12\n 13\n", "") },
        .{ "patches/0003-three.patch", try f.patch("", texts[2], texts[3], "@@ -19,3 +19,4 @@ ten\n 18\n 19\n 20\n+21\n", "") },
    }) |file| try testing.expectEqualStrings(file[1], try f.read(file[0]));
}

test "a hunk whose lines stand at two places, or out of the order of the others, is left to be made by hand" {
    var f: Fixture = try .init();
    defer f.deinit();
    const text = try std.mem.concat(f.arena.allocator(), u8, &.{ try f.lines(&.{.{ 6, "6\n6.5\n" }}), "7\n8\n9\n10\n11\n12\n13\n" });
    try f.write("upstream/a.c", text);
    try f.does(.{ .edit = null });
    try testing.expect(std.mem.startsWith(u8, f.says, "left out: 0002-two.patch: a.c: hunk 1 `@@ -7,7 +7,7 @@` does not apply at line 7: line 7 is `6.5`, the patch expects `7`; the lines it expects stand at 2 places, line 8 the nearest\n"));
    try testing.expectEqualStrings(try std.mem.replaceOwned(u8, f.arena.allocator(), text, "\n2\n", "\ntwo\n"), try f.read("work/tree/a.c"));

    // The first hunk's lines stand below the second's, which applies where it says.
    try f.write("upstream/a.c", "a\nb\nc\nd\ne\nf\ng\nh\nX\nY\n");
    try f.write("patches/0001-one.patch", Fixture.names ++ "--- a/a.c\n+++ b/a.c\n@@ -1,2 +1,2 @@\n X\n-Y\n+y\n@@ -5,3 +5,3 @@\n e\n-f\n+F\n g\n");
    try f.does(.{ .edit = null });
    try testing.expect(std.mem.startsWith(u8, f.says, "left out: 0001-one.patch: a.c: hunk 1 "));
    try testing.expectEqualStrings("a\nb\nc\nd\ne\nF\ng\nh\nX\nY\n", try f.read("work/tree/a.c"));
}

test "memory that runs out while a patch is laid out or renewed is said" {
    var f: Fixture = try .init();
    defer f.deinit();
    const one = struct {
        /// Each run begins as the first did: what one before it wrote is undone.
        fn one(gpa: std.mem.Allocator, fixture: *Fixture, verb: Fixture.Verb) !void {
            switch (verb) {
                .edit => try fixture.tmp.dir.deleteTree(testing.io, "work"),
                .renew => {
                    for ([_][]const u8{ "work/renewing", "work/renewed" }) |path| try fixture.tmp.dir.deleteTree(testing.io, path);
                    try fixture.write("patches/0001-one.patch", Fixture.one);
                    try fixture.write("patches/0002-two.patch", Fixture.two);
                    try fixture.write("patches/0003-three.patch", Fixture.three);
                },
            }
            var says: Io.Writer.Discarding = .init(&.{});
            var diagnostic: tree.Diagnostic = .{};
            defer gpa.free(diagnostic.message);
            try fixture.run(testing.io, gpa, &says.writer, &diagnostic, verb);
        }
    }.one;
    try testing.checkAllAllocationFailures(testing.allocator, one, .{ &f, Fixture.Verb{ .edit = "0001-one.patch" } });
    // The last of them ran out of memory: lay it out for the renewing.
    try f.does(.{ .edit = "0001-one.patch" });
    const edited = try f.lines(&.{ .{ 1, "0\n1\n" }, .{ 2, "two\n" } });
    try f.write("work/tree/a.c", edited);
    try testing.checkAllAllocationFailures(testing.allocator, one, .{ &f, Fixture.Verb.renew });
    try testing.expectEqualStrings(edited, try f.read("work/tree/a.c"));
}
