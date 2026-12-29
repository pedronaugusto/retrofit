//! A patch read as the changes it makes: a mail as git format-patch writes one,
//! git's headers for created, deleted, renamed and copied files, and each refusal by
//! its name.

const std = @import("std");
const series = @import("../series.zig");
const testing = std.testing;
const expect = @import("shakedown").expect;

fn read(text: []const u8) !series.Patch {
    var diagnostic: series.Diagnostic = .{};
    return series.read(testing.allocator, .init(text), &diagnostic);
}

fn refused(text: []const u8, expected: series.Error, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostic: series.Diagnostic = .{};
    try expect.failure(expected, series.read(arena.allocator(), .init(text), &diagnostic));
    if (std.mem.find(u8, diagnostic.message, message) == null) {
        std.debug.print("message: {s}\n", .{diagnostic.message});
        return error.TestUnexpectedResult;
    }
}

/// As git format-patch writes one: the mail, its message, a diffstat, the diff, the signature.
pub const mail =
    \\From 1111111111111111111111111111111111111111 Mon Sep 17 00:00:00 2001
    \\From: A Maintainer <m@example.org>
    \\Date: Sat, 31 Oct 2026 12:00:00 +0000
    \\Subject: [PATCH] cgltf: check the buffer view's length
    \\
    \\cgltf reads a buffer view past its buffer when the view's length is
    \\larger than the buffer (cgltf.h:1204). A new file mode or a binary
    \\change named in prose is not a header.
    \\
    \\---
    \\ lib.c | 2 +-
    \\ 1 file changed, 1 insertion(+), 1 deletion(-)
    \\
    \\diff --git a/lib.c b/lib.c
    \\index 1111111..2222222 100644
    \\--- a/lib.c
    \\+++ b/lib.c
    \\@@ -1,3 +1,3 @@ int f(void)
    \\ int f(void) {
    \\-    return 1;
    \\+    return 2;
    \\ }
    \\--
    \\2.43.0
    \\
    \\
;

test "a mail as git format-patch writes one is its diff's changes; its message and signature are not" {
    var patch = try read(mail);
    defer patch.deinit();
    try expect.equal(1, patch.changes.len);
    const change = patch.changes[0];
    try expect.equal(series.Change.Kind.modify, change.kind);
    try testing.expectEqualStrings("lib.c", change.from.?.bytes);
    try testing.expectEqualStrings("lib.c", change.to.?.bytes);
    try expect.equal(1, change.file.hunks.len);
}

test "a mail's message is prose whatever it quotes, and a line refused after it has its number in the patch" {
    const quoted =
        \\larger than the buffer (cgltf.h:1204).
        \\
        \\@@ -1204,3 +1204,3 @@ the check upstream lacks
        \\ and a line of prose
        \\@@ -x
        \\-- and one like a signature
        \\
    ;
    const second = try std.mem.replaceOwned(u8, testing.allocator, mail, "lib.c", "z.c");
    defer testing.allocator.free(second);
    // The second mail's message quotes too, and a mail with no diff is between them.
    const text = try std.mem.concat(testing.allocator, u8, &.{ mail, "From 2222222222222222222222222222222222222222 Mon Sep 17 00:00:00 2001\nSubject: [PATCH] words\n\n@@ -1 +1 @@\n", second });
    defer testing.allocator.free(text);
    const mails = try std.mem.replaceOwned(u8, testing.allocator, text, "larger than the buffer (cgltf.h:1204).", quoted);
    defer testing.allocator.free(mails);
    var patch = try read(mails);
    defer patch.deinit();
    try expect.equal(2, patch.changes.len);
    try testing.expectEqualStrings("lib.c", patch.changes[0].path());
    try testing.expectEqualStrings("z.c", patch.changes[1].path());
    try expect.equal(1, patch.changes[1].file.hunks.len);

    const head = "From 1111111111111111111111111111111111111111 Mon Sep 17 00:00:00 2001\nSubject: [PATCH] x\n\n@@ -1 +1 @@\n---\n";
    const names = "--- a/x\n+++ b/x\n";
    try refused(head ++ names ++ "@@ -1 +1 @@\n-a\n*b\n", error.MalformedHunk, "line 10: ");
    try refused(head ++ names ++ "@@ -1 +1 @@\n-a\n+b\n+c\n", error.MalformedHunk, "line 11: `+c` is past the lines");
    // Past the message a hunk is a file's, as `git am` has it.
    try refused(head ++ "@@ -1 +1 @@\n-a\n+b\n" ++ names ++ "@@ -1 +1 @@\n-a\n+b\n", error.InconsistentNames, "it names no file");
}

test "git's headers: a created, a deleted and an empty created file, a rename with and without hunks, a copy" {
    var patch = try read(
        \\diff --git a/new.h b/new.h
        \\new file mode 100644
        \\index 0000000..1111111
        \\--- /dev/null
        \\+++ b/new.h
        \\@@ -0,0 +1 @@
        \\+#define NEW 1
        \\diff --git a/old.h b/old.h
        \\deleted file mode 100644
        \\index 1111111..0000000
        \\--- a/old.h
        \\+++ /dev/null
        \\@@ -1 +0,0 @@
        \\-#define OLD 1
        \\diff --git a/empty b/empty
        \\new file mode 100644
        \\index 0000000..e69de29
        \\diff --git a/a.c b/b.c
        \\similarity index 100%
        \\rename from a.c
        \\rename to b.c
        \\diff --git a/c.c b/d/c.c
        \\similarity index 80%
        \\rename from c.c
        \\rename to d/c.c
        \\index 1111111..2222222 100644
        \\--- a/c.c
        \\+++ b/d/c.c
        \\@@ -1 +1 @@
        \\-one
        \\+two
        \\diff --git a/e.c b/f.c
        \\similarity index 100%
        \\copy from e.c
        \\copy to f.c
        \\
    );
    defer patch.deinit();
    const Expected = struct { series.Change.Kind, ?[]const u8, ?[]const u8, usize };
    const expected = [_]Expected{
        .{ .create, null, "new.h", 1 },
        .{ .delete, "old.h", null, 1 },
        .{ .create, null, "empty", 0 },
        .{ .rename, "a.c", "b.c", 0 },
        .{ .rename, "c.c", "d/c.c", 1 },
        .{ .copy, "e.c", "f.c", 0 },
    };
    try expect.equal(expected.len, patch.changes.len);
    for (expected, patch.changes) |want, change| {
        try expect.equal(want[0], change.kind);
        if (want[1]) |from| try testing.expectEqualStrings(from, change.from.?.bytes) else try expect.equal(null, change.from);
        if (want[2]) |to| try testing.expectEqualStrings(to, change.to.?.bytes) else try expect.equal(null, change.to);
        try expect.equal(want[3], change.file.hunks.len);
    }
}

test "a hunk line keeps its carriage return: line endings are bytes" {
    var patch = try read("--- a/w.c\r\n+++ b/w.c\r\n@@ -1 +1 @@\r\n-one\r\n+two\r\n");
    defer patch.deinit();
    const lines = patch.changes[0].file.hunks[0].lines;
    try testing.expectEqualStrings("one\r\n", lines[0].text);
    try testing.expectEqualStrings("two\r\n", lines[1].text);
}

test "a binary change with no data, a mode of neither, paths out of the tree and mismatched names are refused by name" {
    try refused("diff --git a/x.png b/x.png\nindex 1111111..2222222 100644\nGIT binary patch\nliteral 5\nMcmZQzWMXCj0002G0RR91\n\n", error.BinaryChange, "the full object ids of its `index` line, and `1111111..2222222` are none");
    try refused("diff --git a/x.png b/x.png\nGIT binary patch\nliteral 5\nMcmZQzWMXCj0002G0RR91\n\n", error.BinaryChange, "a binary change with no `index` line");
    try refused("diff --git a/x.png b/x.png\nindex 1111111..2222222 100644\nBinary files a/x.png and b/x.png differ\n", error.BinaryChange, "a binary change without its data");
    try refused("diff --git a/sub b/sub\nnew file mode 160000\nindex 0000000..1111111\n--- /dev/null\n+++ b/sub\n@@ -0,0 +1 @@\n+Subproject commit 1\n", error.ModeChange, "mode 160000 is no file's or link's");
    try refused("diff --git a/x b/x\nold mode 100644\nnew mode 120000\n", error.ModeChange, "a file that becomes a link, or a link a file, is a deletion and a creation");
    try refused("diff --git a/x b/x\nold mode 100644\n", error.InconsistentNames, "a header that changes nothing");
    try refused("--- a/../etc/passwd\n+++ b/../etc/passwd\n@@ -1 +1 @@\n-a\n+b\n", error.PathOutsideTree, "`../etc/passwd` is no path inside the tree");
    try refused("--- a/c:/x\n+++ b/c:/x\n@@ -1 +1 @@\n-a\n+b\n", error.PathOutsideTree, "no path inside the tree");
    try refused("diff --git a/x b/y\nrename from x\nrename to ../y\n", error.PathOutsideTree, "`../y` is no path inside the tree");
    try refused("--- \"a/../x\"\n+++ \"b/../x\"\n@@ -1 +1 @@\n-a\n+b\n", error.PathOutsideTree, "no path inside the tree");
    try refused("--- \"a/\\056\\056/x\"\n+++ \"b/x\"\n@@ -1 +1 @@\n-a\n+b\n", error.PathOutsideTree, "`../x` is no path inside the tree");
    try refused("--- \"a/x\\\\y\"\n+++ \"b/x\\\\y\"\n@@ -1 +1 @@\n-a\n+b\n", error.PathOutsideTree, "no path inside the tree");
    try refused("--- \"a/x\n+++ \"b/x\n@@ -1 +1 @@\n-a\n+b\n", error.QuotedPath, "no name as git quotes one");
    try refused("--- \"a/x\"y\n+++ \"b/x\"y\n@@ -1 +1 @@\n-a\n+b\n", error.QuotedPath, "a quoted name ends before the line does");
    try refused("--- a/x\n+++ b/y\n@@ -1 +1 @@\n-a\n+b\n", error.InconsistentNames, "`---` names x and `+++` y, with no rename");
    try refused("--- x\n+++ x\n@@ -1 +1 @@\n-a\n+b\n", error.InconsistentNames, "`x` is not `a/…`");
    try refused("--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@\n a\n", error.MalformedHunk, "line ");
    try refused("--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-b\n+c\n", error.ChangedTwice, "x is changed twice: a patch holds one commit");
    try refused("diff --git a/x b/y\nsimilarity index 100%\nrename from x\nrename to y\ndiff --git a/x b/x\ndeleted file mode 100644\n--- a/x\n+++ /dev/null\n@@ -1 +0,0 @@\n-a\n", error.ChangedTwice, "x is changed twice");
    try refused("--- a/x\n+++ b/x\n", error.MalformedHunk, "`--- a/x` with no hunk");
    try refused("just words\n", error.NoChange, "no file is changed");
}

test "a patch cut inside a line of a hunk or of a file's header is refused; one that lost its signature's newline is not" {
    const names = "--- a/x\n+++ b/x\n";
    try refused(names ++ "@@ -1 +1,2 @@\n a\n+b", error.MalformedHunk, "line 5: the patch ends inside a hunk");
    try refused(names ++ "@@ -1,2 +1,3 @@\n+b\n a\n c", error.MalformedHunk, "line 6: the patch ends inside a hunk");
    try refused("diff --git a/x b/yz\nsimilarity index 100%\nrename from x\nrename to y", error.MalformedHunk, "line 4: the patch ends inside a line of a file's header");
    for ([_][]const u8{
        names ++ "@@ -1 +1 @@\n-a\n+b\n\\ No newline at end of file",
        std.mem.trimEnd(u8, mail, "\n"),
        "diff --git a/x b/y\nsimilarity index 100%\nrename from x\nrename to y\n-- \n2.43.0",
    }) |text| {
        var patch = try read(text);
        defer patch.deinit();
        try expect.equal(1, patch.changes.len);
    }
}

test "a hunk git never writes is refused: one that changes nothing, a line led by a tab, a marker that is none" {
    const names = "--- a/x\n+++ b/x\n";
    try refused(names ++ "@@ -1,2 +1,2 @@\n a\n b\n", error.MalformedHunk, "line 5: a hunk changes nothing");
    try refused(names ++ "@@ -1,2 +1,2 @@\n-a\n+b\n\tc\n", error.MalformedHunk, "line 6: a line in a hunk starts with none of");
    try refused(names ++ "@@ -1 +1 @@\n-a\n+b\n\\ cut\n", error.MalformedHunk, "line 6: `\\ cut` is past the lines its hunk's `@@` counts");
}

test "a hunk with more lines than it counts is refused, and so is one that follows no file's names" {
    const names = "diff --git a/x.c b/x.c\n--- a/x.c\n+++ b/x.c\n";
    const first = "@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n";
    const second = "@@ -20,3 +20,3 @@\n t\n-u\n+U\n v\n";
    try refused(names ++ first ++ "+extra\n" ++ second, error.MalformedHunk, "line 9: `+extra` is past the lines its hunk's `@@` counts");
    // At the patch's end, before the signature, and past an empty line.
    try refused(names ++ first ++ second ++ "-extra\n", error.MalformedHunk, "line 14: `-extra`");
    try refused(names ++ first ++ " extra\n-- \n2.43.0\n\n", error.MalformedHunk, "line 9: ` extra`");
    try refused(names ++ first ++ "\n+extra\n", error.MalformedHunk, "line 10: `+extra`");
    // A header that is no `@@ -` leaves its lines uncounted.
    try refused(names ++ first ++ "@@@ -20,3 +20,3 @@\n t\n-u\n+U\n v\n", error.MalformedHunk, "line 10: ` t`");
    try refused(names ++ first ++ "\n" ++ second, error.InconsistentNames, "hunk `@@ -20,3 +20,3 @@` with no `---` and `+++` before it");
    try refused("diff --git a/x.c b/x.c\nnew file mode 100644\n@@ -0,0 +1 @@\n+a\n", error.InconsistentNames, "it names no file");

    // Two files with no `diff --git` between them, and mails one after the other.
    for ([_][]const u8{
        "--- a/x.c\n+++ b/x.c\n" ++ first ++ "--- a/y.c\n+++ b/y.c\n" ++ first ++ second,
        mail ++ "From 2222222222222222222222222222222222222222 Mon Sep 17 00:00:00 2001\nSubject: [PATCH] y\n\n---\n y.c | 2 +-\n\ndiff --git a/y.c b/y.c\n--- a/y.c\n+++ b/y.c\n" ++ first,
    }) |text| {
        var patch = try read(text);
        defer patch.deinit();
        try expect.equal(2, patch.changes.len);
    }
}

test "a name in git's quotes is the bytes it stands for, wherever a header has one" {
    var patch = try read("--- \"a/t\\tb\"\n+++ \"b/t\\tb\"\n@@ -1 +1 @@\n-a\n+b\n" ++
        "diff --git \"a/\\303\\251\" \"b/\\303\\251\"\nold mode 100644\nnew mode 100755\n" ++
        "diff --git a/p q b/p q\nnew file mode 100644\n" ++
        "diff --git \"a/one\\\"\" \"b/two\\n\"\nsimilarity index 100%\nrename from \"one\\\"\"\nrename to \"two\\n\"\n" ++
        "diff --git a/s t b/s t\n--- a/s t\t\n+++ b/s t\t\n@@ -1 +1 @@\n-a\n+b\n");
    defer patch.deinit();
    const expected = [_][]const u8{ "t\tb", "\xc3\xa9", "p q", "two\n", "s t" };
    try expect.equal(expected.len, patch.changes.len);
    for (expected, patch.changes) |name, change| try testing.expectEqualStrings(name, change.path());
    try testing.expectEqualStrings("one\"", patch.changes[3].from.?.bytes);
}

test "a change's modes are its header's, and a type changed is a deletion and a creation" {
    var patch = try read("diff --git a/run b/run\nold mode 100644\nnew mode 100755\n" ++
        "diff --git a/l b/l\ndeleted file mode 100644\n--- a/l\n+++ /dev/null\n@@ -1 +0,0 @@\n-a\n" ++
        "diff --git a/l b/l\nnew file mode 120000\n--- /dev/null\n+++ b/l\n@@ -0,0 +1 @@\n+run\n\\ No newline at end of file\n" ++
        "diff --git a/m b/m\nindex 1111111..2222222 120000\n--- a/m\n+++ b/m\n@@ -1 +1 @@\n-a\n+b\n");
    defer patch.deinit();
    const Expected = struct { series.Change.Kind, ?series.Mode, ?series.Mode };
    const expected = [_]Expected{ .{ .modify, .file, .executable }, .{ .delete, .file, null }, .{ .create, null, .link }, .{ .modify, .link, null } };
    try expect.equal(expected.len, patch.changes.len);
    for (expected, patch.changes) |want, change| {
        try expect.equal(want[0], change.kind);
        try expect.equal(want[1], change.old_mode);
        try expect.equal(want[2], change.new_mode);
    }
}
