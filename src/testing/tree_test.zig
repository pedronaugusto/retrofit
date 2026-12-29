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

    /// What everyone may do with the file at `path`.
    fn mode(f: *Fixture, path: []const u8) !std.posix.mode_t {
        return (try f.tmp.dir.statFile(testing.io, path, .{})).permissions.toMode() & 0o777;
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
    try f.refused(&.{"moved.patch"}, error.HunkFailed, "moved.patch: n.txt: hunk 1 `@@ -1,3 +1,3 @@` does not apply at line 1: line 1 is `zero`, the patch expects `one`; the lines it expects stand at line 2");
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
    try f.refused(&.{"binary.patch"}, error.BinaryChange, "binary.patch: Binary files a/x.png and b/x.png differ: a binary change without its data: `git format-patch` and `git diff --binary` write it");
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

test "a file is 0755 or 0644, by its first bytes, by its patch or by the file it was, whatever the upstream's permissions" {
    if (comptime !Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var f: Fixture = try .init();
    defer f.deinit();
    const files = [_]struct { path: []const u8, data: []const u8, was: std.posix.mode_t, is: std.posix.mode_t }{
        .{ .path = "lib.c", .data = "one\n", .was = 0o444, .is = 0o644 },
        .{ .path = "marked.c", .data = "one\n", .was = 0o777, .is = 0o644 },
        .{ .path = "configure", .data = "#!/bin/sh\none\n", .was = 0o400, .is = 0o755 },
        .{ .path = "elf", .data = "\x7fELF\n", .was = 0o600, .is = 0o755 },
        .{ .path = "macho", .data = "\xcf\xfa\xed\xfe\n", .was = 0o600, .is = 0o755 },
        .{ .path = "short", .data = "#", .was = 0o600, .is = 0o644 },
        .{ .path = "in/set.sh", .data = "one\n", .was = 0o600, .is = 0o755 },
        .{ .path = "in/unset.sh", .data = "#!/bin/sh\n", .was = 0o700, .is = 0o644 },
    };
    for (files) |file| {
        const path = try f.arena.allocator().print("upstream/{s}", .{file.path});
        try f.write(path, file.data);
        try f.tmp.dir.setFilePermissions(testing.io, path, .fromMode(file.was), .{});
    }
    // The first patch changes a program's first line, and leaves it one.
    try f.write("patches/0001.patch",
        \\--- a/lib.c
        \\+++ b/lib.c
        \\@@ -1 +1 @@
        \\-one
        \\+two
        \\--- a/configure
        \\+++ b/configure
        \\@@ -1,2 +1 @@
        \\-#!/bin/sh
        \\ one
        \\diff --git a/in/set.sh b/in/set.sh
        \\old mode 100644
        \\new mode 100755
        \\diff --git a/in/unset.sh b/in/unset.sh
        \\old mode 100755
        \\new mode 100644
        \\
    );
    // Each patch writes over the one before.
    try f.write("patches/0002.patch", "--- a/lib.c\n+++ b/lib.c\n@@ -1 +1 @@\n-two\n+three\n");
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{ "0001.patch", "0002.patch" }, &diagnostic);
    try testing.expectEqualStrings("three\n", try f.read("out/lib.c"));
    try testing.expectEqualStrings("one\n", try f.read("out/configure"));
    for (files) |file| try expect.equal(file.is, try f.mode(try f.arena.allocator().print("out/{s}", .{file.path})));
    try expect.equal(0o755, try f.mode("out/in"));
}

test "a file created with an executable's mode is executable, and one renamed or copied is as its source is" {
    if (comptime !Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/configure", "#!/bin/sh\n");
    try f.write("upstream/plain.c", "one\n");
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
        \\-#!/bin/sh
        \\+two
        \\diff --git a/plain.c b/plain2.c
        \\similarity index 100%
        \\rename from plain.c
        \\rename to plain2.c
        \\
    );
    var diagnostic: tree.Diagnostic = .{};
    try f.make(testing.io, &.{"0001.patch"}, &diagnostic);
    for ([_][]const u8{ "out/gen.sh", "out/empty.sh", "out/copied", "out/moved" }) |path| try expect.equal(0o755, try f.mode(path));
    for ([_][]const u8{ "out/new.c", "out/plain2.c" }) |path| try expect.equal(0o644, try f.mode(path));
}

test "the upstream's links are copied as links; one out of the tree and a patch through one are refused" {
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

    try f.write("patches/through.patch", "--- a/include/lib.h\n+++ b/include/lib.h\n@@ -1 +1 @@\n-int f(void);\n+int g(void);\n");
    try f.refused(&.{"through.patch"}, error.MissingFile, "through.patch: include/lib.h is not in the tree");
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

test "every patch and hunk that does not apply is said in one run, each in its place, and nothing is written" {
    var f: Fixture = try .init();
    defer f.deinit();
    // Two lines were put before the first of these since the series was written.
    try f.write("upstream/a.c", "new 1\nnew 2\n1\n2\n3\n4\n5\n6\n7\n8\n");
    try f.write("upstream/b.c", "b\n");
    try f.write("patches/0001.patch",
        \\--- a/a.c
        \\+++ b/a.c
        \\@@ -1,3 +1,4 @@
        \\ 1
        \\-2
        \\+two
        \\+two and a half
        \\ 3
        \\@@ -6,3 +7,3 @@
        \\ 6
        \\-seven
        \\+VII
        \\ 8
        \\--- a/gone.c
        \\+++ b/gone.c
        \\@@ -1 +1 @@
        \\-x
        \\+y
        \\--- a/b.c
        \\+++ b/b.c
        \\@@ -1 +1 @@
        \\-b
        \\+B
        \\
    );
    // Held to the text the first patch once made, whose lines are two further down too.
    try f.write("patches/0002.patch",
        \\--- a/a.c
        \\+++ b/a.c
        \\@@ -2,2 +2,2 @@
        \\ two
        \\-two and a half
        \\+2.5
        \\--- a/gone.c
        \\+++ b/gone.c
        \\@@ -1 +1 @@
        \\-y
        \\+z
        \\--- a/b.c
        \\+++ b/b.c
        \\@@ -1 +1 @@
        \\-B
        \\+b again
        \\
    );
    try f.refused(&.{ "0001.patch", "0002.patch" }, error.HunkFailed,
        \\0001.patch: a.c: hunk 1 `@@ -1,3 +1,4 @@` does not apply at line 1: line 1 is `new 1`, the patch expects `1`; the lines it expects stand at line 3
        \\0001.patch: a.c: hunk 2 `@@ -6,3 +7,3 @@` does not apply at line 6: line 6 is `4`, the patch expects `6`
        \\0001.patch: gone.c is not in the tree
        \\0002.patch: a.c: hunk 1 `@@ -2,2 +2,2 @@` does not apply at line 2: line 2 is `new 2`, the patch expects `two`; the lines it expects stand at line 4
        \\0002.patch: gone.c is not tried: 0001.patch has to apply to it first
    );
    try expect.failure(error.FileNotFound, f.read("out/b.c"));
}

test "a patch that cannot be read is said with every other such one, and the patches after it are not tried" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/a.c", "a\n");
    try f.write("patches/0001.patch", "--- a/a.c\n+++ b/a.c\n@@ -1 +1 @@\n-x\n+y\n");
    try f.write("patches/0002.patch", "--- a/a.c\n+++ b/a.c\n@@ -1 +1 @@\n-x\n");
    try f.write("patches/0003.patch", "--- a/a.c\n+++ b/a.c\n@@ -1 +1 @@\n-x\n+y\n");
    try f.write("patches/0004.patch", "words\n");
    var diagnostic: tree.Diagnostic = .{};
    try expect.failure(error.HunkFailed, f.make(testing.io, &.{ "0001.patch", "0002.patch", "0003.patch", "0004.patch" }, &diagnostic));
    var lines = std.mem.splitScalar(u8, diagnostic.message, '\n');
    for ([_][]const u8{
        "0001.patch: a.c: hunk 1 ",
        "0002.patch: line ",
        "0004.patch: no file is changed",
        "1 of the patches after 0002.patch are not tried",
    }) |begins| try testing.expect(std.mem.startsWith(u8, lines.next().?, begins));
    try expect.equal(null, lines.next());
}

test "a hunk whose lines stand at several places names the nearest, and one after an overlapping one goes on" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/n.txt", "x\ny\nx\nz\nx\nz\n");
    try f.write("patches/0001.patch", "--- a/n.txt\n+++ b/n.txt\n@@ -1,2 +1 @@\n x\n-z\n@@ -6 +5 @@\n-z\n+Z\n");
    try f.refused(&.{"0001.patch"}, error.HunkFailed, "0001.patch: n.txt: hunk 1 `@@ -1,2 +1,1 @@` does not apply at line 1: line 2 is `y`, the patch expects `z`; the lines it expects stand at 2 places, line 3 the nearest");
}

test "a hunk after one that leaves a line with no newline is the one that does not apply" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/n.txt", "1\n2\n");
    try f.write("patches/0001.patch", "--- a/n.txt\n+++ b/n.txt\n@@ -2 +2 @@\n-2\n+two\n\\ No newline at end of file\n@@ -2,0 +3 @@\n+3\n");
    try f.refused(&.{"0001.patch"}, error.HunkFailed, "0001.patch: n.txt: hunk 2 `@@ -2,0 +3,1 @@` does not apply at line 2: it writes a line after one with no newline at its end");
}

test "what a program prints of a patch holds no control character" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("error: retrofit: one\\x1b[2J\nerror: retrofit: \ttwo\\x7f\\x0d\n", try tree.failure(arena.allocator(), .{ .message = "one\x1b[2J\n\ttwo\x7f\r" }, "HunkFailed"));
}

test "two files of the upstream whose names are one to the output's file system are refused" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/a.h", "one\n");
    var upstream = try f.tmp.dir.openDir(testing.io, "upstream", .{ .iterate = true });
    defer upstream.close(testing.io);
    // The output has one of the name before the tree is written, as such a file system does.
    try f.write("out/a.h", "another\n");
    var out = try f.tmp.dir.openDir(testing.io, "out", .{});
    defer out.close(testing.io);
    var diagnostic: tree.Diagnostic = .{};
    try expect.failure(error.FileExists, tree.make(testing.io, f.arena.allocator(), upstream, out, &.{}, &diagnostic));
    try testing.expectEqualStrings("a.h and another name of the patched tree are one to this file system", diagnostic.message);
    try testing.expectEqualStrings("another\n", try f.read("out/a.h"));
}

test "a link is made, given another target, moved and deleted, and a file becomes one" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/src/a.c", "a\n");
    try f.write("upstream/was.c", "was\n");
    for ([_][2][]const u8{ .{ "src/a.c", "upstream/turned" }, .{ "src/a.c", "upstream/moved" }, .{ "src/a.c", "upstream/gone" } }) |link| try f.tmp.dir.symLink(testing.io, link[0], link[1], .{});
    const no_newline = "\n\\ No newline at end of file\n";
    try f.write("patches/0001.patch", "diff --git a/gone b/gone\ndeleted file mode 120000\n--- a/gone\n+++ /dev/null\n@@ -1 +0,0 @@\n-src/a.c" ++ no_newline ++
        "diff --git a/made b/made\nnew file mode 120000\n--- /dev/null\n+++ b/made\n@@ -0,0 +1 @@\n+src" ++ no_newline ++
        "diff --git a/moved b/in/moved\nsimilarity index 50%\nrename from moved\nrename to in/moved\nindex 1111111..2222222 120000\n--- a/moved\n+++ b/in/moved\n@@ -1 +1 @@\n-src/a.c" ++ no_newline ++ "+../src/a.c" ++ no_newline ++
        "diff --git a/turned b/turned\nindex 1111111..2222222 120000\n--- a/turned\n+++ b/turned\n@@ -1 +1 @@\n-src/a.c" ++ no_newline ++ "+made/a.c" ++ no_newline ++
        "diff --git a/was.c b/was.c\ndeleted file mode 100644\n--- a/was.c\n+++ /dev/null\n@@ -1 +0,0 @@\n-was\n" ++
        "diff --git a/was.c b/was.c\nnew file mode 120000\n--- /dev/null\n+++ b/was.c\n@@ -0,0 +1 @@\n+turned" ++ no_newline);
    var diagnostic: tree.Diagnostic = .{};
    f.make(testing.io, &.{"0001.patch"}, &diagnostic) catch |err| {
        std.debug.print("{s}\n", .{diagnostic.message});
        return err;
    };
    for ([_][2][]const u8{ .{ "out/made", "src" }, .{ "out/in/moved", "../src/a.c" }, .{ "out/turned", "made/a.c" }, .{ "out/was.c", "turned" } }) |link| {
        var buffer: [64]u8 = undefined;
        try testing.expectEqualStrings(link[1], buffer[0..try f.tmp.dir.readLink(testing.io, link[0], &buffer)]);
    }
    for ([_][]const u8{ "out/in/moved", "out/turned", "out/was.c", "out/made/a.c" }) |path| try testing.expectEqualStrings("a\n", try f.read(path));
    try expect.failure(error.FileNotFound, f.read("out/gone"));
}

test "a link out of the tree, a path through one a patch made, and a change of the other kind are refused before anything is written" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/a.c", "a\n");
    const a = f.arena.allocator();
    for ([_][]const u8{ "/etc/passwd", "../a.c", "b/../../a.c", "..\\\\a.c", "C:/a.c" }) |target| {
        // As a hunk holds it; as a message shows it, a backslash is doubled in quotes.
        const held = try std.mem.replaceOwned(u8, a, target, "\\\\", "\\");
        const shown = if (held.len == target.len) target else try a.print("\"{s}\"", .{target});
        try f.write("patches/out.patch", try a.print("diff --git a/l b/l\nnew file mode 120000\n--- /dev/null\n+++ b/l\n@@ -0,0 +1 @@\n+{s}\n\\ No newline at end of file\n", .{held}));
        try f.refused(&.{"out.patch"}, error.UnsupportedEntry, try a.print("out.patch: l links to {s}: a link is made when its target is inside the tree", .{shown}));
    }
    try f.write("patches/0001.patch", "diff --git a/l b/l\nnew file mode 120000\n--- /dev/null\n+++ b/l\n@@ -0,0 +1 @@\n+.\n\\ No newline at end of file\n");
    try f.write("patches/0002.patch", "--- /dev/null\n+++ b/l/new.c\n@@ -0,0 +1 @@\n+x\n");
    try f.refused(&.{ "0001.patch", "0002.patch" }, error.FileExists, "0002.patch: a directory of l/new.c is a file or a link in the tree");
    try f.write("patches/kind.patch", "diff --git a/a.c b/a.c\nindex 1111111..2222222 120000\n--- a/a.c\n+++ b/a.c\n@@ -1 +1 @@\n-a\n+b\n");
    try f.refused(&.{"kind.patch"}, error.UnsupportedEntry, "kind.patch: a.c is a file in the tree, and the patch changes a link");
}

test "where the system lets its user make no link, a copy of the file it leads to stands for it, and a directory's is refused" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/src/a.c", "a\n");
    try f.write("upstream/plain.c", "p\n");
    const link = "diff --git a/{s} b/{s}\nnew file mode 120000\n--- /dev/null\n+++ b/{s}\n@@ -0,0 +1 @@\n+{s}\n\\ No newline at end of file\n";
    const a = f.arena.allocator();
    // The first leads to its file through the second, a link of its own.
    try f.write("patches/files.patch", try a.print(link ++ link ++ "--- a/src/a.c\n+++ b/src/a.c\n@@ -1 +1 @@\n-a\n+b\n", .{ "in/one", "in/one", "in/one", "../two", "two", "two", "two", "src/a.c" }));
    try f.write("patches/directory.patch", try a.print(link, .{ "l", "l", "l", "src" }));
    const denied = [_]std.meta.Elem(@FieldType(shakedown.FaultIo.Options, "plan")){
        .{ .at = .{ .nth = .{ .call = .dirSymLink, .n = 1 } }, .fault = .{ .fail = error.PermissionDenied } },
        .{ .at = .{ .nth = .{ .call = .dirSymLink, .n = 2 } }, .fault = .{ .fail = error.PermissionDenied } },
    };
    {
        const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &denied });
        defer fio.deinit();
        var diagnostic: tree.Diagnostic = .{};
        try f.make(fio.io(), &.{"files.patch"}, &diagnostic);
        for ([_][]const u8{ "out/in/one", "out/two" }) |path| {
            try testing.expectEqualStrings("b\n", try f.read(path));
            try expect.equal(Io.File.Kind.file, (try f.tmp.dir.statFile(testing.io, path, .{ .follow_symlinks = false })).kind);
        }
    }
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = denied[0..1] });
    defer fio.deinit();
    var diagnostic: tree.Diagnostic = .{};
    try expect.failure(error.PermissionDenied, f.make(fio.io(), &.{"directory.patch"}, &diagnostic));
    try testing.expectEqualStrings("l is a link, which this system does not let its user make: on Windows, turn on Developer Mode or build as an administrator", diagnostic.message);
}

test "memory that runs out while a series applies is said, and nothing of it is kept" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("upstream/a.c", "a\n");
    try f.write("0001.patch", "diff --git a/a.c b/a.c\nold mode 100644\nnew mode 100755\n--- a/a.c\n+++ b/a.c\n@@ -1 +1 @@\n-a\n+b\n");
    try f.write("0002.patch", "--- a/a.c\n+++ b/a.c\n@@ -1 +1 @@\n-x\n+y\n--- a/z.c\n+++ b/z.c\n@@ -1 +1 @@\n-x\n+y\n");
    const a = f.arena.allocator();
    const paths = [_][]const u8{ try Io.Dir.path.join(a, &.{ f.root, "0001.patch" }), try Io.Dir.path.join(a, &.{ f.root, "0002.patch" }) };
    var upstream = try f.tmp.dir.openDir(testing.io, "upstream", .{ .iterate = true });
    defer upstream.close(testing.io);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn one(gpa: std.mem.Allocator, from: Io.Dir, to: Io.Dir, patches: []const []const u8) !void {
            var diagnostic: tree.Diagnostic = .{};
            defer gpa.free(diagnostic.message);
            tree.make(testing.io, gpa, from, to, patches, &diagnostic) catch |err| switch (err) {
                error.HunkFailed => return,
                else => return err,
            };
            return error.TestUnexpectedResult;
        }
    }.one, .{ upstream, f.tmp.dir, @as([]const []const u8, &paths) });
}
