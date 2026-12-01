//! HTML for every page type, plus date helpers.

const std = @import("std");
const mem = std.mem;
const Writer = std.Io.Writer;
const md = @import("markdown.zig");
const site = @import("site.zig");
const localtime = @import("localtime.zig");
const Site = site.Site;
const Post = site.Post;
const Series = site.Series;
const Asset = site.Asset;

const base_template = @embedFile("templates/base.html");

pub const Head = struct { math: bool = false, code: bool = false, time: bool = false };

const katex = "https://cdnjs.cloudflare.com/ajax/libs/KaTeX/0.16.11";
const hljs = "https://cdnjs.cloudflare.com/ajax/libs/highlight.js/11.10.0";

const math_head =
    \\<link rel="stylesheet" href="
++ katex ++
    \\/katex.min.css">
    \\<script defer src="
++ katex ++
    \\/katex.min.js"></script>
    \\<script>document.addEventListener("DOMContentLoaded",function(){document.querySelectorAll(".math").forEach(function(e){katex.render(e.textContent,e,{displayMode:e.classList.contains("display"),throwOnError:false})})});</script>
    \\
;

const code_head =
    \\<link rel="stylesheet" media="(prefers-color-scheme: light)" href="
++ hljs ++
    \\/styles/github.min.css">
    \\<link rel="stylesheet" media="(prefers-color-scheme: dark)" href="
++ hljs ++
    \\/styles/github-dark.min.css">
    \\<script defer src="
++ hljs ++
    \\/highlight.min.js"></script>
    \\<script defer src="
++ hljs ++
    \\/languages/verilog.min.js"></script>
    \\<script defer src="
++ hljs ++
    \\/languages/vhdl.min.js"></script>
    \\<script defer src="
++ hljs ++
    \\/languages/tcl.min.js"></script>
    \\<script>document.addEventListener("DOMContentLoaded",function(){hljs.highlightAll()});</script>
    \\
;

/// Wraps `content` in the base template.
pub fn page(w: *Writer, s: *Site, title: ?[]const u8, description: []const u8, head: Head, content: []const u8) !void {
    var rest: []const u8 = base_template;
    while (mem.find(u8, rest, "{{")) |open| {
        try w.writeAll(rest[0..open]);
        const close = mem.findPos(u8, rest, open, "}}") orelse break;
        const key = rest[open + 2 .. close];
        rest = rest[close + 2 ..];

        if (mem.eql(u8, key, "page_title")) {
            if (title) |t| {
                try esc(w, t);
                try w.writeAll(" · ");
            }
            try esc(w, s.cfg.title);
        } else if (mem.eql(u8, key, "description")) {
            try esc(w, if (description.len > 0) description else s.cfg.description);
        } else if (mem.eql(u8, key, "site_title")) {
            try esc(w, s.cfg.title);
        } else if (mem.eql(u8, key, "author")) {
            try esc(w, s.cfg.author);
        } else if (mem.eql(u8, key, "year")) {
            try w.writeAll(s.year);
        } else if (mem.eql(u8, key, "head")) {
            if (head.math) try w.writeAll(math_head);
            if (head.code) try w.writeAll(code_head);
            if (head.time) try w.writeAll(localtime.script);
        } else if (mem.eql(u8, key, "nav")) {
            try w.writeAll("<a href=\"/\">Posts</a>");
            for (s.pages.items) |p| {
                try w.print("<a href=\"{s}\">", .{p.url});
                try esc(w, p.title);
                try w.writeAll("</a>");
            }
            try w.writeAll("<a href=\"/feed.xml\">RSS</a>");
        } else if (mem.eql(u8, key, "banner")) {
            try banner(w, s);
        } else if (mem.eql(u8, key, "content")) {
            try w.writeAll(content);
        }
    }
    try w.writeAll(rest);
}

/// Preview-only banner listing build problems.
fn banner(w: *Writer, s: *Site) !void {
    if (!s.opts.include_drafts) return;
    try w.writeAll("<div class=\"preview-banner\"><strong>Local preview</strong>: drafts are visible. Refresh after saving to rebuild.");
    if (s.problems.items.len > 0) {
        try w.writeAll("<ul>");
        for (s.problems.items) |p| {
            try w.writeAll(if (p.fatal) "<li class=\"fatal\">" else "<li>");
            try esc(w, p.msg);
            try w.writeAll("</li>");
        }
        try w.writeAll("</ul>");
    }
    try w.writeAll("</div>\n");
}

pub fn postBody(w: *Writer, s: *Site, p: *Post) !void {
    try w.writeAll("<article class=\"post\">\n");
    if (p.series) |sr| {
        try w.print("<p class=\"kicker\"><a href=\"{s}\">", .{sr.url});
        try esc(w, sr.title);
        try w.print("</a> · Entry {d} of {d}</p>\n", .{ p.index + 1, sr.entries.len });
    }
    try w.writeAll("<h1>");
    try esc(w, p.title);
    try w.writeAll("</h1>\n");
    try metaLine(w, p.date, p.updated, p.draft, p.log);

    if (p.log) try toc(w, p.doc.headings, "Entries");

    try w.writeAll("<div class=\"content\">\n");
    try w.writeAll(p.doc.html);
    try w.writeAll("</div>\n");
    try assetSections(w, s, p.gallery, p.attachments);

    if (p.series) |sr| {
        try w.writeAll("<nav class=\"series-nav\">");
        if (p.index > 0) {
            const prev = sr.entries[p.index - 1];
            try w.print("<a class=\"prev\" href=\"{s}\">← ", .{prev.url});
            try esc(w, prev.title);
            try w.writeAll("</a>");
        } else try w.writeAll("<span></span>");
        try w.print("<a class=\"all\" href=\"{s}\">All entries</a>", .{sr.url});
        if (p.index + 1 < sr.entries.len) {
            const next = sr.entries[p.index + 1];
            try w.print("<a class=\"next\" href=\"{s}\">", .{next.url});
            try esc(w, next.title);
            try w.writeAll(" →</a>");
        } else try w.writeAll("<span></span>");
        try w.writeAll("</nav>\n");
    }
    try w.writeAll("</article>\n");
}

/// Writes the series page body. Returns which scripts the page needs.
pub fn seriesBody(w: *Writer, s: *Site, sr: *Series) !Head {
    var head: Head = .{ .math = sr.intro_doc.has_math, .code = sr.intro_doc.has_code, .time = sr.intro_doc.has_time };

    try w.writeAll("<article class=\"series\">\n<p class=\"kicker\">Series · ");
    try w.print("{d} {s}", .{ sr.entries.len, if (sr.entries.len == 1) "entry" else "entries" });
    if (sr.updated.len > 0) {
        try w.writeAll(" · updated ");
        try timeTag(w, sr.updated);
    }
    if (sr.draft) try w.writeAll(" · <span class=\"badge\">draft</span>");
    try w.writeAll("</p>\n<h1>");
    try esc(w, sr.title);
    try w.writeAll("</h1>\n");
    if (sr.intro_doc.html.len > 0) {
        try w.writeAll("<div class=\"content\">\n");
        try w.writeAll(sr.intro_doc.html);
        try w.writeAll("</div>\n");
    }

    const order = try s.a.dupe(*Post, sr.entries);
    if (sr.newest_first) mem.reverse(*Post, order);

    if (sr.entries.len == 0) {
        try w.writeAll("<p class=\"empty\">No entries yet.</p>\n");
    } else if (sr.full) {
        try w.writeAll("<nav class=\"toc\"><h2>Entries</h2><ol>");
        for (order) |p| {
            try w.print("<li><a href=\"#{s}\">", .{p.slug});
            try esc(w, p.title);
            try w.writeAll("</a>");
            if (p.date.len > 0) {
                try w.writeAll(" <span class=\"date\">");
                try formatDate(w, p.date);
                try w.writeAll("</span>");
            }
            try w.writeAll("</li>");
        }
        try w.writeAll("</ol></nav>\n");
        for (order) |p| {
            // Re-render with links pointing into the entry's own folder.
            const doc = try md.render(s.a, p.body, .{
                .url_prefix = p.url,
                .id_prefix = try std.fmt.allocPrint(s.a, "{s}-", .{p.slug}),
                .zones = &s.zones,
            });
            head.math = head.math or doc.has_math;
            head.code = head.code or doc.has_code;
            head.time = head.time or doc.has_time;
            try w.print("<section class=\"entry\" id=\"{s}\">\n<h2><a href=\"{s}\">", .{ p.slug, p.url });
            try esc(w, p.title);
            try w.writeAll("</a></h2>\n");
            try metaLine(w, p.date, p.updated, p.draft, false);
            try w.writeAll("<div class=\"content\">\n");
            try w.writeAll(doc.html);
            try w.writeAll("</div>\n");
            try assetSections(w, s, p.gallery, p.attachments);
            try w.writeAll("</section>\n");
        }
    } else {
        try w.writeAll("<ol class=\"entries\">\n");
        for (order) |p| {
            try w.writeAll("<li>");
            if (p.date.len > 0) try timeTag(w, p.date);
            try w.print("<a href=\"{s}\">", .{p.url});
            try esc(w, p.title);
            try w.writeAll("</a>");
            if (p.draft) try w.writeAll(" <span class=\"badge\">draft</span>");
            if (p.summary.len > 0) {
                try w.writeAll("<p>");
                try esc(w, p.summary);
                try w.writeAll("</p>");
            }
            try w.writeAll("</li>\n");
        }
        try w.writeAll("</ol>\n");
    }
    try assetSections(w, s, sr.gallery, sr.attachments);
    try w.writeAll("</article>\n");
    return head;
}

pub fn homeBody(w: *Writer, s: *Site) !void {
    const Item = struct { url: []const u8, title: []const u8, summary: []const u8, updated: []const u8, series: ?*Series, post: ?*Post };
    var items: std.ArrayList(Item) = .empty;
    for (s.series.items) |sr| try items.append(s.a, .{ .url = sr.url, .title = sr.title, .summary = sr.summary, .updated = sr.updated, .series = sr, .post = null });
    for (s.posts.items) |p| try items.append(s.a, .{ .url = p.url, .title = p.title, .summary = p.summary, .updated = p.updated, .series = null, .post = p });
    mem.sort(Item, items.items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            return mem.order(u8, x.updated, y.updated) == .gt;
        }
    }.lt);

    if (s.cfg.description.len > 0) {
        try w.writeAll("<p class=\"tagline\">");
        try esc(w, s.cfg.description);
        try w.writeAll("</p>\n");
    }
    if (items.items.len == 0) {
        try w.writeAll("<p class=\"empty\">Nothing published yet.</p>\n");
        return;
    }
    try w.writeAll("<ul class=\"post-list\">\n");
    for (items.items) |it| {
        try w.print("<li>\n<h2><a href=\"{s}\">", .{it.url});
        try esc(w, it.title);
        try w.writeAll("</a>");
        if (it.series) |sr| {
            try w.print(" <span class=\"badge\">series · {d} {s}</span>", .{ sr.entries.len, if (sr.entries.len == 1) "entry" else "entries" });
            if (sr.draft) try w.writeAll(" <span class=\"badge\">draft</span>");
        } else if (it.post) |p| {
            if (p.log) try w.writeAll(" <span class=\"badge\">live log</span>");
            if (p.draft) try w.writeAll(" <span class=\"badge\">draft</span>");
        }
        try w.writeAll("</h2>\n");
        if (it.summary.len > 0) {
            try w.writeAll("<p>");
            try esc(w, it.summary);
            try w.writeAll("</p>\n");
        }
        try w.writeAll("<p class=\"meta\">");
        if (it.updated.len > 0) {
            try w.writeAll(if (it.series != null or (it.post != null and it.post.?.log)) "Updated " else "");
            try timeTag(w, it.updated);
        }
        if (it.series) |sr| {
            if (sr.entries.len > 0) {
                const latest = sr.entries[sr.entries.len - 1];
                try w.print(" · latest: <a href=\"{s}\">", .{latest.url});
                try esc(w, latest.title);
                try w.writeAll("</a>");
            }
        }
        try w.writeAll("</p>\n</li>\n");
    }
    try w.writeAll("</ul>\n");
}

fn metaLine(w: *Writer, date: []const u8, updated: []const u8, draft: bool, log: bool) !void {
    if (date.len == 0 and !draft) return;
    try w.writeAll("<p class=\"meta\">");
    if (date.len > 0) {
        if (log) try w.writeAll("Started ");
        try timeTag(w, date);
    }
    if (updated.len > 0 and !mem.eql(u8, updated, date)) {
        try w.writeAll(if (date.len > 0) " · updated " else "Updated ");
        try timeTag(w, updated);
    }
    if (draft) try w.writeAll(" <span class=\"badge\">draft</span>");
    try w.writeAll("</p>\n");
}

fn toc(w: *Writer, headings: []const md.Heading, label: []const u8) !void {
    var n: usize = 0;
    for (headings) |h| {
        if (h.level == 2) n += 1;
    }
    if (n < 2) return;
    try w.print("<nav class=\"toc\"><h2>{s}</h2><ol>", .{label});
    for (headings) |h| {
        if (h.level != 2) continue;
        try w.print("<li><a href=\"#{s}\">{s}</a></li>", .{ h.id, h.html });
    }
    try w.writeAll("</ol></nav>\n");
}

fn assetSections(w: *Writer, s: *Site, gallery: []const Asset, attachments: []const Asset) !void {
    _ = s;
    if (gallery.len > 0) {
        try w.writeAll("<section class=\"gallery\">\n<h2>Gallery</h2>\n<div class=\"grid\">\n");
        for (gallery) |g| {
            try w.writeAll("<figure><a href=\"/");
            try md.encodeUrl(w, g.rel);
            try w.writeAll("\"><img src=\"/");
            try md.encodeUrl(w, g.rel);
            try w.writeAll("\" alt=\"");
            try esc(w, g.name);
            try w.writeAll("\" loading=\"lazy\"></a><figcaption>");
            try esc(w, stem(g.name));
            try w.writeAll("</figcaption></figure>\n");
        }
        try w.writeAll("</div>\n</section>\n");
    }
    if (attachments.len > 0) {
        try w.writeAll("<section class=\"attachments\">\n<h2>Files</h2>\n<ul>\n");
        for (attachments) |f| {
            try w.writeAll("<li><a href=\"/");
            try md.encodeUrl(w, f.rel);
            try w.writeAll("\">");
            try esc(w, f.name);
            try w.writeAll("</a> <span class=\"size\">");
            try fileSize(w, f.size);
            try w.writeAll("</span></li>\n");
        }
        try w.writeAll("</ul>\n</section>\n");
    }
}

fn stem(name: []const u8) []const u8 {
    const base = std.fs.path.basename(name);
    const ext = std.fs.path.extension(base);
    return base[0 .. base.len - ext.len];
}

fn fileSize(w: *Writer, size: u64) !void {
    const f: f64 = @floatFromInt(size);
    if (size < 1024) {
        try w.print("{d} B", .{size});
    } else if (size < 1024 * 1024) {
        try w.print("{d:.1} KB", .{f / 1024.0});
    } else {
        try w.print("{d:.1} MB", .{f / (1024.0 * 1024.0)});
    }
}

pub fn esc(w: *Writer, s: []const u8) !void {
    try md.escape(w, s);
}

// ----------------------------------------------------------------------
// Dates (always YYYY-MM-DD strings)
// ----------------------------------------------------------------------

const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const day_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };

pub fn isDate(s: []const u8) bool {
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return false;
    for (s, 0..) |c, i| {
        if (i == 4 or i == 7) continue;
        if (!std.ascii.isDigit(c)) return false;
    }
    const m = std.fmt.parseInt(u8, s[5..7], 10) catch return false;
    const d = std.fmt.parseInt(u8, s[8..10], 10) catch return false;
    return m >= 1 and m <= 12 and d >= 1 and d <= 31;
}

const Ymd = struct { y: u32, m: u8, d: u8 };

fn ymd(s: []const u8) Ymd {
    return .{
        .y = std.fmt.parseInt(u32, s[0..4], 10) catch 1970,
        .m = std.fmt.parseInt(u8, s[5..7], 10) catch 1,
        .d = std.fmt.parseInt(u8, s[8..10], 10) catch 1,
    };
}

/// "2026-11-30" → "November 30, 2026"
pub fn formatDate(w: *Writer, s: []const u8) !void {
    if (!isDate(s)) return w.writeAll(s);
    const v = ymd(s);
    try w.print("{s} {d}, {d}", .{ month_names[v.m - 1], v.d, v.y });
}

fn timeTag(w: *Writer, s: []const u8) !void {
    try w.print("<time datetime=\"{s}\">", .{s});
    try formatDate(w, s);
    try w.writeAll("</time>");
}

/// "2026-11-30" → "Mon, 30 Nov 2026 00:00:00 +0000"
pub fn rfc822(w: *Writer, s: []const u8) !void {
    const v = ymd(s);
    // Sakamoto's day-of-week algorithm.
    const t = [_]u32{ 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 };
    const y = if (v.m < 3) v.y - 1 else v.y;
    const dow = (y + y / 4 - y / 100 + y / 400 + t[v.m - 1] + v.d) % 7;
    try w.print("{s}, {d:0>2} {s} {d} 00:00:00 +0000", .{ day_names[dow], v.d, month_names[v.m - 1][0..3], v.y });
}

test "dates" {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try rfc822(&w, "2026-11-30");
    try std.testing.expectEqualStrings("Mon, 30 Nov 2026 00:00:00 +0000", w.buffered());
    try std.testing.expect(isDate("2026-01-05"));
    try std.testing.expect(!isDate("2026-13-05"));
    try std.testing.expect(!isDate("26-1-5"));
}
