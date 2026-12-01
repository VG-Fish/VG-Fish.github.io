//! Tiny `key: value` metadata parser.
//!
//! Used for markdown front matter (between `---` lines at the top of a file)
//! and for `site.conf`. Lines starting with `#` are comments.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Pair = struct { key: []const u8, value: []const u8 };

pub const Meta = struct {
    pairs: []const Pair = &.{},

    pub fn get(m: Meta, key: []const u8) ?[]const u8 {
        // Last one wins, so a later line can override an earlier one.
        var i = m.pairs.len;
        while (i > 0) {
            i -= 1;
            if (std.ascii.eqlIgnoreCase(m.pairs[i].key, key)) {
                const v = m.pairs[i].value;
                return if (v.len == 0) null else v;
            }
        }
        return null;
    }

    pub fn flag(m: Meta, key: []const u8) bool {
        const v = m.get(key) orelse return false;
        return std.ascii.eqlIgnoreCase(v, "true") or std.ascii.eqlIgnoreCase(v, "yes") or
            std.mem.eql(u8, v, "1");
    }
};

pub const Doc = struct {
    meta: Meta,
    body: []const u8,
};

/// Splits optional front matter off the top of a markdown document.
pub fn parse(a: Allocator, src_in: []const u8) Allocator.Error!Doc {
    var src = src_in;
    if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) src = src[3..]; // UTF-8 BOM

    const first_end = std.mem.indexOfScalar(u8, src, '\n') orelse return .{ .meta = .{}, .body = src };
    if (!std.mem.eql(u8, trimRight(src[0..first_end]), "---")) return .{ .meta = .{}, .body = src };

    var pos = first_end + 1;
    while (pos <= src.len) {
        const end = std.mem.indexOfScalarPos(u8, src, pos, '\n') orelse src.len;
        const line = trimRight(src[pos..end]);
        if (std.mem.eql(u8, line, "---") or std.mem.eql(u8, line, "...")) {
            const meta = try parsePairs(a, src[first_end + 1 .. pos]);
            const body_start = @min(end + 1, src.len);
            return .{ .meta = meta, .body = src[body_start..] };
        }
        if (end == src.len) break;
        pos = end + 1;
    }
    // No closing fence: treat the whole thing as body.
    return .{ .meta = .{}, .body = src };
}

pub fn parsePairs(a: Allocator, text: []const u8) Allocator.Error!Meta {
    var pairs: std.ArrayList(Pair) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        var value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (value.len >= 2 and ((value[0] == '"' and value[value.len - 1] == '"') or
            (value[0] == '\'' and value[value.len - 1] == '\'')))
        {
            value = value[1 .. value.len - 1];
        }
        if (key.len == 0) continue;
        try pairs.append(a, .{ .key = key, .value = value });
    }
    return .{ .pairs = pairs.items };
}

fn trimRight(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, " \t\r");
}

test "front matter is split from body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(),
        \\---
        \\title: "Hello: World"
        \\date: 2026-11-30
        \\# draft: true
        \\log: yes
        \\---
        \\Body here
    );
    try std.testing.expectEqualStrings("Hello: World", doc.meta.get("title").?);
    try std.testing.expectEqualStrings("2026-11-30", doc.meta.get("date").?);
    try std.testing.expect(!doc.meta.flag("draft"));
    try std.testing.expect(doc.meta.flag("log"));
    try std.testing.expectEqualStrings("Body here", doc.body);
}

test "no front matter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "# Just markdown\n---\nmore");
    try std.testing.expectEqual(@as(usize, 0), doc.meta.pairs.len);
    try std.testing.expectEqualStrings("# Just markdown\n---\nmore", doc.body);
}

test "empty values read as missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parse(arena.allocator(), "---\nsummary:\n---\n");
    try std.testing.expect(doc.meta.get("summary") == null);
    try std.testing.expectEqualStrings("", doc.body);
}
