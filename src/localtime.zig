//! `{{time='12/1/26 12:41AM'}}` support.
//!
//! At build time the written time is interpreted in a timezone (the site's
//! `timezone:` from site.conf, or one written after the time) and converted
//! to an exact UTC instant. The page shows the author's time as fallback
//! text; a small script re-renders it in each reader's local timezone.
//!
//! Zones can be IANA names (read from /usr/share/zoneinfo via std.tz),
//! POSIX TZ rules ("EST5EDT,M3.2.0,M11.1.0"), fixed offsets ("+05:30",
//! "UTC"), or common US abbreviations (EST, PDT, …).

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;

// ----------------------------------------------------------------------
// Parsing what the author wrote
// ----------------------------------------------------------------------

pub const Stamp = struct {
    year: i32,
    month: u8,
    day: u8,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
    has_time: bool = false,
    has_seconds: bool = false,
    /// Explicit zone written after the time, if any.
    zone: ?[]const u8 = null,
};

pub const ParseError = error{InvalidTime};

/// Accepts "12/1/26 12:41AM", "12/1/2026 00:41", "2026-12-01 12:41 pm",
/// "2026-12-01T00:41:05", each optionally followed by a zone.
pub fn parseStamp(input: []const u8) ParseError!Stamp {
    var s = mem.trim(u8, input, " \t");
    var st: Stamp = .{ .year = 0, .month = 0, .day = 0 };

    // Date
    const date_end = mem.findAny(u8, s, " \tT") orelse s.len;
    const date = s[0..date_end];
    if (mem.findScalar(u8, date, '/') != null) {
        var it = mem.splitScalar(u8, date, '/');
        st.month = try num(u8, it.next());
        st.day = try num(u8, it.next());
        const ys = it.next() orelse return error.InvalidTime;
        if (it.next() != null) return error.InvalidTime;
        st.year = try num(i32, ys);
        if (ys.len == 2) st.year += 2000 else if (ys.len != 4) return error.InvalidTime;
    } else {
        var it = mem.splitScalar(u8, date, '-');
        const ys = it.next() orelse return error.InvalidTime;
        if (ys.len != 4) return error.InvalidTime;
        st.year = try num(i32, ys);
        st.month = try num(u8, it.next());
        st.day = try num(u8, it.next());
        if (it.next() != null) return error.InvalidTime;
    }
    if (st.month < 1 or st.month > 12 or st.day < 1 or st.day > daysInMonth(st.year, st.month))
        return error.InvalidTime;
    s = mem.trimStart(u8, s[date_end..], " \tT");
    if (s.len == 0) return st;

    // Time: H[:MM[:SS]] [AM|PM]
    var i: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == ':')) i += 1;
    if (i == 0) return error.InvalidTime;
    var parts = mem.splitScalar(u8, s[0..i], ':');
    st.hour = try num(u8, parts.next());
    if (parts.next()) |m| st.minute = try num(u8, m);
    if (parts.next()) |sec| {
        st.second = try num(u8, sec);
        st.has_seconds = true;
    }
    if (parts.next() != null) return error.InvalidTime;
    st.has_time = true;
    s = mem.trimStart(u8, s[i..], " \t");

    var meridiem: ?bool = null; // true = PM
    for ([_][]const u8{ "am", "a.m.", "pm", "p.m." }) |mer| {
        if (s.len >= mer.len and std.ascii.eqlIgnoreCase(s[0..mer.len], mer) and
            (s.len == mer.len or s[mer.len] == ' ' or s[mer.len] == '\t'))
        {
            meridiem = mer[0] == 'p';
            s = mem.trimStart(u8, s[mer.len..], " \t");
            break;
        }
    }
    if (meridiem) |pm| {
        if (st.hour < 1 or st.hour > 12) return error.InvalidTime;
        if (st.hour == 12) st.hour = 0;
        if (pm) st.hour += 12;
    }
    if (st.hour > 23 or st.minute > 59 or st.second > 59) return error.InvalidTime;
    if (s.len > 0) st.zone = s;
    return st;
}

fn num(comptime T: type, s: ?[]const u8) ParseError!T {
    const v = s orelse return error.InvalidTime;
    if (v.len == 0) return error.InvalidTime;
    for (v) |c| if (!std.ascii.isDigit(c)) return error.InvalidTime;
    return std.fmt.parseInt(T, v, 10) catch error.InvalidTime;
}

// ----------------------------------------------------------------------
// Calendar math (proleptic Gregorian, seconds since the Unix epoch)
// ----------------------------------------------------------------------

fn isLeap(y: i32) bool {
    return (@mod(y, 4) == 0 and @mod(y, 100) != 0) or @mod(y, 400) == 0;
}

fn daysInMonth(y: i32, m: u8) u8 {
    const t = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return if (m == 2 and isLeap(y)) 29 else t[m - 1];
}

/// Days since 1970-01-01 (Howard Hinnant's algorithm).
fn daysFromCivil(y_in: i32, m: u8, d: u8) i64 {
    const y: i64 = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = if (m > 2) m - 3 else m + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

const Civil = struct { y: i32, m: u8, d: u8, hh: u8, mm: u8, ss: u8 };

fn civilFromSecs(t: i64) Civil {
    const days = @divFloor(t, 86400);
    const sod = t - days * 86400;
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    return .{
        .y = @intCast(y),
        .m = @intCast(m),
        .d = @intCast(d),
        .hh = @intCast(@divFloor(sod, 3600)),
        .mm = @intCast(@divFloor(@mod(sod, 3600), 60)),
        .ss = @intCast(@mod(sod, 60)),
    };
}

fn stampSecs(st: Stamp) i64 {
    return daysFromCivil(st.year, st.month, st.day) * 86400 +
        @as(i64, st.hour) * 3600 + @as(i64, st.minute) * 60 + st.second;
}

// ----------------------------------------------------------------------
// Zones
// ----------------------------------------------------------------------

pub const Offset = struct { seconds: i32, abbrev: []const u8 };

/// A POSIX TZ rule such as "EST5EDT,M3.2.0,M11.1.0".
const Posix = struct {
    std_name: []const u8,
    std_off: i32, // seconds east of UTC
    dst_name: ?[]const u8 = null,
    dst_off: i32 = 0,
    start: Rule = undefined,
    end: Rule = undefined,

    const Rule = struct {
        kind: enum { month_week_day, julian1, julian0 },
        month: u8 = 0,
        week: u8 = 0,
        weekday: u8 = 0,
        day: u16 = 0,
        time: i32 = 7200, // local seconds after midnight
    };

    fn parse(s: []const u8) ?Posix {
        var p = Parser{ .s = s };
        var z: Posix = .{ .std_name = p.name() orelse return null, .std_off = 0 };
        z.std_off = -(p.hms() orelse return null);
        if (p.done()) return z;
        z.dst_name = p.name() orelse return null;
        z.dst_off = z.std_off + 3600;
        if (!p.done() and p.s[p.i] != ',') z.dst_off = -(p.hms() orelse return null);
        if (p.done()) { // DST named but no rule: assume US rules (POSIX default)
            z.start = .{ .kind = .month_week_day, .month = 3, .week = 2, .weekday = 0 };
            z.end = .{ .kind = .month_week_day, .month = 11, .week = 1, .weekday = 0 };
            return z;
        }
        if (!p.eat(',')) return null;
        z.start = p.rule() orelse return null;
        if (!p.eat(',')) return null;
        z.end = p.rule() orelse return null;
        return if (p.done()) z else null;
    }

    const Parser = struct {
        s: []const u8,
        i: usize = 0,

        fn done(p: *Parser) bool {
            return p.i >= p.s.len;
        }
        fn eat(p: *Parser, c: u8) bool {
            if (p.i < p.s.len and p.s[p.i] == c) {
                p.i += 1;
                return true;
            }
            return false;
        }
        fn name(p: *Parser) ?[]const u8 {
            if (p.eat('<')) {
                const start = p.i;
                const end = mem.findScalarPos(u8, p.s, start, '>') orelse return null;
                p.i = end + 1;
                return p.s[start..end];
            }
            const start = p.i;
            while (p.i < p.s.len and std.ascii.isAlphabetic(p.s[p.i])) p.i += 1;
            return if (p.i - start >= 3) p.s[start..p.i] else null;
        }
        fn int(p: *Parser) ?i32 {
            const start = p.i;
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
            if (p.i == start) return null;
            return std.fmt.parseInt(i32, p.s[start..p.i], 10) catch null;
        }
        /// [+-]hh[:mm[:ss]] → seconds
        fn hms(p: *Parser) ?i32 {
            var sign: i32 = 1;
            if (p.eat('-')) sign = -1 else _ = p.eat('+');
            var secs = (p.int() orelse return null) * 3600;
            if (p.eat(':')) secs += (p.int() orelse return null) * 60;
            if (p.eat(':')) secs += p.int() orelse return null;
            return sign * secs;
        }
        fn rule(p: *Parser) ?Rule {
            var r: Rule = undefined;
            if (p.eat('M')) {
                r = .{ .kind = .month_week_day };
                r.month = @intCast(p.int() orelse return null);
                if (!p.eat('.')) return null;
                r.week = @intCast(p.int() orelse return null);
                if (!p.eat('.')) return null;
                r.weekday = @intCast(p.int() orelse return null);
                if (r.month < 1 or r.month > 12 or r.week < 1 or r.week > 5 or r.weekday > 6) return null;
            } else if (p.eat('J')) {
                r = .{ .kind = .julian1, .day = @intCast(p.int() orelse return null) };
            } else {
                r = .{ .kind = .julian0, .day = @intCast(p.int() orelse return null) };
            }
            if (p.eat('/')) r.time = p.hms() orelse return null;
            return r;
        }
    };

    /// Local seconds-since-epoch at which `r` fires in year `y`.
    fn ruleLocal(r: Rule, y: i32) i64 {
        const day: i64 = switch (r.kind) {
            .month_week_day => blk: {
                const first = daysFromCivil(y, r.month, 1);
                const dow1: i64 = @mod(first + 4, 7); // 1970-01-01 was a Thursday
                var dom: i64 = 1 + @mod(@as(i64, r.weekday) - dow1 + 7, 7) + 7 * (@as(i64, r.week) - 1);
                while (dom > daysInMonth(y, r.month)) dom -= 7;
                break :blk first + dom - 1;
            },
            .julian1 => blk: { // 1..365, Feb 29 never counted
                var d: i64 = daysFromCivil(y, 1, 1) + r.day - 1;
                if (isLeap(y) and r.day >= 60) d += 1;
                break :blk d;
            },
            .julian0 => daysFromCivil(y, 1, 1) + r.day,
        };
        return day * 86400 + r.time;
    }

    fn at(z: Posix, utc: i64) Offset {
        const dst_name = z.dst_name orelse return .{ .seconds = z.std_off, .abbrev = z.std_name };
        const y = civilFromSecs(utc + z.std_off).y;
        const start = ruleLocal(z.start, y) - z.std_off; // start time is in standard time
        const end = ruleLocal(z.end, y) - z.dst_off; // end time is in daylight time
        const in_dst = if (start < end) (utc >= start and utc < end) else !(utc >= end and utc < start);
        return if (in_dst) .{ .seconds = z.dst_off, .abbrev = dst_name } else .{ .seconds = z.std_off, .abbrev = z.std_name };
    }
};

const Zone = union(enum) {
    fixed: Offset,
    posix: Posix,
    tzif: struct { tz: std.tz.Tz, footer: ?Posix },

    fn at(z: Zone, utc: i64) Offset {
        switch (z) {
            .fixed => |f| return f,
            .posix => |p| return p.at(utc),
            .tzif => |t| {
                const tr = t.tz.transitions;
                if (tr.len == 0 or utc >= tr[tr.len - 1].ts) {
                    if (t.footer) |f| return f.at(utc);
                }
                if (tr.len == 0 or utc < tr[0].ts) return fromTimetype(&t.tz.timetypes[0]);
                // Last transition at or before utc.
                var lo: usize = 0;
                var hi: usize = tr.len;
                while (hi - lo > 1) {
                    const mid = (lo + hi) / 2;
                    if (tr[mid].ts <= utc) lo = mid else hi = mid;
                }
                return fromTimetype(tr[lo].timetype);
            },
        }
    }

    fn fromTimetype(tt: *const std.tz.Timetype) Offset {
        return .{ .seconds = tt.offset, .abbrev = tt.name() };
    }

    /// Converts a local wall-clock time to UTC.
    fn toUtc(z: Zone, local: i64) i64 {
        const guess = local - z.at(local).seconds;
        return local - z.at(guess).seconds;
    }
};

pub const Zones = struct {
    a: Allocator,
    /// Null disables reading zoneinfo files (unit tests).
    io: ?Io,
    /// Zone used when a time doesn't name one (site.conf `timezone:`).
    default: []const u8,
    cache: std.StringHashMapUnmanaged(Zone) = .empty,

    pub const Error = error{UnknownZone} || Allocator.Error;

    fn get(zs: *Zones, name: []const u8) Error!Zone {
        if (zs.cache.get(name)) |z| return z;
        const z = try zs.load(name);
        try zs.cache.put(zs.a, name, z);
        return z;
    }

    fn load(zs: *Zones, name: []const u8) Error!Zone {
        const abbrevs = [_]struct { []const u8, i32 }{
            .{ "UTC", 0 },       .{ "GMT", 0 },       .{ "Z", 0 },
            .{ "EST", -5 * 3600 }, .{ "EDT", -4 * 3600 }, .{ "CST", -6 * 3600 },
            .{ "CDT", -5 * 3600 }, .{ "MST", -7 * 3600 }, .{ "MDT", -6 * 3600 },
            .{ "PST", -8 * 3600 }, .{ "PDT", -7 * 3600 },
        };
        for (abbrevs) |ab| {
            if (std.ascii.eqlIgnoreCase(name, ab[0]))
                return .{ .fixed = .{ .seconds = ab[1], .abbrev = if (ab[1] == 0) "UTC" else ab[0] } };
        }
        // Fixed offset: +05:30, -0500, +5, UTC-4
        var off_s = name;
        if (std.ascii.startsWithIgnoreCase(off_s, "UTC") or std.ascii.startsWithIgnoreCase(off_s, "GMT")) off_s = off_s[3..];
        if (off_s.len > 1 and (off_s[0] == '+' or off_s[0] == '-')) {
            if (parseOffset(off_s)) |secs| {
                const label = try formatOffset(zs.a, secs);
                return .{ .fixed = .{ .seconds = secs, .abbrev = label } };
            }
            return error.UnknownZone;
        }
        // IANA name → zoneinfo file
        if (mem.findScalar(u8, name, '/') != null) {
            const io = zs.io orelse return error.UnknownZone;
            if (mem.find(u8, name, "..") != null) return error.UnknownZone;
            const path = try std.fmt.allocPrint(zs.a, "/usr/share/zoneinfo/{s}", .{name});
            const data = Io.Dir.cwd().readFileAlloc(io, path, zs.a, .limited(1 << 20)) catch return error.UnknownZone;
            var reader: Io.Reader = .fixed(data);
            const tz = std.tz.Tz.parse(zs.a, &reader) catch return error.UnknownZone;
            const footer = if (tz.footer) |f| Posix.parse(f) else null;
            return .{ .tzif = .{ .tz = tz, .footer = footer } };
        }
        // POSIX rule, e.g. EST5EDT,M3.2.0,M11.1.0
        if (Posix.parse(name)) |p| return .{ .posix = p };
        return error.UnknownZone;
    }
};

fn parseOffset(s: []const u8) ?i32 {
    const sign: i32 = if (s[0] == '-') -1 else 1;
    const body = s[1..];
    var h: i32 = 0;
    var m: i32 = 0;
    if (mem.findScalar(u8, body, ':')) |c| {
        h = std.fmt.parseInt(i32, body[0..c], 10) catch return null;
        m = std.fmt.parseInt(i32, body[c + 1 ..], 10) catch return null;
    } else if (body.len == 4) {
        h = std.fmt.parseInt(i32, body[0..2], 10) catch return null;
        m = std.fmt.parseInt(i32, body[2..], 10) catch return null;
    } else if (body.len <= 2) {
        h = std.fmt.parseInt(i32, body, 10) catch return null;
    } else return null;
    if (h > 14 or m > 59) return null;
    return sign * (h * 3600 + m * 60);
}

fn formatOffset(a: Allocator, secs: i32) ![]const u8 {
    const abs: u32 = @abs(secs);
    const sign: u8 = if (secs < 0) '-' else '+';
    if (abs % 3600 == 0) return std.fmt.allocPrint(a, "UTC{c}{d}", .{ sign, abs / 3600 });
    return std.fmt.allocPrint(a, "UTC{c}{d}:{d:0>2}", .{ sign, abs / 3600, (abs % 3600) / 60 });
}

// ----------------------------------------------------------------------
// Rendering
// ----------------------------------------------------------------------

pub const RenderError = ParseError || Zones.Error || Writer.Error;

/// Writes a <time> element for the text inside {{time='…'}}.
pub fn writeTimeTag(w: *Writer, zs: ?*Zones, text: []const u8) (RenderError || error{NoTimezone})!void {
    const st = try parseStamp(text);
    if (!st.has_time) {
        // Date only: nothing to convert.
        try w.print("<time datetime=\"{d:0>4}-{d:0>2}-{d:0>2}\">", .{ @as(u32, @intCast(st.year)), st.month, st.day });
        try writeDate(w, st.year, st.month, st.day);
        return w.writeAll("</time>");
    }
    const zones = zs orelse return error.NoTimezone;
    const zone_name = st.zone orelse (if (zones.default.len > 0) zones.default else return error.NoTimezone);
    const zone = try zones.get(zone_name);

    const utc = zone.toUtc(stampSecs(st));
    const off = zone.at(utc);
    const u = civilFromSecs(utc);
    const l = civilFromSecs(utc + off.seconds);

    try w.print("<time class=\"localtime\" datetime=\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z\"{s}>", .{
        @as(u32, @intCast(u.y)), u.m, u.d, u.hh, u.mm, u.ss, if (st.has_seconds) " data-seconds" else "",
    });
    try writeDate(w, l.y, l.m, l.d);
    const h12: u8 = if (l.hh % 12 == 0) 12 else l.hh % 12;
    try w.print(", {d}:{d:0>2}", .{ h12, l.mm });
    if (st.has_seconds) try w.print(":{d:0>2}", .{l.ss});
    try w.print(" {s} ", .{if (l.hh < 12) "AM" else "PM"});
    for (off.abbrev) |c| switch (c) {
        '<', '>', '&', '"' => {},
        else => try w.writeByte(c),
    };
    try w.writeAll("</time>");
}

const month_short = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

fn writeDate(w: *Writer, y: i32, m: u8, d: u8) Writer.Error!void {
    try w.print("{s} {d}, {d}", .{ month_short[m - 1], d, @as(u32, @intCast(y)) });
}

/// Rewrites every <time class="localtime"> into the reader's timezone.
pub const script =
    \\<script>document.addEventListener("DOMContentLoaded",function(){var o={year:"numeric",month:"short",day:"numeric",hour:"numeric",minute:"2-digit",timeZoneName:"short"};document.querySelectorAll("time.localtime").forEach(function(t){var d=new Date(t.getAttribute("datetime"));if(isNaN(d))return;var f=Object.assign({},o);if(t.hasAttribute("data-seconds"))f.second="2-digit";t.title="Author's time: "+t.textContent;t.textContent=d.toLocaleString(undefined,f)})});</script>
    \\
;

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

fn expectTag(zs: *Zones, text: []const u8, expected: []const u8) !void {
    var buf: [512]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writeTimeTag(&w, zs, text);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "parseStamp formats" {
    const a = try parseStamp("12/1/26 12:41AM");
    try testing.expectEqual(@as(i32, 2026), a.year);
    try testing.expectEqual(@as(u8, 0), a.hour);
    try testing.expectEqual(@as(u8, 41), a.minute);
    const b = try parseStamp("2026-07-04 3:05:09 p.m. America/Chicago");
    try testing.expectEqual(@as(u8, 15), b.hour);
    try testing.expect(b.has_seconds);
    try testing.expectEqualStrings("America/Chicago", b.zone.?);
    const c = try parseStamp("2026-12-01T23:59");
    try testing.expectEqual(@as(u8, 23), c.hour);
    try testing.expectError(error.InvalidTime, parseStamp("13/1/26 1:00"));
    try testing.expectError(error.InvalidTime, parseStamp("2/30/26 1:00"));
    try testing.expectError(error.InvalidTime, parseStamp("12/1/26 13:00 PM"));
    try testing.expectError(error.InvalidTime, parseStamp("tomorrow"));
}

test "POSIX rule handles both sides of DST" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var zs: Zones = .{ .a = arena.allocator(), .io = null, .default = "EST5EDT,M3.2.0,M11.1.0" };
    try expectTag(&zs, "12/1/26 12:41AM", "<time class=\"localtime\" datetime=\"2026-12-01T05:41:00Z\">Dec 1, 2026, 12:41 AM EST</time>");
    try expectTag(&zs, "7/4/2026 9:00 PM", "<time class=\"localtime\" datetime=\"2026-07-05T01:00:00Z\">Jul 4, 2026, 9:00 PM EDT</time>");
    // DST starts 2026-03-08 02:00 EST; 03:30 is EDT.
    try expectTag(&zs, "2026-03-08 03:30", "<time class=\"localtime\" datetime=\"2026-03-08T07:30:00Z\">Mar 8, 2026, 3:30 AM EDT</time>");
    try expectTag(&zs, "2026-03-08 01:30", "<time class=\"localtime\" datetime=\"2026-03-08T06:30:00Z\">Mar 8, 2026, 1:30 AM EST</time>");
}

test "explicit zones and date-only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var zs: Zones = .{ .a = arena.allocator(), .io = null, .default = "" };
    try expectTag(&zs, "12/1/26 12:41AM PST", "<time class=\"localtime\" datetime=\"2026-12-01T08:41:00Z\">Dec 1, 2026, 12:41 AM PST</time>");
    try expectTag(&zs, "2026-12-01 18:00:30 +05:30", "<time class=\"localtime\" datetime=\"2026-12-01T12:30:30Z\" data-seconds>Dec 1, 2026, 6:00:30 PM UTC+5:30</time>");
    try expectTag(&zs, "12/1/26", "<time datetime=\"2026-12-01\">Dec 1, 2026</time>");
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try testing.expectError(error.NoTimezone, writeTimeTag(&w, &zs, "12/1/26 1:00"));
    try testing.expectError(error.UnknownZone, writeTimeTag(&w, &zs, "12/1/26 1:00 Mars/Olympus"));
}

test "IANA zone from zoneinfo, including past the table via footer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var zs: Zones = .{ .a = arena.allocator(), .io = testing.io, .default = "America/Indiana/Indianapolis" };
    _ = Io.Dir.cwd().statFile(testing.io, "/usr/share/zoneinfo/America/Indiana/Indianapolis", .{}) catch return error.SkipZigTest;
    try expectTag(&zs, "12/1/26 12:41AM", "<time class=\"localtime\" datetime=\"2026-12-01T05:41:00Z\">Dec 1, 2026, 12:41 AM EST</time>");
    try expectTag(&zs, "6/15/2050 8:00AM", "<time class=\"localtime\" datetime=\"2050-06-15T12:00:00Z\">Jun 15, 2050, 8:00 AM EDT</time>");
    // Indiana didn't observe DST in 1990.
    try expectTag(&zs, "6/15/1990 8:00AM", "<time class=\"localtime\" datetime=\"1990-06-15T13:00:00Z\">Jun 15, 1990, 8:00 AM EST</time>");
    try expectTag(&zs, "6/15/2026 8:00AM Asia/Kolkata", "<time class=\"localtime\" datetime=\"2026-06-15T02:30:00Z\">Jun 15, 2026, 8:00 AM IST</time>");
}
