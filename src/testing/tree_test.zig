//! The patched tree: the upstream copied whole, each patch applied exactly, byte
//! for byte, and every refusal naming the patch, the file and the hunk.

const std = @import("std");
const builtin = @import("builtin");
const shakedown = @import("shakedown");
const tree = @import("../tree.zig");
const testing = std.testing;
const expect = @import("shakedown").expect;
const Io = std.Io;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8,

    fn init() !Fixture {
        var f: Fixture = .{ .arena = .init(testing.allocator), .tmp = testing.tmpDir(.{}), .root = undefined };
        f.root = try f.tmp.dir.realPathFileAlloc(testing.io, ".", f.arena.allocator());
        try f.tmp.dir.createDirPath(testing.io, "upstream");
        try f.tmp.dir.createDirPath(testing.io, "patches");
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
        f.arena.deinit();
    }

    fn write(f: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.Io.Dir.path.dirname(path)) |parent| try f.tmp.dir.createDirPath(testing.io, parent);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn read(f: *Fixture, path: []const u8) ![]const u8 {
        return f.tmp.dir.readFileAlloc(testing.io, path, f.arena.allocator(), .limited(1 << 20));
    }

    /// What the owner of the file at `path` may do with it.
    fn ownerMode(f: *Fixture, path: []const u8) !u32 {
        return (try f.tmp.dir.statFile(testing.io, path, .{})).permissions.toMode() & 0o700;
    }

    /// Makes `out` from the upstream and the patches named, in that order.
    fn make(f: *Fixture, io: Io, names: []const []const u8, diagnostic: *tree.Diagnostic) !void {
        const a = f.arena.allocator();
        var paths: std.ArrayList([]const u8) = .empty;
        for (names) |name| try paths.append(a, try std.Io.Dir.path.join(a, &.{ f.root, "patches", name }));
        try f.tmp.dir.deleteTree(testing.io, "out");
        var upstream = try f.tmp.dir.openDir(testing.io, "upstream", .{ .iterate = true });
        defer upstream.close(testing.io);
        var out = try f.tmp.dir.createDirPathOpen(testing.io, "out", .{});
        defer out.close(testing.io);
        try tree.make(io, a, upstream, out, paths.items, diagnostic);
    }

    fn refused(f: *Fixture, names: []const []const u8, expected: anyerror, message: []const u8) !void {
        var diagnostic: tree.Diagnostic = .{};
        try expect.failure(expected, f.make(testing.io, names, &diagnostic));
        if (!std.mem.eql(u8, diagnostic.message, message)) {
            std.debug.print("message: {s}\n", .{diagnostic.message});
            return error.TestUnexpectedResult;
        }
    }
};

test "the upstream is copied whole and the series applied in order, each patch over the one before" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/lib.c", "int f(void) {\n    return 1;\n}\n");
    try f.write("upstream/include/lib.h", "int f(void);\n");
    try f.write("patches/0001-two.patch", "diff --git a/lib.c b/lib.c\n--- a/lib.c\n+++ b/lib.c\n@@ -1,3 +1,3 @@\n int f(void) {\n-    return 1;\n+    return 2;\n }\n");
    try f.write("patches/0002-g.patch", "diff --git a/lib.c b/lib.c\n--- a/lib.c\n+++ b/lib.c\n@@ -1,3 +1,4 @@\n int f(void) {\n     return 2;\n }\n+int g(void);\n");
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{ "0001-two.patch", "0002-g.patch" }, &diagnostic);
    try testing.expectEqualStrings("int f(void) {\n    return 2;\n}\nint g(void);\n", try f.read("out/lib.c"));
    try testing.expectEqualStrings("int f(void);\n", try f.read("out/include/lib.h"));
    // The upstream itself is untouched.
    try testing.expectEqualStrings("int f(void) {\n    return 1;\n}\n", try f.read("upstream/lib.c"));
}

test "a CRLF upstream stays CRLF: the patch's carriage returns match and are written as they are" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/w.c", "one\r\ntwo\r\nthree\r\n");
    try f.write("patches/0001.patch", "--- a/w.c\n+++ b/w.c\n@@ -1,3 +1,3 @@\n one\r\n-two\r\n+TWO\r\n three\r\n");
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{"0001.patch"}, &diagnostic);
    try testing.expectEqualStrings("one\r\nTWO\r\nthree\r\n", try f.read("out/w.c"));
    // The same patch with its carriage returns translated away, as a text checkout makes it.
    try f.write("patches/0002.patch", "--- a/w.c\n+++ b/w.c\n@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three\n");
    try f.refused(&.{"0002.patch"}, error.HunkFailed, "0002.patch: w.c: hunk 1 `@@ -1,3 +1,3 @@` does not apply at line 1: line 1 is `one\\r`, the patch expects `one` (their line endings differ: keep the patch as git wrote it, `*.patch -text` in .gitattributes)");
}

test "a hunk applies only where it says: moved lines and changed context are refused, never fuzzed or offset" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/n.txt", "zero\none\ntwo\nthree\n");
    // The lines are one further down: GNU patch would apply it at an offset of 1.
    try f.write("patches/moved.patch", "--- a/n.txt\n+++ b/n.txt\n@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three\n");
    try f.refused(&.{"moved.patch"}, error.HunkFailed, "moved.patch: n.txt: hunk 1 `@@ -1,3 +1,3 @@` does not apply at line 1: line 1 is `zero`, the patch expects `one`");
    // A context line upstream changed: GNU patch would apply it with a fuzz of 1.
    try f.write("patches/stale.patch", "--- a/n.txt\n+++ b/n.txt\n@@ -2,3 +2,3 @@\n one\n-two\n+TWO\n 3\n");
    try f.refused(&.{"stale.patch"}, error.HunkFailed, "stale.patch: n.txt: hunk 1 `@@ -2,3 +2,3 @@` does not apply at line 2: line 4 is `three`, the patch expects `3`");
}

test "a hunk applies at its line however much context it has at each end; one that ends at the file's end applies only there" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/n.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n");
    // Four lines of context before the change and one after, as `git format-patch -W` writes
    // a change near a function's end, and then one before and three after.
    try f.write("patches/w.patch", "--- a/n.txt\n+++ b/n.txt\n@@ -1,6 +1,6 @@\n 1\n 2\n 3\n 4\n-5\n+five\n 6\n@@ -7,4 +7,5 @@\n 7\n+seven and a half\n 8\n 9\n 10\n");
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{"w.patch"}, &diagnostic);
    try testing.expectEqualStrings("1\n2\n3\n4\nfive\n6\n7\nseven and a half\n8\n9\n10\n", try f.read("out/n.txt"));

    try f.write("patches/end.patch", "--- a/n.txt\n+++ b/n.txt\n@@ -7,3 +7,4 @@\n 7\n 8\n 9\n+after\n");
    try f.refused(&.{"end.patch"}, error.HunkFailed, "end.patch: n.txt: hunk 1 `@@ -7,3 +7,4 @@` does not apply at line 7: the patch expects the file to end after line 9");
    try f.write("patches/newline.patch", "--- a/n.txt\n+++ b/n.txt\n@@ -9,2 +9,2 @@\n 9\n-10\n\\ No newline at end of file\n+ten\n");
    try f.refused(&.{"newline.patch"}, error.HunkFailed, "newline.patch: n.txt: hunk 1 `@@ -9,2 +9,2 @@` does not apply at line 9: line 10 is `10` with a newline at its end, the patch expects none");
    try f.write("patches/overlap.patch", "--- a/n.txt\n+++ b/n.txt\n@@ -1,2 +1,2 @@\n-1\n+one\n 2\n@@ -2,2 +2,2 @@\n 2\n-3\n+three\n");
    try f.refused(&.{"overlap.patch"}, error.HunkFailed, "overlap.patch: n.txt: hunk 2 `@@ -2,2 +2,2 @@` does not apply at line 2: a hunk before it goes past that line");
}

test "a hunk that replaces a whole file applies only while the file has no more lines" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/v.h", "1\n");
    try f.write("upstream/grown.h", "1\nnew\n");
    try f.write("upstream/n.txt", "1\n2\n3\n4\n");
    try f.write("patches/v.patch", "--- a/v.h\n+++ b/v.h\n@@ -1 +1 @@\n-1\n+2\n");
    // Written with no context, the first of two hunks replaces no file.
    try f.write("patches/bare.patch", "--- a/n.txt\n+++ b/n.txt\n@@ -1 +1 @@\n-1\n+one\n@@ -3 +3 @@\n-3\n+three\n");
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{ "v.patch", "bare.patch" }, &diagnostic);
    try testing.expectEqualStrings("2\n", try f.read("out/v.h"));
    try testing.expectEqualStrings("one\n2\nthree\n4\n", try f.read("out/n.txt"));

    try f.write("patches/grown.patch", "--- a/grown.h\n+++ b/grown.h\n@@ -1 +1 @@\n-1\n+2\n");
    try f.refused(&.{"grown.patch"}, error.HunkFailed, "grown.patch: grown.h: hunk 1 `@@ -1,1 +1,1 @@` does not apply at line 1: the patch expects the file to end after line 1");
}

test "a hunk that removes nothing and has no context applies only after the line it names" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/n.txt", "1\n2\n");
    try f.write("upstream/empty.h", "");
    try f.write("upstream/cut.txt", "1\n2");
    try f.write("patches/at.patch", "--- a/n.txt\n+++ b/n.txt\n@@ -1,0 +2 @@\n+1.5\n@@ -2,0 +4 @@\n+3\n--- a/empty.h\n+++ b/empty.h\n@@ -0,0 +1 @@\n+int h(void);\n");
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{"at.patch"}, &diagnostic);
    try testing.expectEqualStrings("1\n1.5\n2\n3\n", try f.read("out/n.txt"));
    try testing.expectEqualStrings("int h(void);\n", try f.read("out/empty.h"));

    try f.write("patches/past.patch", "--- a/n.txt\n+++ b/n.txt\n@@ -100,0 +101 @@\n+z\n");
    try f.refused(&.{"past.patch"}, error.HunkFailed, "past.patch: n.txt: hunk 1 `@@ -100,0 +101,1 @@` does not apply at line 100: the file ends after line 2");
    try f.write("patches/filled.patch", "--- a/n.txt\n+++ b/n.txt\n@@ -0,0 +1 @@\n+a\n");
    try f.refused(&.{"filled.patch"}, error.HunkFailed, "filled.patch: n.txt: hunk 1 `@@ -0,0 +1,1 @@` does not apply at line 0: the patch expects the file to be empty");
    try f.write("patches/cut.patch", "--- a/cut.txt\n+++ b/cut.txt\n@@ -2,0 +3 @@\n+3\n");
    try f.refused(&.{"cut.patch"}, error.HunkFailed, "cut.patch: cut.txt: hunk 1 `@@ -2,0 +3,1 @@` does not apply at line 2: it writes a line after one with no newline at its end");
}

test "files are created, deleted, renamed and copied; a created file the tree holds, a missing one and a partial deletion are refused" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/a.c", "a\n");
    try f.write("upstream/b.c", "b\n");
    try f.write("upstream/gone.c", "gone\n");
    try f.write("patches/0001.patch",
        \\diff --git a/new/n.h b/new/n.h
        \\new file mode 100644
        \\--- /dev/null
        \\+++ b/new/n.h
        \\@@ -0,0 +1 @@
        \\+#define N 1
        \\diff --git a/gone.c b/gone.c
        \\deleted file mode 100644
        \\--- a/gone.c
        \\+++ /dev/null
        \\@@ -1 +0,0 @@
        \\-gone
        \\diff --git a/a.c b/moved/a.c
        \\similarity index 100%
        \\rename from a.c
        \\rename to moved/a.c
        \\diff --git a/b.c b/c.c
        \\similarity index 50%
        \\copy from b.c
        \\copy to c.c
        \\--- a/b.c
        \\+++ b/c.c
        \\@@ -1 +1 @@
        \\-b
        \\+c
        \\
    );
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{"0001.patch"}, &diagnostic);
    try testing.expectEqualStrings("#define N 1\n", try f.read("out/new/n.h"));
    try testing.expectEqualStrings("a\n", try f.read("out/moved/a.c"));
    try testing.expectEqualStrings("b\n", try f.read("out/b.c"));
    try testing.expectEqualStrings("c\n", try f.read("out/c.c"));
    try expect.failure(error.FileNotFound, f.read("out/gone.c"));
    try expect.failure(error.FileNotFound, f.read("out/a.c"));

    try f.write("patches/exists.patch", "--- /dev/null\n+++ b/a.c\n@@ -0,0 +1 @@\n+again\n");
    try f.refused(&.{"exists.patch"}, error.FileExists, "exists.patch: a.c is in the tree already, and the patch makes it");
    try f.write("patches/missing.patch", "--- a/nowhere.c\n+++ b/nowhere.c\n@@ -1 +1 @@\n-a\n+b\n");
    try f.refused(&.{"missing.patch"}, error.MissingFile, "missing.patch: nowhere.c is not in the tree");
    try f.write("patches/binary.patch", "diff --git a/x.png b/x.png\nBinary files a/x.png and b/x.png differ\n");
    try f.refused(&.{"binary.patch"}, error.BinaryChange, "binary.patch: Binary files a/x.png and b/x.png differ: a binary change; only text hunks are applied");
}

test "a patch's changes read the tree as it was before the patch, whatever their order" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/a.c", "one\n");
    try f.write("upstream/x.c", "x\n");
    try f.write("upstream/y.c", "y\n");
    // git writes a file's change before a copy made of what it was, and two files that
    // change places as two renames.
    try f.write("patches/0001.patch",
        \\diff --git a/a.c b/a.c
        \\--- a/a.c
        \\+++ b/a.c
        \\@@ -1 +1 @@
        \\-one
        \\+two
        \\diff --git a/a.c b/c.c
        \\similarity index 100%
        \\copy from a.c
        \\copy to c.c
        \\diff --git a/a.c b/d.c
        \\similarity index 50%
        \\copy from a.c
        \\copy to d.c
        \\--- a/a.c
        \\+++ b/d.c
        \\@@ -1 +1,2 @@
        \\ one
        \\+and more
        \\diff --git a/y.c b/x.c
        \\similarity index 100%
        \\rename from y.c
        \\rename to x.c
        \\diff --git a/x.c b/y.c
        \\similarity index 100%
        \\rename from x.c
        \\rename to y.c
        \\
    );
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{"0001.patch"}, &diagnostic);
    try testing.expectEqualStrings("two\n", try f.read("out/a.c"));
    try testing.expectEqualStrings("one\n", try f.read("out/c.c"));
    try testing.expectEqualStrings("one\nand more\n", try f.read("out/d.c"));
    try testing.expectEqualStrings("y\n", try f.read("out/x.c"));
    try testing.expectEqualStrings("x\n", try f.read("out/y.c"));
}

test "a directory whose last file a patch deletes or moves goes with it, and a file may take its name" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/cfg/a.h", "a\n");
    try f.write("upstream/deep/er/b.h", "b\n");
    try f.write("upstream/src/c.c", "c\n");
    try f.write("upstream/src/d.c", "d\n");
    try f.write("patches/deleted.patch",
        \\diff --git a/cfg b/cfg
        \\new file mode 100644
        \\--- /dev/null
        \\+++ b/cfg
        \\@@ -0,0 +1 @@
        \\+one file
        \\diff --git a/cfg/a.h b/cfg/a.h
        \\deleted file mode 100644
        \\--- a/cfg/a.h
        \\+++ /dev/null
        \\@@ -1 +0,0 @@
        \\-a
        \\diff --git a/src/c.c b/src/c.c
        \\deleted file mode 100644
        \\--- a/src/c.c
        \\+++ /dev/null
        \\@@ -1 +0,0 @@
        \\-c
        \\
    );
    try f.write("patches/moved.patch", "diff --git a/deep/er/b.h b/deep\nsimilarity index 100%\nrename from deep/er/b.h\nrename to deep\n");
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{ "deleted.patch", "moved.patch" }, &diagnostic);
    try testing.expectEqualStrings("one file\n", try f.read("out/cfg"));
    try testing.expectEqualStrings("b\n", try f.read("out/deep"));
    try testing.expectEqualStrings("d\n", try f.read("out/src/d.c"));
    // A directory that still holds a file keeps its name.
    try f.write("patches/held.patch", "diff --git a/src/c.c b/src\nsimilarity index 100%\nrename from src/c.c\nrename to src\n");
    try f.refused(&.{"held.patch"}, error.FileExists, "held.patch: src is in the tree already, and the patch makes it");
}

test "a directory that is a file in the tree is refused by the names of the patch and the file in it" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/docs", "a file\n");
    for ([_][]const u8{ "docs/x.md", "docs/more/x.md" }) |path| {
        const a = f.arena.allocator();
        try f.write("patches/makes.patch", try a.print("--- /dev/null\n+++ b/{s}\n@@ -0,0 +1 @@\n+x\n", .{path}));
        try f.refused(&.{"makes.patch"}, error.FileExists, try a.print("makes.patch: a directory of {s} is a file or a link in the tree", .{path}));
        try f.write("patches/changes.patch", try a.print("--- a/{s}\n+++ b/{s}\n@@ -1 +1 @@\n-x\n+y\n", .{ path, path }));
        try f.refused(&.{"changes.patch"}, error.MissingFile, try a.print("changes.patch: {s} is not in the tree", .{path}));
    }
}

test "a rename that changes only the case of a name leaves one file, by its new name" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/Foo.h", "int f(void);\n");
    try f.write("patches/0001.patch", "diff --git a/Foo.h b/foo.h\nsimilarity index 100%\nrename from Foo.h\nrename to foo.h\n");
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{"0001.patch"}, &diagnostic);
    try testing.expectEqualStrings("int f(void);\n", try f.read("out/foo.h"));
    var out = try f.tmp.dir.openDir(testing.io, "out", .{ .iterate = true });
    defer out.close(testing.io);
    var entries = out.iterate();
    try testing.expectEqualStrings("foo.h", (try entries.next(testing.io)).?.name);
    try testing.expect(try entries.next(testing.io) == null);
}

test "a read-only upstream is patched, and a changed file keeps its permissions" {
    if (comptime !Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/lib.c", "one\n");
    try f.write("upstream/configure", "one\n");
    try f.tmp.dir.setFilePermissions(testing.io, "upstream/lib.c", .fromMode(0o444), .{});
    try f.tmp.dir.setFilePermissions(testing.io, "upstream/configure", .fromMode(0o500), .{});
    try f.write("patches/0001.patch", "--- a/lib.c\n+++ b/lib.c\n@@ -1 +1 @@\n-one\n+two\n--- a/configure\n+++ b/configure\n@@ -1 +1 @@\n-one\n+two\n");
    // Each patch writes over the one before.
    try f.write("patches/0002.patch", "--- a/lib.c\n+++ b/lib.c\n@@ -1 +1 @@\n-two\n+three\n");
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{ "0001.patch", "0002.patch" }, &diagnostic);
    try testing.expectEqualStrings("three\n", try f.read("out/lib.c"));
    try testing.expectEqualStrings("two\n", try f.read("out/configure"));
    try expect.equal(0o400, try f.ownerMode("out/lib.c"));
    try expect.equal(0o500, try f.ownerMode("out/configure"));
}

test "a file created with an executable's mode is executable, and one renamed or copied is as its source is" {
    if (comptime !Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/configure", "one\n");
    try f.write("upstream/plain.c", "one\n");
    try f.tmp.dir.setFilePermissions(testing.io, "upstream/configure", .fromMode(0o755), .{});
    try f.write("patches/0001.patch",
        \\diff --git a/gen.sh b/gen.sh
        \\new file mode 100755
        \\--- /dev/null
        \\+++ b/gen.sh
        \\@@ -0,0 +1 @@
        \\+gen
        \\diff --git a/empty.sh b/empty.sh
        \\new file mode 100755
        \\diff --git a/new.c b/new.c
        \\new file mode 100644
        \\--- /dev/null
        \\+++ b/new.c
        \\@@ -0,0 +1 @@
        \\+new
        \\diff --git a/configure b/copied
        \\similarity index 100%
        \\copy from configure
        \\copy to copied
        \\diff --git a/configure b/moved
        \\similarity index 50%
        \\rename from configure
        \\rename to moved
        \\--- a/configure
        \\+++ b/moved
        \\@@ -1 +1 @@
        \\-one
        \\+two
        \\diff --git a/plain.c b/plain2.c
        \\similarity index 100%
        \\rename from plain.c
        \\rename to plain2.c
        \\
    );
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{"0001.patch"}, &diagnostic);
    for ([_][]const u8{ "out/gen.sh", "out/empty.sh", "out/copied", "out/moved" }) |path| try expect.equal(0o700, try f.ownerMode(path));
    for ([_][]const u8{ "out/new.c", "out/plain2.c" }) |path| try expect.equal(0o600, try f.ownerMode(path));
}

test "the upstream's links are copied as links; one out of the tree and a patch that changes one are refused" {
    // Windows makes a link only for a privileged user.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/lib.c", "one\n");
    try f.write("upstream/src/include/lib.h", "int f(void);\n");
    const links = [_]struct { path: []const u8, target: []const u8 }{
        .{ .path = "link.c", .target = "lib.c" },
        .{ .path = "include", .target = "src/include" },
        .{ .path = "src/up.c", .target = "../lib.c" },
        .{ .path = "dangling", .target = "./nowhere" },
    };
    for (links) |link| try f.tmp.dir.symLink(testing.io, link.target, try f.arena.allocator().print("upstream/{s}", .{link.path}), .{});
    try f.write("patches/0001.patch", "--- a/lib.c\n+++ b/lib.c\n@@ -1 +1 @@\n-one\n+two\n");
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{"0001.patch"}, &diagnostic);
    for (links) |link| {
        var buffer: [64]u8 = undefined;
        const target = buffer[0..try f.tmp.dir.readLink(testing.io, try f.arena.allocator().print("out/{s}", .{link.path}), &buffer)];
        try testing.expectEqualStrings(link.target, target);
    }
    // A link in the tree reads the tree's file, as the patch leaves it.
    try testing.expectEqualStrings("two\n", try f.read("out/link.c"));
    try testing.expectEqualStrings("two\n", try f.read("out/src/up.c"));
    try testing.expectEqualStrings("int f(void);\n", try f.read("out/include/lib.h"));

    try f.write("patches/link.patch", "diff --git a/link.c b/moved.c\nsimilarity index 100%\nrename from link.c\nrename to moved.c\n");
    try f.refused(&.{"link.patch"}, error.UnsupportedEntry, "link.patch: link.c is a sym_link in the tree: only files are changed");
    try f.write("patches/under.patch", "--- /dev/null\n+++ b/include/new.h\n@@ -0,0 +1 @@\n+int g(void);\n");
    try f.refused(&.{"under.patch"}, error.FileExists, "under.patch: a directory of include/new.h is a file or a link in the tree");
    for ([_][]const u8{ "/etc/hosts", "../../out.c", "include/../../out.c", "../src/../../out.c" }) |target| {
        try f.tmp.dir.symLink(testing.io, target, "upstream/src/away.c", .{});
        try f.refused(&.{"0001.patch"}, error.UnsupportedEntry, try f.arena.allocator().print("src/away.c in the upstream links to {s}: a link is copied when its target is inside the tree", .{target}));
        try f.tmp.dir.deleteFile(testing.io, "upstream/src/away.c");
    }
}

test "a fault while the tree is copied or written is returned and names what it was at, never a tree that is not the upstream's" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/src/lib.c", "int f(void) {\n    return 1;\n}\n");
    try f.write("patches/0001.patch", "--- a/src/lib.c\n+++ b/src/lib.c\n@@ -1,3 +1,3 @@\n int f(void) {\n-    return 1;\n+    return 2;\n }\n");
    const faults = [_]std.meta.Elem(@FieldType(shakedown.FaultIo.Options, "plan")){
        .{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1 } }, .fault = .{ .fail = error.AccessDenied } },
        .{ .at = .{ .nth = .{ .call = .dirCreateFile, .n = 1 } }, .fault = .{ .fail = error.NoSpaceLeft } },
        .{ .at = .{ .nth = .{ .call = .fileWriteFileStreaming, .n = 1 } }, .fault = .{ .fail = error.NoSpaceLeft } },
        .{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .fail = error.InputOutput } },
    };
    for (faults) |step| {
        const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{step} });
        defer fio.deinit();
        var diagnostic: tree.Diagnostic = .{};
        if (f.make(fio.io(), &.{"0001.patch"}, &diagnostic)) |_| {
            // A fault the run never reached leaves the tree whole and patched.
            try expect.equal(0, fio.fired().len);
            try testing.expectEqualStrings("int f(void) {\n    return 2;\n}\n", try f.read("out/src/lib.c"));
        } else |err| {
            try testing.expect(fio.fired().len != 0);
            try testing.expect(err != error.HunkFailed);
            const named = for ([_][]const u8{ "lib.c", "0001.patch" }) |file| {
                if (std.mem.find(u8, diagnostic.message, file) != null) break true;
            } else false;
            try testing.expect(named);
        }
    }
}
