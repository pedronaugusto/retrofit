//! A file's hunks applied to its text, each exactly where it says, with no fuzz and no offset.
//! When one does not apply, every hunk of the file is held to the text on its own, so one run
//! says all there is to mend, and where in the text the lines a hunk expects do stand.

const std = @import("std");
const parallax = @import("parallax");
const Allocator = std.mem.Allocator;
const Hunk = parallax.patch.Hunk;

/// What the search for a hunk's lines may compare, in all of a file's hunks: past it a failure
/// says where the hunk does not apply and no more.
const search_lines: u64 = 1 << 26;

/// A hunk that does not apply where it says.
pub const Failure = struct {
    /// The hunk's number in its file, from 1.
    number: usize,
    hunk: Hunk,
    why: []const u8,
};

pub const Result = struct {
    /// The text with every hunk applied. With failures it is the text the patch once made, as
    /// near as can be told, for the patches after it to be held to, and never written out.
    text: []const u8,
    failures: []const Failure = &.{},
    /// With failures, the text with only the hunks that apply.
    applied: []const u8 = "",
};

/// Applies `hunks` to `text`. The result is `arena`'s, or `text` itself.
pub fn apply(arena: Allocator, text: []const u8, hunks: []const Hunk) Allocator.Error!Result {
    if (hunks.len == 0) return .{ .text = text };
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, text.len);
    var rest: Lines = .{ .text = text };
    for (hunks) |hunk| {
        const first = firstLine(hunk);
        if (first < rest.number) return report(arena, text, hunks);
        while (rest.number < first) try out.appendSlice(arena, rest.next() orelse return report(arena, text, hunks));
        if (try mismatch(arena, &rest, hunk, hunks.len == 1, isOpen(out.items)) != null) return report(arena, text, hunks);
        try writeNew(arena, &out, hunk);
    }
    try out.appendSlice(arena, rest.text);
    return .{ .text = out.items };
}

/// What is left of a text, read a line at a time.
const Lines = struct {
    text: []const u8,
    /// The next line's number, from 1.
    number: u64 = 1,

    /// The next line, its newline with it, or null at the text's end.
    fn next(lines: *Lines) ?[]const u8 {
        if (lines.text.len == 0) return null;
        const end = if (std.mem.findScalar(u8, lines.text, '\n')) |newline| newline + 1 else lines.text.len;
        const line = lines.text[0..end];
        lines.text = lines.text[end..];
        lines.number += 1;
        return line;
    }
};

/// The first line a hunk reads, or writes before. An empty range names the line before it.
fn firstLine(hunk: Hunk) u64 {
    return @as(u64, hunk.old_start) + @intFromBool(hunk.old_len == 0);
}

/// Whether what is written ends inside a line.
fn isOpen(written: []const u8) bool {
    return written.len != 0 and written[written.len - 1] != '\n';
}

fn writeNew(arena: Allocator, out: *std.ArrayList(u8), hunk: Hunk) Allocator.Error!void {
    for (hunk.lines) |line| if (line.kind != .removed) try out.appendSlice(arena, line.text);
}

/// Why `hunk` does not apply where `base` stands, or null, with `base` past the lines it reads.
/// `only` says the file has no other hunk, `open` that what is written before it ends inside a
/// line.
fn mismatch(arena: Allocator, base: *Lines, hunk: Hunk, only: bool, open: bool) Allocator.Error!?[]const u8 {
    if (hunk.old_start == 0 and (base.number != 1 or base.text.len != 0)) return "the patch expects the file to be empty";
    var unfinished = open;
    var leading: usize = 0;
    var trailing: usize = 0;
    var changed = false;
    for (hunk.lines) |line| {
        if (line.kind != .added) {
            const number = base.number;
            const found = base.next() orelse return try arena.print("the file ends before line {d}, which the patch expects as `{f}`", .{ number, std.zig.fmtString(chomp(line.text)) });
            if (!std.mem.eql(u8, found, line.text)) return try differs(arena, number, found, line.text);
        }
        if (line.kind == .context) {
            trailing += 1;
            if (!changed) leading += 1;
        } else {
            trailing = 0;
            changed = true;
        }
        if (line.kind == .removed) continue;
        if (unfinished) return "it writes a line after one with no newline at its end";
        unfinished = isOpen(line.text);
    }
    if (base.text.len == 0) return null;
    // git ends a hunk with fewer lines of context than it began with only at a file's end,
    // or at a function's, where some are left; with none left, it is the file's. One with no
    // context at either end that begins with the file's first line and is its only one
    // replaces the file. Anywhere else such a hunk was written with no context to give
    // (`-U0`), and says nothing of where the file ends.
    const replaces = only and hunk.old_start == 1 and hunk.old_len != 0;
    if (trailing == 0 and (leading != 0 or replaces)) return try arena.print("the patch expects the file to end after line {d}", .{base.number - 1});
    if (unfinished) return "it writes a line with no newline at its end, and the file goes on";
    return null;
}

/// How the file's line `found` differs from the context or removed line `expected`.
fn differs(arena: Allocator, number: u64, found: []const u8, expected: []const u8) Allocator.Error![]const u8 {
    const holds = chomp(found);
    const wants = chomp(expected);
    if (std.mem.eql(u8, holds, wants)) {
        const with: [2][]const u8 = if (holds.len != found.len) .{ "a", "none" } else .{ "no", "one" };
        return arena.print("line {d} is `{f}` with {s} newline at its end, the patch expects {s}", .{ number, std.zig.fmtString(holds), with[0], with[1] });
    }
    const endings = std.mem.eql(u8, std.mem.trimEnd(u8, holds, "\r"), std.mem.trimEnd(u8, wants, "\r"));
    return arena.print("line {d} is `{f}`, the patch expects `{f}`{s}", .{ number, std.zig.fmtString(holds), std.zig.fmtString(wants), if (endings) " (their line endings differ: keep the patch as git wrote it, `*.patch -text` in .gitattributes)" else "" });
}

/// `line` without its newline.
fn chomp(line: []const u8) []const u8 {
    return std.mem.cutSuffix(u8, line, "\n") orelse line;
}

/// Where a text's lines begin, by their numbers.
const Index = struct {
    text: []const u8,
    /// Each line's first byte, and then the text's length.
    starts: []const usize,

    fn init(arena: Allocator, text: []const u8) Allocator.Error!Index {
        var starts: std.ArrayList(usize) = .empty;
        var lines: Lines = .{ .text = text };
        try starts.append(arena, 0);
        while (lines.next()) |_| try starts.append(arena, text.len - lines.text.len);
        return .{ .text = text, .starts = starts.items };
    }

    fn count(index: Index) u64 {
        return index.starts.len - 1;
    }

    /// The byte the line `number` begins at, or the text's end.
    fn at(index: Index, number: u64) usize {
        const i = std.math.cast(usize, number - 1) orelse return index.text.len;
        return if (i < index.starts.len) index.starts[i] else index.text.len;
    }

    fn from(index: Index, number: u64) Lines {
        return .{ .text = index.text[index.at(number)..], .number = number };
    }
};

/// Every hunk of `hunks` held to `text` on its own, when one of them is known not to apply.
fn report(arena: Allocator, text: []const u8, hunks: []const Hunk) Allocator.Error!Result {
    const index: Index = try .init(arena, text);
    var failures: std.ArrayList(Failure) = .empty;
    var budget = search_lines;
    // The text the patch once made, and the text with the hunks that apply.
    var assumed: Writing = .{ .index = index };
    var applied: Writing = .{ .index = index };
    // The line after the last one the hunks before read.
    var end: u64 = 1;
    for (hunks, 1..) |hunk, number| {
        const first = firstLine(hunk);
        const why: ?[]const u8 = if (first == 0)
            "a file's lines count from 1"
        else if (first < end)
            "a hunk before it goes past that line"
        else if (first > index.count() + 1)
            try arena.print("the file ends after line {d}", .{index.count()})
        else why: {
            var base = index.from(first);
            break :why try mismatch(arena, &base, hunk, hunks.len == 1, isOpen(text[0..index.at(first)]));
        };
        end = @max(end, first + hunk.old_len);
        const reason = why orelse {
            try assumed.put(arena, hunk, first);
            try applied.put(arena, hunk, first);
            continue;
        };
        const found = search(index, hunk, first, &budget);
        try failures.append(arena, .{ .number = number, .hunk = hunk, .why = try found.after(arena, reason) });
        try assumed.put(arena, hunk, if (found.places == 1) found.nearest else first);
    }
    // Two hunks that each apply where they say apply together, unless one writes a line with no
    // newline and the next one more after it.
    if (failures.items.len == 0) try failures.append(arena, .{ .number = hunks.len, .hunk = hunks[hunks.len - 1], .why = "it writes a line after one with no newline at its end" });
    return .{ .text = try assumed.finish(arena), .applied = try applied.finish(arena), .failures = failures.items };
}

/// Where the lines a hunk expects stand in the text.
const Found = struct {
    places: u64 = 0,
    nearest: u64 = 0,

    /// `why`, and then where its lines stand.
    fn after(found: Found, arena: Allocator, why: []const u8) Allocator.Error![]const u8 {
        return switch (found.places) {
            0 => why,
            1 => arena.print("{s}; the lines it expects stand at line {d}", .{ why, found.nearest }),
            else => arena.print("{s}; the lines it expects stand at {d} places, line {d} the nearest", .{ why, found.places, found.nearest }),
        };
    }
};

/// Looks for the lines `hunk` expects anywhere in the text but at `first`: nothing is applied
/// there, it is said. Nothing is found once `budget` lines are compared.
fn search(index: Index, hunk: Hunk, first: u64, budget: *u64) Found {
    var found: Found = .{};
    if (hunk.old_len == 0 or hunk.old_len > index.count()) return found;
    const last = index.count() - hunk.old_len + 1;
    var place: u64 = 1;
    while (place <= last) : (place += 1) {
        if (place == first) continue;
        var base = index.from(place);
        const stands = for (hunk.lines) |line| {
            if (line.kind == .added) continue;
            if (budget.* == 0) return .{};
            budget.* -= 1;
            const at = base.number;
            const text = index.text[index.at(at)..index.at(at + 1)];
            if (!std.mem.eql(u8, text, line.text)) break false;
            base.number += 1;
        } else true;
        if (!stands) continue;
        found.places += 1;
        if (found.nearest == 0 or distance(place, first) < distance(found.nearest, first)) found.nearest = place;
    }
    return found;
}

fn distance(a: u64, b: u64) u64 {
    return if (a > b) a - b else b - a;
}

/// A text being written from another with some hunks put over it.
const Writing = struct {
    index: Index,
    out: std.ArrayList(u8) = .empty,
    /// The next line of the text to write.
    next: u64 = 1,

    /// Puts `hunk` over the lines from `first` on. One that would go over a hunk before it is
    /// left out.
    fn put(w: *Writing, arena: Allocator, hunk: Hunk, first: u64) Allocator.Error!void {
        if (first < w.next) return;
        try w.out.appendSlice(arena, w.index.text[w.index.at(w.next)..w.index.at(first)]);
        try writeNew(arena, &w.out, hunk);
        w.next = first + hunk.old_len;
    }

    fn finish(w: *Writing, arena: Allocator) Allocator.Error![]const u8 {
        try w.out.appendSlice(arena, w.index.text[w.index.at(w.next)..]);
        return w.out.items;
    }
};
