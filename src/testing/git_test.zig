//! A patch git 2.56.1 wrote with `git format-patch -1 -M` over one commit that has each kind of
//! change: text, binary with a delta and without, a created, a deleted and an empty file, a
//! rename, a mode, a link's target, a file that becomes a link, and names git quotes.

const std = @import("std");
const builtin = @import("builtin");
const shakedown = @import("shakedown");
const tree = @import("../tree.zig");
const testing = std.testing;
const Io = std.Io;

/// The patch, but for a tab after two names, which a string of lines cannot hold: `<TAB>`.
const written =
    \\From 0b38469f7d5c4a793d0a55e5265ae7ce60f16a9b Mon Sep 17 00:00:00 2001
    \\From: A <a@example.org>
    \\Date: Thu, 1 Jan 2026 00:00:00 +0000
    \\Subject: [PATCH] change
    \\
    \\---
    \\ a b.c           |   2 +-
    \\ data.bin        | Bin 600 -> 605 bytes
    \\ empty           |   0
    \\ gone.bin        | Bin 7 -> 0 bytes
    \\ link            |   2 +-
    \\ mv.c => moved.c |   0
    \\ new.bin         | Bin 0 -> 4 bytes
    \\ "q\"t\t.c"      |   1 +
    \\ run.sh          |   0
    \\ t.c             |   2 +-
    \\ "\303\251.c"    |   2 +-
    \\ 11 files changed, 5 insertions(+), 4 deletions(-)
    \\ create mode 100644 empty
    \\ delete mode 100644 gone.bin
    \\ rename mv.c => moved.c (100%)
    \\ create mode 100644 new.bin
    \\ create mode 100644 "q\"t\t.c"
    \\ mode change 100644 => 100755 run.sh
    \\ mode change 100644 => 120000 t.c
    \\
    \\diff --git a/a b.c b/a b.c
    \\index 4cb29ea..f04eb26 100644
    \\--- a/a b.c<TAB>
    \\+++ b/a b.c<TAB>
    \\@@ -1,3 +1,3 @@
    \\ one
    \\-two
    \\+2
    \\ three
    \\diff --git a/data.bin b/data.bin
    \\index 1dab8c7f60462398093730f52064d6620b1fdbd0..18c15815513bb5b68ffd41ecf8f5c61fe7309b1e 100644
    \\GIT binary patch
    \\delta 23
    \\ecmcb?a+hU;4kL?)zmMZ)14a!-R)&(q%p3q!V+MZ!
    \\
    \\delta 15
    \\Wcmcc1a)V`q4&%hfvYR~_`56H*;{`bY
    \\
    \\diff --git a/empty b/empty
    \\new file mode 100644
    \\index 0000000..e69de29
    \\diff --git a/gone.bin b/gone.bin
    \\deleted file mode 100644
    \\index a64527bbc19ca94388c5f8f86736d700e59292bf..0000000000000000000000000000000000000000
    \\GIT binary patch
    \\literal 0
    \\HcmV?d00001
    \\
    \\literal 7
    \\OcmZQzWJ=G^O9cP~K>@7*
    \\
    \\diff --git a/link b/link
    \\index 2860ed3..7c31784 120000
    \\--- a/link
    \\+++ b/link
    \\@@ -1 +1 @@
    \\-a b.c
    \\\ No newline at end of file
    \\+t.c
    \\\ No newline at end of file
    \\diff --git a/mv.c b/moved.c
    \\similarity index 100%
    \\rename from mv.c
    \\rename to moved.c
    \\diff --git a/new.bin b/new.bin
    \\new file mode 100644
    \\index 0000000000000000000000000000000000000000..eaf36c1daccfdf325514461cd1a2ffbc139b5464
    \\GIT binary patch
    \\literal 4
    \\LcmZQzWMT#Y01f~L
    \\
    \\literal 0
    \\HcmV?d00001
    \\
    \\diff --git "a/q\"t\t.c" "b/q\"t\t.c"
    \\new file mode 100644
    \\index 0000000..bca70f3
    \\--- /dev/null
    \\+++ "b/q\"t\t.c"
    \\@@ -0,0 +1 @@
    \\+q
    \\diff --git a/run.sh b/run.sh
    \\old mode 100644
    \\new mode 100755
    \\diff --git a/t.c b/t.c
    \\deleted file mode 100644
    \\index 32f64f4..0000000
    \\--- a/t.c
    \\+++ /dev/null
    \\@@ -1 +0,0 @@
    \\-t
    \\\ No newline at end of file
    \\diff --git a/t.c b/t.c
    \\new file mode 120000
    \\index 0000000..e0e6347
    \\--- /dev/null
    \\+++ b/t.c
    \\@@ -0,0 +1 @@
    \\+run.sh
    \\\ No newline at end of file
    \\diff --git "a/\303\251.c" "b/\303\251.c"
    \\index 587be6b..975fbec 100644
    \\--- "a/\303\251.c"
    \\+++ "b/\303\251.c"
    \\@@ -1 +1 @@
    \\-x
    \\+y
    \\-- 
    \\2.56.1
    \\
    \\
;

/// The patch as git wrote it.
pub fn patch(arena: std.mem.Allocator) ![]const u8 {
    return std.mem.replaceOwned(u8, arena, written, "<TAB>", "\t");
}

const File = struct { path: []const u8, data: []const u8, link: bool = false };

const data_old: [600]u8 = blk: {
    @setEvalBranchQuota(4000);
    var bytes: [600]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i * 7 + i / 256);
    break :blk bytes;
};

const data_new = data_old[0..300].* ++ "HOLA".* ++ data_old[304..].* ++ "\x00tail".*;

/// The tree the commit was made over.
pub const before = [_]File{
    .{ .path = "a b.c", .data = "one\ntwo\nthree\n" },
    .{ .path = "data.bin", .data = &data_old },
    .{ .path = "gone.bin", .data = "\x00\x01\x02gone" },
    .{ .path = "link", .data = "a b.c", .link = true },
    .{ .path = "mv.c", .data = "m1\nm2\nm3\nm4\nm5\nm6\n" },
    .{ .path = "run.sh", .data = "go\n" },
    .{ .path = "t.c", .data = "t" },
    .{ .path = "\xc3\xa9.c", .data = "x\n" },
};

/// The tree the commit left.
pub const after = [_]File{
    .{ .path = "a b.c", .data = "one\n2\nthree\n" },
    .{ .path = "data.bin", .data = &data_new },
    .{ .path = "empty", .data = "" },
    .{ .path = "link", .data = "t.c", .link = true },
    .{ .path = "moved.c", .data = "m1\nm2\nm3\nm4\nm5\nm6\n" },
    .{ .path = "new.bin", .data = "\x00\x01\x02\x03" },
    .{ .path = "q\"t\t.c", .data = "q\n" },
    .{ .path = "run.sh", .data = "go\n" },
    .{ .path = "t.c", .data = "run.sh", .link = true },
    .{ .path = "\xc3\xa9.c", .data = "y\n" },
};

/// Writes `files` into the folder at `path`.
pub fn lay(dir: Io.Dir, path: []const u8, files: []const File) !void {
    var folder = try dir.createDirPathOpen(testing.io, path, .{});
    defer folder.close(testing.io);
    for (files) |file| {
        if (file.link) try folder.symLink(testing.io, file.data, file.path, .{}) else try folder.writeFile(testing.io, .{ .sub_path = file.path, .data = file.data });
    }
}

/// The folder at `path` holds `files` and nothing more.
pub fn expectFolder(dir: Io.Dir, path: []const u8, files: []const File) !void {
    var folder = try dir.openDir(testing.io, path, .{ .iterate = true });
    defer folder.close(testing.io);
    for (files) |file| {
        if (file.link) {
            var buffer: [64]u8 = undefined;
            try testing.expectEqualStrings(file.data, buffer[0..try folder.readLink(testing.io, file.path, &buffer)]);
            continue;
        }
        const data = try folder.readFileAlloc(testing.io, file.path, testing.allocator, .limited(1 << 16));
        defer testing.allocator.free(data);
        try testing.expectEqualStrings(file.data, data);
    }
    var count: usize = 0;
    var entries = folder.iterate();
    while (try entries.next(testing.io)) |_| count += 1;
    try shakedown.expect.equal(files.len, count);
}

test "a patch git wrote with every kind of change makes the tree git had" {
    // Windows makes a link only for a privileged user, and has no name with a quote.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try lay(tmp.dir, "upstream", &before);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "0001.patch", .data = try patch(a) });
    var upstream = try tmp.dir.openDir(testing.io, "upstream", .{ .iterate = true });
    defer upstream.close(testing.io);
    var out = try tmp.dir.createDirPathOpen(testing.io, "out", .{});
    defer out.close(testing.io);
    var diagnostic: tree.Diagnostic = .{};
    tree.make(testing.io, a, upstream, out, &.{try tmp.dir.realPathFileAlloc(testing.io, "0001.patch", a)}, &diagnostic) catch |err| {
        std.debug.print("{s}\n", .{diagnostic.message});
        return err;
    };
    try expectFolder(tmp.dir, "out", &after);
    try shakedown.expect.equal(0o755, (try out.statFile(testing.io, "run.sh", .{})).permissions.toMode() & 0o777);
}
