//! RSS 2.0 feed of posts and series entries (newest first).

const std = @import("std");
const mem = std.mem;
const Writer = std.Io.Writer;
const md = @import("markdown.zig");
const render = @import("render.zig");
const site = @import("site.zig");

const max_items = 30;

pub fn write(w: *Writer, s: *site.Site) !void {
    const Item = struct { p: *site.Post };
    var items: std.ArrayList(Item) = .empty;
    for (s.posts.items) |p| try items.append(s.a, .{ .p = p });
    for (s.series.items) |sr| {
        for (sr.entries) |p| try items.append(s.a, .{ .p = p });
    }
    mem.sort(Item, items.items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            return mem.order(u8, x.p.updated, y.p.updated) == .gt;
        }
    }.lt);

    const base = s.cfg.base_url;
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<rss version=\"2.0\" xmlns:atom=\"http://www.w3.org/2005/Atom\">\n<channel>\n");
    try tag(w, "title", s.cfg.title);
    try w.print("<link>{s}/</link>\n", .{base});
    try tag(w, "description", if (s.cfg.description.len > 0) s.cfg.description else s.cfg.title);
    try w.print("<atom:link href=\"{s}/feed.xml\" rel=\"self\" type=\"application/rss+xml\"/>\n", .{base});
    try w.writeAll("<language>en</language>\n");

    for (items.items[0..@min(items.items.len, max_items)]) |it| {
        const p = it.p;
        const abs = try std.fmt.allocPrint(s.a, "{s}{s}", .{ base, p.url });
        try w.writeAll("<item>\n");
        const title = if (p.series) |sr| try std.fmt.allocPrint(s.a, "{s}: {s}", .{ sr.title, p.title }) else p.title;
        try tag(w, "title", title);
        try w.print("<link>{s}</link>\n", .{abs});
        // A live log keeps one URL but changes over time; make each update a new item.
        if (p.log and p.updated.len > 0) {
            try w.print("<guid isPermaLink=\"false\">{s}#{s}</guid>\n", .{ abs, p.updated });
        } else {
            try w.print("<guid>{s}</guid>\n", .{abs});
        }
        if (p.updated.len > 0) {
            try w.writeAll("<pubDate>");
            try render.rfc822(w, p.updated);
            try w.writeAll("</pubDate>\n");
        }
        const doc = try md.render(s.a, p.body, .{ .url_prefix = abs, .zones = &s.zones });
        try tag(w, "description", doc.html);
        try w.writeAll("</item>\n");
    }
    try w.writeAll("</channel>\n</rss>\n");
}

fn tag(w: *Writer, name: []const u8, value: []const u8) !void {
    try w.print("<{s}>", .{name});
    try md.escape(w, value);
    try w.print("</{s}>\n", .{name});
}
