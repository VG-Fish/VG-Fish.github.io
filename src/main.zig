//! blog — a tiny static-site generator for this repo.
//!
//!   ./blog serve [--port 8080]       preview with drafts, rebuilds on refresh
//!   ./blog build [--drafts]          build public/
//!   ./blog new post|log|series <slug>
//!   ./blog new entry <series> [slug]
//!   ./blog publish ["message"]       build, commit, push → GitHub Pages

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const site = @import("site.zig");
const serve = @import("serve.zig");
const md = @import("markdown.zig");

const usage =
    \\Usage: ./blog <command>
    \\
    \\  serve [--port N]            Preview at http://localhost:8080 (drafts shown).
    \\                              Refresh the browser after editing to rebuild.
    \\  build [--drafts]            Build the site into public/.
    \\  publish ["message"]         Build, check, commit everything, and push.
    \\                              GitHub Actions then deploys it (~1 min).
    \\
    \\  new post   <slug>           content/posts/<slug>/index.md
    \\  new log    <slug>           A single long post with dated sections.
    \\  new series <slug>           content/posts/<slug>/_series.md
    \\  new entry  <series> [slug]  content/posts/<series>/<today>-<slug>/index.md
    \\
;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    const cmd: []const u8 = if (args.len > 1) args[1] else "help";
    const rest = if (args.len > 2) args[2..] else args[0..0];

    if (mem.eql(u8, cmd, "build")) {
        var drafts = false;
        for (rest) |arg| {
            if (mem.eql(u8, arg, "--drafts")) drafts = true;
        }
        const report = try site.build(a, io, .{ .include_drafts = drafts });
        printReport(report, "public/");
        if (report.hasFatal()) std.process.exit(1);
    } else if (mem.eql(u8, cmd, "serve")) {
        var port: u16 = 8080;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (mem.eql(u8, rest[i], "--port") and i + 1 < rest.len) {
                port = std.fmt.parseInt(u16, rest[i + 1], 10) catch fail("bad port: {s}", .{rest[i + 1]});
                i += 1;
            }
        }
        try serve.run(init.gpa, io, port);
    } else if (mem.eql(u8, cmd, "new")) {
        try newCmd(a, io, rest);
    } else if (mem.eql(u8, cmd, "publish")) {
        try publish(a, io, if (rest.len > 0) rest[0] else null);
    } else if (mem.eql(u8, cmd, "help") or mem.eql(u8, cmd, "--help") or mem.eql(u8, cmd, "-h")) {
        std.debug.print("{s}", .{usage});
    } else {
        std.debug.print("Unknown command \"{s}\".\n\n{s}", .{ cmd, usage });
        std.process.exit(2);
    }
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("error: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn printReport(report: site.Report, where: []const u8) void {
    for (report.problems) |p| {
        std.debug.print("{s} {s}\n", .{ if (p.fatal) "✗ error:" else "! warning:", p.msg });
    }
    if (report.hasFatal()) {
        std.debug.print("\nBuild has errors (see above). Fix them and try again.\n", .{});
    } else {
        std.debug.print("Built {d} pages, copied {d} files into {s}\n", .{ report.pages, report.files, where });
    }
}

// ----------------------------------------------------------------------
// new
// ----------------------------------------------------------------------

fn newCmd(a: Allocator, io: Io, args: []const [:0]const u8) !void {
    if (args.len < 2) fail("usage: ./blog new post|log|series <slug>   or   ./blog new entry <series> [slug]", .{});
    const kind = args[0];
    const cwd = Io.Dir.cwd();
    const today = try todayDate(a, io);

    if (mem.eql(u8, kind, "entry")) {
        const series = args[1];
        const series_md = try std.fmt.allocPrint(a, "content/posts/{s}/_series.md", .{series});
        _ = cwd.statFile(io, series_md, .{}) catch
            fail("there is no series \"{s}\" (expected {s}). Create it with `./blog new series {s}`.", .{ series, series_md, series });
        const slug = if (args.len > 2) try md.slugify(a, try mem.join(a, " ", args[2..])) else "update";
        var dir = try std.fmt.allocPrint(a, "content/posts/{s}/{s}-{s}", .{ series, today, slug });
        var n: usize = 2;
        while (exists(io, dir)) : (n += 1) {
            dir = try std.fmt.allocPrint(a, "content/posts/{s}/{s}-{s}-{d}", .{ series, today, slug, n });
        }
        const title = if (args.len > 2) try mem.join(a, " ", args[2..]) else "Progress update";
        try create(io, a, dir, "index.md", try std.fmt.allocPrint(a,
            \\---
            \\title: {s}
            \\date: {s}
            \\summary: One line shown in the entry list.
            \\# draft: true
            \\---
            \\
            \\What changed today, what broke, what's next.
            \\
            \\Drop images into this folder. Reference one inline like this:
            \\
            \\    ![Caption shown under the image](scope-capture.png)
            \\
            \\Any image you don't reference shows up in a gallery at the bottom,
            \\and other files (PDF, CSV, .v, .vcd, …) are listed as downloads.
            \\
        , .{ title, today }));
        return;
    }

    const slug = try md.slugify(a, args[1]);
    const dir = try std.fmt.allocPrint(a, "content/posts/{s}", .{slug});
    if (exists(io, dir)) fail("{s} already exists", .{dir});
    const title = try titleCase(a, args[1]);

    if (mem.eql(u8, kind, "post")) {
        try create(io, a, dir, "index.md", try std.fmt.allocPrint(a,
            \\---
            \\title: {s}
            \\date: {s}
            \\summary: One line shown on the home page.
            \\# draft: true
            \\---
            \\
            \\Write here. Drop images into this folder and reference them like
            \\`![caption](photo.png)`; unreferenced images become a gallery.
            \\
        , .{ title, today }));
    } else if (mem.eql(u8, kind, "log")) {
        try create(io, a, dir, "index.md", try std.fmt.allocPrint(a,
            \\---
            \\title: {s}
            \\date: {s}
            \\summary: One line shown on the home page.
            \\log: true
            \\---
            \\
            \\A short intro to what this log tracks.
            \\
            \\## {s} — First entry
            \\
            \\Add a new `## YYYY-MM-DD — Title` section for each update (newest
            \\on top or bottom, your choice). The table of contents and the
            \\"updated" date are generated from these headings.
            \\
        , .{ title, today, today }));
    } else if (mem.eql(u8, kind, "series")) {
        try create(io, a, dir, "_series.md", try std.fmt.allocPrint(a,
            \\---
            \\title: {s}
            \\summary: One line shown on the home page.
            \\# display: list  → index page lists entries (default)
            \\# display: full  → every entry shown inline, one long page
            \\display: list
            \\# order: newest-first (default) or oldest-first
            \\order: newest-first
            \\---
            \\
            \\Intro paragraph for the series. Add entries with
            \\`./blog new entry {s} "short title"`.
            \\
        , .{ title, slug }));
    } else fail("unknown kind \"{s}\" (use post, log, series, or entry)", .{kind});
}

fn create(io: Io, a: Allocator, dir: []const u8, name: []const u8, data: []const u8) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
    try cwd.writeFile(io, .{ .sub_path = path, .data = data, .flags = .{ .exclusive = true } });
    std.debug.print("Created {s}\nDrop images and files into {s}/ and run `./blog serve` to preview.\n", .{ path, dir });
}

fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn titleCase(a: Allocator, s: []const u8) ![]const u8 {
    const t = try a.dupe(u8, s);
    for (t) |*c| {
        if (c.* == '-' or c.* == '_') c.* = ' ';
    }
    if (t.len > 0) t[0] = std.ascii.toUpper(t[0]);
    return t;
}

/// Today's local date as YYYY-MM-DD (falls back to UTC).
fn todayDate(a: Allocator, io: Io) ![]const u8 {
    if (std.process.run(a, io, .{ .argv = &.{ "date", "+%Y-%m-%d" } })) |res| {
        const out = mem.trim(u8, res.stdout, " \r\n");
        if (out.len == 10) return out;
    } else |_| {}
    const secs = Io.Clock.real.now(io).toSeconds();
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(secs, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md_ = yd.calculateMonthDay();
    return std.fmt.allocPrint(a, "{d}-{d:0>2}-{d:0>2}", .{ yd.year, md_.month.numeric(), md_.day_index + 1 });
}

// ----------------------------------------------------------------------
// publish
// ----------------------------------------------------------------------

fn publish(a: Allocator, io: Io, message: ?[]const u8) !void {
    const cfg = try site.loadConfig(a, io);

    std.debug.print("→ Building and checking the site…\n", .{});
    const report = try site.build(a, io, .{});
    printReport(report, "public/");
    if (report.hasFatal()) fail("nothing was published", .{});

    if ((try git(a, io, &.{ "git", "remote", "get-url", "origin" })).code != 0)
        fail("this folder has no `origin` remote. Create the GitHub repo first (see README).", .{});

    _ = try gitInherit(io, &.{ "git", "add", "-A" });
    const staged = try git(a, io, &.{ "git", "diff", "--cached", "--name-only" });
    if (mem.trim(u8, staged.out, " \n").len > 0) {
        const msg = message orelse try defaultMessage(a, staged.out);
        std.debug.print("→ Committing: {s}\n", .{msg});
        if (try gitInherit(io, &.{ "git", "commit", "-q", "-m", msg }) != 0) fail("git commit failed", .{});
    } else {
        std.debug.print("→ No new changes to commit.\n", .{});
    }

    const upstream = try git(a, io, &.{ "git", "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}" });
    std.debug.print("→ Pushing…\n", .{});
    const push_code = if (upstream.code == 0)
        try gitInherit(io, &.{ "git", "push", "-q" })
    else
        try gitInherit(io, &.{ "git", "push", "-q", "-u", "origin", "HEAD" });
    if (push_code != 0) fail("git push failed (see above)", .{});

    std.debug.print("\n✓ Published. GitHub Pages updates in about a minute:\n  {s}/\n", .{cfg.base_url});
    if (cfg.repo.len > 0) std.debug.print("  Deploy status: https://github.com/{s}/actions\n", .{cfg.repo});
}

/// "Update: dendrite-accelerator/2026-11-30-kickoff, about"
fn defaultMessage(a: Allocator, changed: []const u8) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var it = mem.tokenizeScalar(u8, changed, '\n');
    while (it.next()) |path| {
        if (!mem.startsWith(u8, path, "content/")) continue;
        var parts = mem.tokenizeScalar(u8, path["content/".len..], '/');
        const first = parts.next() orelse continue;
        var name: []const u8 = first;
        if (mem.eql(u8, first, "posts")) {
            const post = parts.next() orelse continue;
            name = post;
            if (parts.next()) |sub| {
                if (parts.peek() != null) name = try std.fmt.allocPrint(a, "{s}/{s}", .{ post, sub });
            }
        } else if (mem.endsWith(u8, first, ".md")) {
            name = first[0 .. first.len - 3];
        }
        for (names.items) |n| {
            if (mem.eql(u8, n, name)) break;
        } else try names.append(a, name);
    }
    if (names.items.len == 0) return "Update site";
    const shown = names.items[0..@min(names.items.len, 4)];
    const joined = try mem.join(a, ", ", shown);
    if (names.items.len > shown.len)
        return std.fmt.allocPrint(a, "Update: {s} and {d} more", .{ joined, names.items.len - shown.len });
    return std.fmt.allocPrint(a, "Update: {s}", .{joined});
}

const GitResult = struct { code: u8, out: []const u8 };

fn git(a: Allocator, io: Io, argv: []const []const u8) !GitResult {
    const res = std.process.run(a, io, .{ .argv = argv }) catch |err| fail("could not run git: {t}", .{err});
    const code: u8 = switch (res.term) {
        .exited => |c| c,
        else => 1,
    };
    return .{ .code = code, .out = res.stdout };
}

fn gitInherit(io: Io, argv: []const []const u8) !u8 {
    var child = std.process.spawn(io, .{ .argv = argv }) catch |err| fail("could not run git: {t}", .{err});
    const term = try child.wait(io);
    return switch (term) {
        .exited => |c| c,
        else => 1,
    };
}

test {
    _ = @import("frontmatter.zig");
    _ = @import("markdown.zig");
    _ = @import("site.zig");
    _ = @import("render.zig");
    _ = @import("localtime.zig");
}

test "defaultMessage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const msg = try defaultMessage(arena.allocator(),
        \\content/posts/dendrite-accelerator/2026-11-30-kickoff/index.md
        \\content/posts/dendrite-accelerator/2026-11-30-kickoff/scope.png
        \\content/posts/dendrite-accelerator/_series.md
        \\content/about.md
        \\src/main.zig
    );
    try std.testing.expectEqualStrings("Update: dendrite-accelerator/2026-11-30-kickoff, dendrite-accelerator, about", msg);
}
