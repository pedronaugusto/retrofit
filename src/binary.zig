//! git's binary patch: a file's bytes, or a delta over the bytes it had, deflated and written
//! in base 85 (git-diff's `--binary`), held to the object ids its `index` line names. A hunk
//! forward is followed by the one back, and both are read: what the first makes, the second
//! turns into what was there.

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const flate = std.compress.flate;

/// The digits of git's base 85, by their value.
const digits = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~";

const values: [256]?u8 = blk: {
    var table: [256]?u8 = @splat(null);
    for (digits, 0..) |digit, value| table[digit] = value;
    break :blk table;
};

/// The most bytes one line of a hunk holds.
const line_bytes = 52;
/// The most deflate makes of one byte: a file cannot be larger than its hunk says it may.
const inflation = 1032;

/// One direction of a change.
pub const Hunk = struct {
    method: Method,
    /// How many bytes the data is once inflated: the file's, or the delta's.
    size: usize,
    /// The deflated bytes.
    data: []const u8,

    pub const Method = enum { literal, delta };
};

/// A binary change as a patch holds it.
pub const Change = struct {
    /// The full object ids of the file before and after, in hexadecimal. All zeros is no file.
    old: []const u8,
    new: []const u8,
    forward: Hunk,
    /// The change back, which git writes and may be left out.
    back: ?Hunk = null,
};

/// Whether `id` is no file's.
fn isNone(id: []const u8) bool {
    return std.mem.findNone(u8, id, "0") == null;
}

/// Whether `id` is an object's whole id, SHA-1's or SHA-256's.
pub fn isFull(id: []const u8) bool {
    if (id.len != 40 and id.len != 64) return false;
    for (id) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// A buffer an id is written in.
pub const IdBuffer = [64]u8;

/// The object id git gives a file that holds `bytes`: SHA-256's when `long`, else SHA-1's.
pub fn idOf(bytes: []const u8, long: bool, buffer: *IdBuffer) []const u8 {
    if (long) {
        buffer.* = std.fmt.bytesToHex(hashOf(std.crypto.hash.sha2.Sha256, bytes), .lower);
        return buffer;
    }
    buffer[0..40].* = std.fmt.bytesToHex(hashOf(std.crypto.hash.Sha1, bytes), .lower);
    return buffer[0..40];
}

fn hashOf(comptime Hash: type, bytes: []const u8) [Hash.digest_length]u8 {
    var head: [32]u8 = undefined;
    var digest: [Hash.digest_length]u8 = undefined;
    var hash: Hash = .init(.{});
    hash.update(std.mem.print(&head, "blob {d}\x00", .{bytes.len}) catch aegis.assert.never("a length has at most twenty digits"));
    hash.update(bytes);
    hash.final(&digest);
    return digest;
}

pub const ReadError = error{ OutOfMemory, Malformed };

/// The lines of a file's section after `GIT binary patch`, read as its hunks.
pub const Reading = struct {
    arena: Allocator,
    lines: []const []const u8,
    /// The largest a hunk's data may be once inflated.
    limit: aegis.units.Bytes(u64),
    /// Why a hunk was refused.
    why: []const u8 = "",

    /// The next hunk, or null when the next line begins none.
    pub fn next(r: *Reading) ReadError!?Hunk {
        if (r.lines.len == 0) return null;
        const head = ending(r.lines[0]);
        const method: Hunk.Method, const count = if (std.mem.cutPrefix(u8, head, "literal ")) |count|
            .{ .literal, count }
        else if (std.mem.cutPrefix(u8, head, "delta ")) |count|
            .{ .delta, count }
        else
            return null;
        const size = std.fmt.parseUnsigned(u32, count, 10) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => return r.fail("a hunk's size is no number a file has"),
        };
        if (aegis.units.Bytes(u64).fromRaw(size).compare(r.limit) == .gt) return r.fail("a hunk's size is above what a file is read to");
        r.lines = r.lines[1..];
        var data: std.ArrayList(u8) = .empty;
        while (r.lines.len != 0) {
            const line = ending(r.lines[0]);
            r.lines = r.lines[1..];
            if (line.len == 0) {
                // Zeros would be allocated for before a byte of the data is looked at.
                if (size / inflation > data.items.len) return r.fail("a hunk holds less than its size");
                return .{ .method = method, .size = size, .data = data.items };
            }
            if (!try decodeLine(r.arena, &data, line)) return r.fail("a line is no line of git's base 85");
        }
        return r.fail("a hunk is cut short: it ends with an empty line");
    }

    fn fail(r: *Reading, why: []const u8) ReadError {
        r.why = why;
        return error.Malformed;
    }
};

/// A line without the carriage return of one whose ending was changed.
fn ending(line: []const u8) []const u8 {
    return std.mem.cutSuffix(u8, line, "\r") orelse line;
}

/// Reads one line: a letter for how many bytes it holds, then five digits for each four of
/// them, the last four filled up. False when it is no such line.
fn decodeLine(arena: Allocator, data: *std.ArrayList(u8), line: []const u8) Allocator.Error!bool {
    const count: usize = switch (line[0]) {
        'A'...'Z' => |c| c - 'A' + 1,
        'a'...'z' => |c| c - 'a' + 27,
        else => return false,
    };
    const text = line[1..];
    const groups = std.math.divCeil(usize, count, 4) catch aegis.assert.never("four is no zero");
    if (text.len != groups * 5) return false;
    var left = count;
    for (0..groups) |group| {
        var value: u32 = 0;
        for (text[group * 5 ..][0..5]) |digit| {
            const added = values[digit] orelse return false;
            value = std.math.mul(u32, value, 85) catch |err| switch (err) {
                error.Overflow => return false,
            };
            value = std.math.add(u32, value, added) catch |err| switch (err) {
                error.Overflow => return false,
            };
        }
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .big);
        const taken = @min(left, bytes.len);
        try data.appendSlice(arena, bytes[0..taken]);
        left -= taken;
    }
    return true;
}

/// What a change makes of a file, or why it makes nothing of it.
pub const Outcome = union(enum) { made: []const u8, refused: []const u8 };

/// Applies `change` to `base`, which is empty for a file that is made. The ids hold both the
/// bytes read and those made. The result is `arena`'s, and all else is in memory of `gpa`'s that
/// is given back. `room` is how much may be made, and is less by what is.
pub fn apply(gpa: Allocator, arena: Allocator, change: Change, base: []const u8, room: *aegis.units.Bytes(u64)) Allocator.Error!Outcome {
    if (!holds(change.old, base)) return .{ .refused = "it is not the file the patch was made from" };
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const made = switch (try resultOf(scratch.allocator(), arena, change.forward, base, room.*)) {
        .made => |bytes| bytes,
        .refused => |why| return .{ .refused = why },
    };
    room.* = room.sub(.fromRaw(made.len)) catch aegis.assert.never("no more is made than there is room for");
    if (!holds(change.new, made)) return .{ .refused = "the patch does not make the file its `index` line names" };
    if (change.back) |back| {
        const again = switch (try resultOf(scratch.allocator(), scratch.allocator(), back, made, .fromRaw(base.len))) {
            .made => |bytes| std.mem.eql(u8, bytes, base),
            .refused => false,
        };
        if (!again) return .{ .refused = "the patch's hunk back does not make the file it was made from" };
    }
    return .{ .made = made };
}

/// Whether the file `id` names holds `bytes`. No file holds none.
fn holds(id: []const u8, bytes: []const u8) bool {
    if (isNone(id)) return bytes.len == 0;
    var buffer: IdBuffer = undefined;
    return std.mem.eql(u8, id, idOf(bytes, id.len == 64, &buffer));
}

/// What `hunk` makes of `base`, at most `most` bytes, in `arena`'s memory.
fn resultOf(scratch: Allocator, arena: Allocator, hunk: Hunk, base: []const u8, most: aegis.units.Bytes(u64)) Allocator.Error!Outcome {
    const too_much = "the patch's binary changes make more than a patch may";
    switch (hunk.method) {
        .literal => {
            if (aegis.units.Bytes(u64).fromRaw(hunk.size).compare(most) == .gt) return .{ .refused = too_much };
            return if (try inflate(scratch, arena, hunk.data, hunk.size)) |made| .{ .made = made } else .{ .refused = not_inflated };
        },
        .delta => {
            const data = try inflate(scratch, scratch, hunk.data, hunk.size) orelse return .{ .refused = not_inflated };
            const delta = Delta.of(data) orelse return .{ .refused = no_delta };
            if (aegis.units.Bytes(u64).fromRaw(delta.to).compare(most) == .gt) return .{ .refused = too_much };
            return if (try delta.apply(arena, base)) |made| .{ .made = made } else .{ .refused = no_delta };
        },
    }
}

const not_inflated = "the patch's binary data does not inflate to its size";
const no_delta = "the patch's binary delta is not one over the file";

/// The `size` bytes that `data` is deflated from, as zlib wraps them, or null when it is not:
/// `arena`'s, and the window they are read through `scratch`'s.
fn inflate(scratch: Allocator, arena: Allocator, data: []const u8, size: usize) Allocator.Error!?[]const u8 {
    var in: Io.Reader = .fixed(data);
    var stream: flate.Decompress = .init(&in, .zlib, try scratch.alloc(u8, flate.max_window_len));
    const out = try arena.alloc(u8, size);
    const read = stream.reader.readSliceShort(out) catch |err| switch (err) {
        error.ReadFailed => return null,
    };
    if (read != size) return null;
    // Past the last byte is the stream's end, and nothing more.
    _ = stream.reader.takeByte() catch |err| return switch (err) {
        error.EndOfStream => out,
        error.ReadFailed => null,
    };
    return null;
}

/// `bytes` deflated as zlib wraps them, the same on every system.
fn deflate(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    // The compressor asks that its output has room from the start.
    var out: Io.Writer.Allocating = try .initCapacity(arena, 64);
    var stream = flate.Compress.init(&out.writer, try arena.alloc(u8, flate.max_window_len), .zlib, .default) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    stream.writer.writeAll(bytes) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    stream.finish() catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.written();
}

/// A delta as gitformat-pack's "Deltified representation" writes one: the sizes of the bytes it
/// is over and of those it makes, then commands. One whose first bit is set copies from the
/// base, and any other but 0 is followed by that many bytes.
pub const Delta = struct {
    from: u64,
    to: u64,
    commands: []const u8,

    /// `data` as a delta, or null when it does not begin with two sizes.
    pub fn of(data: []const u8) ?Delta {
        var at: usize = 0;
        const from = sizeAt(data, &at) orelse return null;
        const to = sizeAt(data, &at) orelse return null;
        return .{ .from = from, .to = to, .commands = data[at..] };
    }

    /// The bytes it makes of `base`, or null when it is none over it. Room for `to` bytes is
    /// taken at once: whoever calls has held that to a limit.
    pub fn apply(delta: Delta, arena: Allocator, base: []const u8) Allocator.Error!?[]const u8 {
        if (delta.from != base.len) return null;
        const size = std.math.cast(usize, delta.to) orelse return null;
        const out = try arena.alloc(u8, size);
        var len: usize = 0;
        var at: usize = 0;
        while (at < delta.commands.len) {
            const command = delta.commands[at];
            at += 1;
            const taken = if (command & 0x80 != 0) copied: {
                var numbers: [7]u8 = @splat(0);
                for (&numbers, 0..) |*number, bit| {
                    if ((command >> @intCast(bit)) & 1 == 0) continue; // safe: below 7
                    if (at == delta.commands.len) return null;
                    number.* = delta.commands[at];
                    at += 1;
                }
                const offset = std.mem.readInt(u32, numbers[0..4], .little);
                const short = std.mem.readInt(u24, numbers[4..7], .little);
                const count: usize = if (short == 0) 0x10000 else short;
                if (offset > base.len or count > base.len - offset) return null;
                break :copied base[offset..][0..count];
            } else added: {
                if (command == 0 or command > delta.commands.len - at) return null;
                defer at += command;
                break :added delta.commands[at..][0..command];
            };
            if (taken.len > size - len) return null;
            @memcpy(out[len..][0..taken.len], taken);
            len += taken.len;
        }
        return if (len == size) out else null;
    }
};

/// The size at `at` in a delta, seven bits a byte, the lowest first.
fn sizeAt(delta: []const u8, at: *usize) ?u64 {
    var size: u64 = 0;
    var shift: u6 = 0;
    while (at.* < delta.len) {
        const byte = delta[at.*];
        at.* += 1;
        size |= @as(u64, byte & 0x7f) << shift;
        if (byte & 0x80 == 0) return size;
        if (shift > 48) return null;
        shift += 7;
    }
    return null;
}

/// Writes `new` in the place of `old` as the hunks of git's binary patch: `GIT binary patch`,
/// the hunk forward and the one back, each the shorter of the bytes and a delta over the
/// other's.
pub fn write(arena: Allocator, w: *Io.Writer, old: []const u8, new: []const u8) (Allocator.Error || Io.Writer.Error)!void {
    try w.writeAll("GIT binary patch\n");
    try writeHunk(arena, w, old, new);
    try writeHunk(arena, w, new, old);
}

fn writeHunk(arena: Allocator, w: *Io.Writer, from: []const u8, to: []const u8) (Allocator.Error || Io.Writer.Error)!void {
    const literal = try deflate(arena, to);
    if (from.len != 0 and to.len != 0) {
        const delta = try makeDelta(arena, from, to);
        const deflated = try deflate(arena, delta);
        if (deflated.len < literal.len) return writeLines(w, .delta, delta.len, deflated);
    }
    try writeLines(w, .literal, to.len, literal);
}

fn writeLines(w: *Io.Writer, method: Hunk.Method, size: usize, data: []const u8) Io.Writer.Error!void {
    try w.print("{t} {d}\n", .{ method, size });
    var rest = data;
    while (rest.len != 0) {
        const line = rest[0..@min(rest.len, line_bytes)];
        rest = rest[line.len..];
        const count: u8 = @intCast(line.len); // safe: at most 52
        try w.writeByte(if (count <= 26) 'A' + count - 1 else 'a' + count - 27);
        var at: usize = 0;
        while (at < line.len) : (at += 4) {
            var bytes: [4]u8 = @splat(0);
            const group = line[at..@min(line.len, at + 4)];
            @memcpy(bytes[0..group.len], group);
            var value = std.mem.readInt(u32, &bytes, .big);
            var text: [5]u8 = undefined;
            var i: usize = text.len;
            while (i != 0) {
                i -= 1;
                text[i] = digits[value % 85];
                value /= 85;
            }
            try w.writeAll(&text);
        }
        try w.writeByte('\n');
    }
    try w.writeByte('\n');
}

/// The bytes a copy is looked for by: shorter ones cost as much as they save.
const block = 16;
/// The most one command copies, and the most one adds.
const copy_bytes = 0xffff;
const add_bytes = 0x7f;

/// A delta that makes `to` of `from`: each run of `to` that begins with a block of `from`, as
/// long as it goes on both ways, is copied, and the rest is added.
pub fn makeDelta(arena: Allocator, from: []const u8, to: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try putSize(arena, &out, from.len);
    try putSize(arena, &out, to.len);
    // The place of a block of `from` by its hash, and one: the first of several.
    const slots = try arena.alloc(u32, std.math.ceilPowerOfTwoAssert(usize, @max(16, from.len / block * 2))); // safe: an eighth of what is in memory
    @memset(slots, 0);
    var place: usize = 0;
    while (from.len - place >= block) : (place += block) {
        const slot = &slots[hashBlock(from[place..][0..block]) & (slots.len - 1)];
        if (slot.* == 0) slot.* = std.math.cast(u32, place + 1) orelse break;
    }
    var added: usize = 0;
    var at: usize = 0;
    while (to.len - at >= block) {
        const slot = slots[hashBlock(to[at..][0..block]) & (slots.len - 1)];
        const start = if (slot == 0) null else @as(usize, slot - 1);
        if (start == null or !std.mem.eql(u8, from[start.?..][0..block], to[at..][0..block])) {
            at += 1;
            continue;
        }
        var source = start.?;
        while (at > added and source != 0 and from[source - 1] == to[at - 1]) {
            source -= 1;
            at -= 1;
        }
        const len = std.mem.findDiff(u8, from[source..], to[at..]) orelse (to.len - at);
        try putAdded(arena, &out, to[added..at]);
        try putCopies(arena, &out, source, len);
        at += len;
        added = at;
    }
    try putAdded(arena, &out, to[added..]);
    return out.items;
}

fn hashBlock(bytes: *const [block]u8) usize {
    const low = std.mem.readInt(u64, bytes[0..8], .little);
    const high = std.mem.readInt(u64, bytes[8..16], .little);
    const mixed = (low ^ std.math.rotl(u64, high, 29)) *% 0x9e3779b97f4a7c15;
    return @truncate(mixed >> 32);
}

fn putSize(arena: Allocator, out: *std.ArrayList(u8), size: usize) Allocator.Error!void {
    var rest = size;
    while (rest > 0x7f) : (rest >>= 7) try out.append(arena, 0x80 | @as(u8, @intCast(rest & 0x7f))); // safe: seven bits
    try out.append(arena, @intCast(rest)); // safe: at most 0x7f
}

fn putAdded(arena: Allocator, out: *std.ArrayList(u8), bytes: []const u8) Allocator.Error!void {
    var rest = bytes;
    while (rest.len != 0) {
        const part = rest[0..@min(rest.len, add_bytes)];
        rest = rest[part.len..];
        try out.append(arena, @intCast(part.len)); // safe: at most 0x7f
        try out.appendSlice(arena, part);
    }
}

fn putCopies(arena: Allocator, out: *std.ArrayList(u8), source: usize, len: usize) Allocator.Error!void {
    var from = source;
    var rest = len;
    while (rest != 0) {
        const count = @min(rest, copy_bytes);
        var numbers: [6]u8 = undefined;
        std.mem.writeInt(u32, numbers[0..4], @intCast(from), .little); // safe: a block's place fits, as `makeDelta` keeps it
        std.mem.writeInt(u16, numbers[4..6], @intCast(count), .little); // safe: at most 0xffff
        const command = out.items.len;
        try out.append(arena, 0x80);
        for (numbers, 0..) |number, bit| {
            if (number == 0) continue;
            out.items[command] |= @as(u8, 1) << @intCast(bit); // safe: below 6
            try out.append(arena, number);
        }
        from += count;
        rest -= count;
    }
}
