//! Local preview server. Rebuilds the site (drafts included) into .preview/
//! whenever an HTML page is requested, so a browser refresh shows edits.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const site = @import("site.zig");
const md = @import("markdown.zig");

pub const out_dir = ".preview";

pub fn run(gpa: mem.Allocator, io: Io, port: u16) !void {
    const addr = try Io.net.IpAddress.parse("127.0.0.1", port);
    var server = addr.listen(io, .{ .reuse_address = true }) catch |err| {
        if (err == error.AddressInUse)
            std.debug.print("error: port {d} is busy. Try `./blog serve --port {d}`.\n", .{ port, port + 1 });
        return err;
    };
    defer server.deinit(io);

    _ = rebuild(gpa, io, true);
    std.debug.print(
        \\
        \\  Preview running at http://localhost:{d}/
        \\  Edit files in content/, then refresh the browser. Ctrl+C stops it.
        \\
        \\
    , .{port});

    while (true) {
        const stream = server.accept(io) catch |err| {
            std.debug.print("accept failed: {t}\n", .{err});
            continue;
        };
        defer stream.close(io);
        handle(gpa, io, stream) catch {};
    }
}

/// Hash of the last problem list printed, so each refresh doesn't repeat it.
var last_problems: u64 = 0;

/// Returns an error message on failure, null on success.
fn rebuild(gpa: mem.Allocator, io: Io, first: bool) ?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const report = site.build(arena.allocator(), io, .{
        .out_dir = out_dir,
        .include_drafts = true,
        .clean = false,
    }) catch |err| return @errorName(err);

    var h = std.hash.Wyhash.init(0);
    for (report.problems) |p| h.update(p.msg);
    const digest = h.final();
    if (first or digest != last_problems) {
        last_problems = digest;
        if (!first) std.debug.print("\n  Rebuilt; problems now:{s}\n", .{if (report.problems.len == 0) " none ✓" else ""});
        for (report.problems) |p| std.debug.print("  {s} {s}\n", .{ if (p.fatal) "✗" else "!", p.msg });
    }
    return null;
}

fn handle(gpa: mem.Allocator, io: Io, stream: Io.net.Stream) !void {
    var rbuf: [16 * 1024]u8 = undefined;
    var wbuf: [16 * 1024]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    var writer = stream.writer(io, &wbuf);
    var http: std.http.Server = .init(&reader.interface, &writer.interface);
    var req = try http.receiveHead();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var target = req.head.target;
    if (mem.findAny(u8, target, "?#")) |q| target = target[0..q];
    const decoded = try md.percentDecode(a, target);
    if (mem.find(u8, decoded, "..") != null or decoded.len == 0 or decoded[0] != '/') {
        return req.respond("bad request", .{ .status = .bad_request, .keep_alive = false });
    }

    var rel: []const u8 = decoded[1..];
    if (rel.len == 0 or rel[rel.len - 1] == '/') {
        rel = try std.fmt.allocPrint(a, "{s}index.html", .{rel});
    } else if (std.fs.path.extension(rel).len == 0) {
        // /posts/foo → /posts/foo/ so relative image paths resolve correctly.
        const loc = try std.fmt.allocPrint(a, "{s}/", .{decoded});
        return req.respond("", .{ .status = .moved_permanently, .keep_alive = false, .extra_headers = &.{.{ .name = "location", .value = loc }} });
    }

    if (mem.endsWith(u8, rel, ".html") or mem.endsWith(u8, rel, ".xml")) {
        if (rebuild(gpa, io, false)) |msg| {
            const body = try std.fmt.allocPrint(a, "Build failed: {s}\nCheck the terminal running `./blog serve`.\n", .{msg});
            return req.respond(body, .{ .status = .internal_server_error, .keep_alive = false });
        }
    }

    const dir = try Io.Dir.cwd().openDir(io, out_dir, .{});
    defer dir.close(io);
    const data = dir.readFileAlloc(io, rel, a, .limited(1 << 30)) catch {
        const nf = dir.readFileAlloc(io, "404.html", a, .limited(1 << 20)) catch "not found";
        return req.respond(nf, .{ .status = .not_found, .keep_alive = false, .extra_headers = &.{
            .{ .name = "content-type", .value = "text/html; charset=utf-8" },
        } });
    };
    try req.respond(data, .{ .keep_alive = false, .extra_headers = &.{
        .{ .name = "content-type", .value = contentType(rel) },
        .{ .name = "cache-control", .value = "no-store" },
    } });
}

fn contentType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    const table = [_][2][]const u8{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".css", "text/css; charset=utf-8" },
        .{ ".js", "text/javascript; charset=utf-8" },
        .{ ".xml", "application/xml; charset=utf-8" },
        .{ ".json", "application/json" },
        .{ ".png", "image/png" },
        .{ ".jpg", "image/jpeg" },
        .{ ".jpeg", "image/jpeg" },
        .{ ".gif", "image/gif" },
        .{ ".webp", "image/webp" },
        .{ ".avif", "image/avif" },
        .{ ".svg", "image/svg+xml" },
        .{ ".pdf", "application/pdf" },
        .{ ".mp4", "video/mp4" },
        .{ ".webm", "video/webm" },
        .{ ".csv", "text/csv; charset=utf-8" },
        .{ ".txt", "text/plain; charset=utf-8" },
        .{ ".v", "text/plain; charset=utf-8" },
        .{ ".sv", "text/plain; charset=utf-8" },
        .{ ".vhd", "text/plain; charset=utf-8" },
        .{ ".py", "text/plain; charset=utf-8" },
        .{ ".vcd", "text/plain; charset=utf-8" },
        .{ ".log", "text/plain; charset=utf-8" },
    };
    for (table) |row| if (std.ascii.eqlIgnoreCase(ext, row[0])) return row[1];
    return "application/octet-stream";
}
