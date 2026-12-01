//! Reads `content/`, renders every page, and writes the static site.
//!
//! Layout rules:
//!   content/<name>.md                 → /<name>/            (page, e.g. about)
//!   content/posts/<slug>/index.md     → /posts/<slug>/      (single post)
//!   content/posts/<slug>/_series.md   → /posts/<slug>/      (series index)
//!   content/posts/<slug>/<entry>/index.md → /posts/<slug>/<entry>/
//! Every non-markdown file inside a post folder is copied next to the page.
//! Images the markdown doesn't reference go in the gallery, other files in
//! the attachments list.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const mem = std.mem;

const md = @import("markdown.zig");
const fm = @import("frontmatter.zig");
const render = @import("render.zig");
const feed = @import("feed.zig");
const localtime = @import("localtime.zig");

pub const Config = struct {
    title: []const u8 = "My Blog",
    author: []const u8 = "",
    base_url: []const u8 = "",
    description: []const u8 = "",
    repo: []const u8 = "",
    /// IANA zone your {{time='…'}} tags are written in.
    timezone: []const u8 = "",
};

pub fn loadConfig(a: Allocator, io: Io) !Config {
    const text = Dir.cwd().readFileAlloc(io, "site.conf", a, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    const meta = try fm.parsePairs(a, text);
    return .{
        .title = meta.get("title") orelse "My Blog",
        .author = meta.get("author") orelse "",
        .base_url = mem.trimEnd(u8, meta.get("base_url") orelse "", "/"),
        .description = meta.get("description") orelse "",
        .repo = meta.get("repo") orelse "",
        .timezone = meta.get("timezone") orelse "",
    };
}

pub const Options = struct {
    out_dir: []const u8 = "public",
    include_drafts: bool = false,
    /// Delete the output directory first. When false, unchanged assets are
    /// not copied again (used by the preview server).
    clean: bool = true,
};

pub const Problem = struct { fatal: bool, msg: []const u8 };

pub const Report = struct {
    problems: []const Problem,
    pages: usize,
    files: usize,

    pub fn hasFatal(r: Report) bool {
        for (r.problems) |p| if (p.fatal) return true;
        return false;
    }
};

pub const Asset = struct {
    /// Path relative to content/ (and to the output dir).
    rel: []const u8,
    /// Path relative to the owning post folder.
    name: []const u8,
    size: u64,
    image: bool,
};

pub const Post = struct {
    slug: []const u8,
    /// Folder relative to content/ ("" for top-level pages).
    dir: []const u8,
    url: []const u8,
    out_path: []const u8,
    src_path: []const u8,
    title: []const u8,
    date: []const u8,
    updated: []const u8,
    summary: []const u8,
    draft: bool,
    log: bool,
    body: []const u8,
    assets: []Asset = &.{},
    series: ?*Series = null,
    index: usize = 0,
    doc: md.Result = undefined,
    gallery: []const Asset = &.{},
    attachments: []const Asset = &.{},
};

pub const Series = struct {
    slug: []const u8,
    dir: []const u8,
    url: []const u8,
    out_path: []const u8,
    src_path: []const u8,
    title: []const u8,
    summary: []const u8,
    draft: bool,
    /// `display: full` renders every entry inline on the series page.
    full: bool,
    newest_first: bool,
    intro: []const u8,
    intro_doc: md.Result = undefined,
    assets: []Asset = &.{},
    gallery: []const Asset = &.{},
    attachments: []const Asset = &.{},
    /// Chronological (oldest first).
    entries: []*Post = &.{},
    date: []const u8 = "",
    updated: []const u8 = "",
};

pub const Site = struct {
    a: Allocator,
    io: Io,
    cfg: Config,
    opts: Options,
    year: []const u8,
    content: Dir,
    out: Dir,
    zones: localtime.Zones,
    pages: std.ArrayList(*Post) = .empty,
    posts: std.ArrayList(*Post) = .empty,
    series: std.ArrayList(*Series) = .empty,
    problems: std.ArrayList(Problem) = .empty,
    referenced_files: std.ArrayList([]const u8) = .empty,
    copied: std.StringHashMapUnmanaged(void) = .empty,
    pages_written: usize = 0,
    files_copied: usize = 0,

    pub fn problem(s: *Site, fatal: bool, comptime fmt: []const u8, args: anytype) !void {
        try s.problems.append(s.a, .{ .fatal = fatal, .msg = try std.fmt.allocPrint(s.a, fmt, args) });
    }

    fn keep(s: *Site, draft: bool) bool {
        return !draft or s.opts.include_drafts;
    }

    fn exists(s: *Site, path: []const u8) bool {
        _ = s.content.statFile(s.io, path, .{}) catch return false;
        return true;
    }

    fn join(s: *Site, parts: []const []const u8) ![]const u8 {
        var list: std.ArrayList(u8) = .empty;
        for (parts) |p| {
            if (p.len == 0) continue;
            if (list.items.len > 0 and list.items[list.items.len - 1] != '/') try list.append(s.a, '/');
            try list.appendSlice(s.a, p);
        }
        return list.items;
    }

    // ------------------------------------------------------------------
    // Scanning
    // ------------------------------------------------------------------

    fn scan(s: *Site) !void {
        // Top-level pages (about.md, …).
        for (try s.listNames(s.content, .file)) |name| {
            if (!mem.endsWith(u8, name, ".md") or name[0] == '_') continue;
            const slug = name[0 .. name.len - 3];
            const p = try s.loadDoc(name, "", slug, try std.fmt.allocPrint(s.a, "/{s}/", .{slug}));
            if (s.keep(p.draft)) try s.pages.append(s.a, p);
        }

        var posts_dir = s.content.openDir(s.io, "posts", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer posts_dir.close(s.io);

        for (try s.listNames(posts_dir, .directory)) |name| {
            const dir = try s.join(&.{ "posts", name });
            if (s.exists(try s.join(&.{ dir, "_series.md" }))) {
                const sr = try s.loadSeries(dir, name);
                if (s.keep(sr.draft)) try s.series.append(s.a, sr);
            } else if (s.exists(try s.join(&.{ dir, "index.md" }))) {
                const p = try s.loadDoc(try s.join(&.{ dir, "index.md" }), dir, name, try std.fmt.allocPrint(s.a, "/{s}/", .{dir}));
                p.assets = try s.collectAssets(dir, false);
                if (s.keep(p.draft)) try s.posts.append(s.a, p);
            } else {
                try s.problem(false, "content/{s}/ has no index.md or _series.md, so it was skipped", .{dir});
            }
        }
    }

    /// Sorted names of the files or directories (not hidden) inside `d`.
    fn listNames(s: *Site, d: Dir, kind: std.Io.File.Kind) ![]const []const u8 {
        const it_dir = d; // must have been opened with .iterate = true
        var names: std.ArrayList([]const u8) = .empty;
        var it = it_dir.iterate();
        while (try it.next(s.io)) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            var k = e.kind;
            if (k != .file and k != .directory) {
                const st = it_dir.statFile(s.io, e.name, .{}) catch continue;
                k = st.kind;
            }
            if (k == kind) try names.append(s.a, try s.a.dupe(u8, e.name));
        }
        mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return naturalLess(x, y);
            }
        }.lt);
        return names.items;
    }

    fn loadDoc(s: *Site, src_path: []const u8, dir: []const u8, slug: []const u8, url: []const u8) !*Post {
        const src = try s.content.readFileAlloc(s.io, src_path, s.a, .limited(16 << 20));
        const doc = try fm.parse(s.a, src);
        const meta = doc.meta;

        var date = meta.get("date") orelse datePrefix(slug) orelse "";
        if (date.len > 0 and !render.isDate(date)) {
            try s.problem(true, "content/{s}: date \"{s}\" must look like YYYY-MM-DD", .{ src_path, date });
            date = "";
        }
        var updated = meta.get("updated") orelse date;
        if (!render.isDate(updated)) updated = date;

        const p = try s.a.create(Post);
        p.* = .{
            .slug = slug,
            .dir = dir,
            .url = url,
            .out_path = try std.fmt.allocPrint(s.a, "{s}index.html", .{url[1..]}),
            .src_path = src_path,
            .title = meta.get("title") orelse try titleFromSlug(s.a, slug),
            .date = date,
            .updated = updated,
            .summary = meta.get("summary") orelse "",
            .draft = meta.flag("draft"),
            .log = meta.flag("log"),
            .body = doc.body,
        };
        return p;
    }

    fn loadSeries(s: *Site, dir: []const u8, slug: []const u8) !*Series {
        const src_path = try s.join(&.{ dir, "_series.md" });
        const src = try s.content.readFileAlloc(s.io, src_path, s.a, .limited(16 << 20));
        const doc = try fm.parse(s.a, src);
        const meta = doc.meta;
        const display = meta.get("display") orelse "list";
        const order = meta.get("order") orelse "newest-first";

        const sr = try s.a.create(Series);
        sr.* = .{
            .slug = slug,
            .dir = dir,
            .url = try std.fmt.allocPrint(s.a, "/{s}/", .{dir}),
            .out_path = try std.fmt.allocPrint(s.a, "{s}/index.html", .{dir}),
            .src_path = src_path,
            .title = meta.get("title") orelse try titleFromSlug(s.a, slug),
            .summary = meta.get("summary") orelse "",
            .draft = meta.flag("draft"),
            .full = std.ascii.eqlIgnoreCase(display, "full"),
            .newest_first = !std.ascii.startsWithIgnoreCase(order, "oldest"),
            .intro = doc.body,
            .date = meta.get("date") orelse "",
        };

        var series_dir = try s.content.openDir(s.io, dir, .{ .iterate = true });
        defer series_dir.close(s.io);
        var entries: std.ArrayList(*Post) = .empty;
        for (try s.listNames(series_dir, .directory)) |name| {
            const edir = try s.join(&.{ dir, name });
            const md_path = try s.join(&.{ edir, "index.md" });
            if (!s.exists(md_path)) continue;
            const p = try s.loadDoc(md_path, edir, name, try std.fmt.allocPrint(s.a, "/{s}/", .{edir}));
            if (p.date.len == 0)
                try s.problem(false, "content/{s}: no date (add `date: YYYY-MM-DD` or name the folder YYYY-MM-DD-something)", .{md_path});
            p.series = sr;
            p.assets = try s.collectAssets(edir, false);
            if (s.keep(p.draft)) try entries.append(s.a, p);
        }
        mem.sort(*Post, entries.items, {}, struct {
            fn lt(_: void, x: *Post, y: *Post) bool {
                // Undated entries go last; ties fall back to folder name.
                if (x.date.len == 0 and y.date.len != 0) return false;
                if (y.date.len == 0 and x.date.len != 0) return true;
                const c = mem.order(u8, x.date, y.date);
                if (c != .eq) return c == .lt;
                return naturalLess(x.slug, y.slug);
            }
        }.lt);
        for (entries.items, 0..) |p, i| p.index = i;
        sr.entries = entries.items;
        sr.assets = try s.collectAssets(dir, true);
        if (sr.entries.len > 0 and sr.date.len == 0) sr.date = sr.entries[0].date;
        return sr;
    }

    fn collectAssets(s: *Site, dir: []const u8, skip_entries: bool) ![]Asset {
        var list: std.ArrayList(Asset) = .empty;
        try s.walkAssets(dir, "", skip_entries, &list);
        mem.sort(Asset, list.items, {}, struct {
            fn lt(_: void, x: Asset, y: Asset) bool {
                return naturalLess(x.name, y.name);
            }
        }.lt);
        return list.items;
    }

    fn walkAssets(s: *Site, base: []const u8, sub: []const u8, skip_entries: bool, out: *std.ArrayList(Asset)) anyerror!void {
        var d = try s.content.openDir(s.io, try s.join(&.{ base, sub }), .{ .iterate = true });
        defer d.close(s.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (try it.next(s.io)) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            try names.append(s.a, try s.a.dupe(u8, e.name));
        }
        for (names.items) |name| {
            const name_rel = try s.join(&.{ sub, name });
            const rel = try s.join(&.{ base, name_rel });
            const st = s.content.statFile(s.io, rel, .{}) catch continue;
            switch (st.kind) {
                .directory => {
                    if (skip_entries and sub.len == 0 and s.exists(try s.join(&.{ rel, "index.md" }))) continue;
                    try s.walkAssets(base, name_rel, skip_entries, out);
                },
                .file => {
                    if (mem.endsWith(u8, name, ".md")) continue;
                    if (st.size > 95 * 1024 * 1024) {
                        try s.problem(true, "content/{s} is {d} MB; GitHub rejects files over 100 MB. Shrink it or host it elsewhere.", .{ rel, st.size >> 20 });
                    } else if (st.size > 10 * 1024 * 1024) {
                        try s.problem(false, "content/{s} is {d} MB; consider shrinking it so pages load fast", .{ rel, st.size >> 20 });
                    }
                    try out.append(s.a, .{ .rel = rel, .name = name_rel, .size = st.size, .image = isImage(name) });
                },
                else => {},
            }
        }
    }

    // ------------------------------------------------------------------
    // Rendering
    // ------------------------------------------------------------------

    fn renderAll(s: *Site) !void {
        for (s.pages.items) |p| try s.renderPost(p);
        for (s.posts.items) |p| try s.renderPost(p);
        for (s.series.items) |sr| {
            sr.intro_doc = try md.render(s.a, sr.intro, .{ .zones = &s.zones });
            for (sr.intro_doc.errors) |e| try s.problem(true, "content/{s}: {s}", .{ sr.src_path, e });
            const split = try s.resolve(sr.src_path, sr.dir, sr.intro_doc.refs, sr.assets);
            sr.gallery = split.gallery;
            sr.attachments = split.attachments;
            for (sr.entries) |p| {
                try s.renderPost(p);
                if (mem.order(u8, p.updated, sr.updated) == .gt) sr.updated = p.updated;
            }
            if (sr.updated.len == 0) sr.updated = sr.date;
        }
    }

    fn renderPost(s: *Site, p: *Post) !void {
        // Top-level pages live at /<slug>/ but their files sit in content/,
        // so their relative links are rooted at the site root.
        p.doc = try md.render(s.a, p.body, .{ .url_prefix = if (p.dir.len == 0) "/" else "", .zones = &s.zones });
        for (p.doc.errors) |e| try s.problem(true, "content/{s}: {s}", .{ p.src_path, e });
        const split = try s.resolve(p.src_path, p.dir, p.doc.refs, p.assets);
        p.gallery = split.gallery;
        p.attachments = split.attachments;
        // A live log is "updated" on the date of its newest dated section.
        for (p.doc.headings) |h| {
            if (h.text.len >= 10 and render.isDate(h.text[0..10]) and mem.order(u8, h.text[0..10], p.updated) == .gt)
                p.updated = h.text[0..10];
        }
    }

    const Split = struct { gallery: []const Asset, attachments: []const Asset };

    /// Checks every relative link exists and splits unreferenced assets
    /// into gallery images and attachments.
    fn resolve(s: *Site, src_path: []const u8, dir: []const u8, refs: []const []const u8, assets: []const Asset) !Split {
        var referenced: std.StringHashMapUnmanaged(void) = .empty;
        for (refs) |ref| {
            const full = try normalizePath(s.a, dir, ref) orelse {
                try s.problem(true, "content/{s}: link \"{s}\" points outside content/", .{ src_path, ref });
                continue;
            };
            const st = s.content.statFile(s.io, full, .{}) catch {
                try s.problem(true, "content/{s}: \"{s}\" not found (expected content/{s})", .{ src_path, ref, full });
                continue;
            };
            try referenced.put(s.a, full, {});
            if (st.kind == .file and !mem.endsWith(u8, full, ".md")) try s.referenced_files.append(s.a, full);
        }
        var gallery: std.ArrayList(Asset) = .empty;
        var attachments: std.ArrayList(Asset) = .empty;
        for (assets) |as| {
            if (referenced.contains(as.rel)) continue;
            if (as.image) try gallery.append(s.a, as) else try attachments.append(s.a, as);
        }
        return .{ .gallery = gallery.items, .attachments = attachments.items };
    }

    // ------------------------------------------------------------------
    // Output
    // ------------------------------------------------------------------

    fn writeOutput(s: *Site) !void {
        try s.out.writeFile(s.io, .{ .sub_path = "style.css", .data = @embedFile("templates/style.css") });

        for (s.pages.items) |p| try s.writePost(p);
        for (s.posts.items) |p| try s.writePost(p);
        for (s.series.items) |sr| {
            var buf: Io.Writer.Allocating = .init(s.a);
            const head = try render.seriesBody(&buf.writer, s, sr);
            try s.writePage(sr.out_path, sr.title, sr.summary, head, buf.written());
            for (sr.assets) |as| try s.copy(as.rel);
            for (sr.entries) |p| try s.writePost(p);
        }
        for (s.referenced_files.items) |rel| try s.copy(rel);

        {
            var buf: Io.Writer.Allocating = .init(s.a);
            try render.homeBody(&buf.writer, s);
            try s.writePage("index.html", null, s.cfg.description, .{}, buf.written());
        }
        try s.writePage("404.html", "Not found", "", .{},
            \\<article class="post"><h1>Page not found</h1>
            \\<p>That page doesn't exist (yet). <a href="/">Back to the home page</a>.</p></article>
        );
        {
            var buf: Io.Writer.Allocating = .init(s.a);
            try feed.write(&buf.writer, s);
            try s.out.writeFile(s.io, .{ .sub_path = "feed.xml", .data = buf.written() });
        }
    }

    fn writePost(s: *Site, p: *Post) !void {
        var buf: Io.Writer.Allocating = .init(s.a);
        try render.postBody(&buf.writer, s, p);
        try s.writePage(p.out_path, p.title, p.summary, .{ .math = p.doc.has_math, .code = p.doc.has_code, .time = p.doc.has_time }, buf.written());
        for (p.assets) |as| try s.copy(as.rel);
    }

    pub fn writePage(s: *Site, out_path: []const u8, title: ?[]const u8, description: []const u8, head: render.Head, content: []const u8) !void {
        var buf: Io.Writer.Allocating = .init(s.a);
        try render.page(&buf.writer, s, title, description, head, content);
        if (std.fs.path.dirname(out_path)) |d| try s.out.createDirPath(s.io, d);
        try s.out.writeFile(s.io, .{ .sub_path = out_path, .data = buf.written() });
        s.pages_written += 1;
    }

    fn copy(s: *Site, rel: []const u8) !void {
        const gop = try s.copied.getOrPut(s.a, rel);
        if (gop.found_existing) return;
        if (!s.opts.clean) {
            if (s.out.statFile(s.io, rel, .{})) |dst| {
                const src = try s.content.statFile(s.io, rel, .{});
                if (dst.size == src.size and dst.mtime.nanoseconds >= src.mtime.nanoseconds) return;
            } else |_| {}
        }
        try s.content.copyFile(rel, s.out, rel, s.io, .{ .make_path = true });
        s.files_copied += 1;
    }
};

pub fn build(a: Allocator, io: Io, opts: Options) !Report {
    const cwd = Dir.cwd();
    const cfg = try loadConfig(a, io);

    var content = cwd.openDir(io, "content", .{ .iterate = true }) catch |err| {
        std.debug.print("error: no content/ folder here. Run the blog command from the project root.\n", .{});
        return err;
    };
    defer content.close(io);

    if (opts.clean) cwd.deleteTree(io, opts.out_dir) catch {};
    try cwd.createDirPath(io, opts.out_dir);
    var out = try cwd.openDir(io, opts.out_dir, .{});
    defer out.close(io);

    var s: Site = .{
        .a = a,
        .io = io,
        .cfg = cfg,
        .opts = opts,
        .year = currentYear(a, io),
        .content = content,
        .out = out,
        .zones = .{ .a = a, .io = io, .default = cfg.timezone },
    };
    try s.scan();
    try s.renderAll();
    try s.writeOutput();
    return .{ .problems = s.problems.items, .pages = s.pages_written, .files = s.files_copied };
}

// ----------------------------------------------------------------------
// Helpers
// ----------------------------------------------------------------------

fn currentYear(a: Allocator, io: Io) []const u8 {
    const secs = Io.Clock.real.now(io).toSeconds();
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(secs, 0)) };
    const year = es.getEpochDay().calculateYearDay().year;
    return std.fmt.allocPrint(a, "{d}", .{year}) catch "";
}

fn isImage(name: []const u8) bool {
    const ext = std.fs.path.extension(name);
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg", ".avif" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

/// "2026-11-30-first-rtl" → "2026-11-30"
fn datePrefix(slug: []const u8) ?[]const u8 {
    if (slug.len >= 10 and render.isDate(slug[0..10])) return slug[0..10];
    return null;
}

/// "2026-11-30-first-rtl" → "First rtl"
fn titleFromSlug(a: Allocator, slug_in: []const u8) ![]const u8 {
    var slug = slug_in;
    if (datePrefix(slug) != null) slug = mem.trimStart(u8, slug[10..], "-_ ");
    if (slug.len == 0) return slug_in;
    const t = try a.dupe(u8, slug);
    for (t) |*c| {
        if (c.* == '-' or c.* == '_') c.* = ' ';
    }
    t[0] = std.ascii.toUpper(t[0]);
    return t;
}

/// Joins `dir` and a relative `ref`, resolving `.` and `..`.
/// Returns null if the result escapes the content root.
fn normalizePath(a: Allocator, dir: []const u8, ref: []const u8) !?[]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = mem.splitScalar(u8, dir, '/');
    while (it.next()) |p| if (p.len > 0) try parts.append(a, p);
    var rit = mem.splitScalar(u8, ref, '/');
    while (rit.next()) |p| {
        if (p.len == 0 or mem.eql(u8, p, ".")) continue;
        if (mem.eql(u8, p, "..")) {
            if (parts.items.len == 0) return null;
            parts.items.len -= 1;
        } else try parts.append(a, p);
    }
    return try mem.join(a, "/", parts.items);
}

/// Natural order: "img2.png" < "img10.png".
pub fn naturalLess(x: []const u8, y: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len and j < y.len) {
        if (std.ascii.isDigit(x[i]) and std.ascii.isDigit(y[j])) {
            var ie = i;
            while (ie < x.len and std.ascii.isDigit(x[ie])) ie += 1;
            var je = j;
            while (je < y.len and std.ascii.isDigit(y[je])) je += 1;
            const xs = mem.trimStart(u8, x[i..ie], "0");
            const ys = mem.trimStart(u8, y[j..je], "0");
            if (xs.len != ys.len) return xs.len < ys.len;
            switch (mem.order(u8, xs, ys)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            i = ie;
            j = je;
        } else {
            const cx = std.ascii.toLower(x[i]);
            const cy = std.ascii.toLower(y[j]);
            if (cx != cy) return cx < cy;
            i += 1;
            j += 1;
        }
    }
    return (x.len - i) < (y.len - j);
}

test "naturalLess" {
    try std.testing.expect(naturalLess("img2.png", "img10.png"));
    try std.testing.expect(!naturalLess("img10.png", "img2.png"));
    try std.testing.expect(naturalLess("a.png", "B.png"));
}

test "normalizePath" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try normalizePath(a, "posts/s/e1", "../e2/./x.png")).?;
    try std.testing.expectEqualStrings("posts/s/e2/x.png", p);
    try std.testing.expect((try normalizePath(a, "", "../x")) == null);
}

test "titleFromSlug" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("First rtl", try titleFromSlug(arena.allocator(), "2026-11-30-first-rtl"));
}
