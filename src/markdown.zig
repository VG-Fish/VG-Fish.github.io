//! A small markdown → HTML renderer.
//!
//! Supports the subset a lab-notebook blog needs: ATX headings (with ids),
//! paragraphs, emphasis/strong/strikethrough, inline code, fenced code,
//! links, images (image-only paragraphs become <figure>s), autolinks,
//! blockquotes, nested ordered/unordered/task lists, GFM tables, horizontal
//! rules, raw HTML, and LaTeX math (`$…$`, `$$…$$`) left for KaTeX.
//!
//! Every relative link/image target is recorded in `Result.refs` so the site
//! builder can check that the file exists and decide what goes in the
//! auto-gallery.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Writer = std.Io.Writer;
const localtime = @import("localtime.zig");

pub const Error = Writer.Error || Allocator.Error;

pub const Options = struct {
    /// Prepended to relative URLs (used when a post is rendered somewhere
    /// other than its own folder: series "full" pages and the RSS feed).
    url_prefix: []const u8 = "",
    /// Prepended to heading ids so several posts can share one page.
    id_prefix: []const u8 = "",
    /// Timezones for {{time='…'}} tags.
    zones: ?*localtime.Zones = null,
};

pub const Heading = struct {
    level: u8,
    id: []const u8,
    /// Rendered inline HTML of the heading text.
    html: []const u8,
    /// Raw markdown source of the heading text.
    text: []const u8,
};

pub const Result = struct {
    html: []const u8,
    has_math: bool,
    /// True when a fenced block names a language worth highlighting.
    has_code: bool,
    /// True when a {{time='…'}} tag needs the local-time script.
    has_time: bool,
    /// Problems found while rendering (e.g. unreadable times).
    errors: []const []const u8,
    /// Relative link/image targets, percent-decoded, without query/fragment.
    refs: []const []const u8,
    headings: []const Heading,
};

pub fn render(a: Allocator, src: []const u8, opts: Options) Error!Result {
    var r: Renderer = .{ .a = a, .opts = opts };
    const lines = try splitLines(a, src);
    var out: Writer.Allocating = .init(a);
    try r.blocks(&out.writer, lines, false);
    return .{
        .html = out.written(),
        .has_math = r.has_math,
        .has_code = r.has_code,
        .has_time = r.has_time,
        .errors = r.errors.items,
        .refs = r.refs.items,
        .headings = r.headings.items,
    };
}

const Renderer = struct {
    a: Allocator,
    opts: Options,
    has_math: bool = false,
    has_code: bool = false,
    has_time: bool = false,
    errors: std.ArrayList([]const u8) = .empty,
    refs: std.ArrayList([]const u8) = .empty,
    headings: std.ArrayList(Heading) = .empty,
    used_ids: std.StringHashMapUnmanaged(void) = .empty,

    // ------------------------------------------------------------------
    // Blocks
    // ------------------------------------------------------------------

    fn blocks(r: *Renderer, w: *Writer, lines: []const []const u8, tight: bool) Error!void {
        var i: usize = 0;
        while (i < lines.len) {
            const line = lines[i];
            if (isBlank(line)) {
                i += 1;
            } else if (indentOf(line) >= 4) {
                i = try r.indentedCode(w, lines, i);
            } else if (fenceOpen(line)) |f| {
                i = try r.fencedCode(w, lines, i, f);
            } else if (isMathOpen(line)) {
                i = try r.mathBlock(w, lines, i);
            } else if (parseHeading(line)) |h| {
                try r.heading(w, h.level, h.text);
                i += 1;
            } else if (isHr(line)) {
                try w.writeAll("<hr>\n");
                i += 1;
            } else if (isQuote(line)) {
                i = try r.quote(w, lines, i);
            } else if (listMarker(line)) |m| {
                i = try r.list(w, lines, i, m);
            } else if (i + 1 < lines.len and isTableStart(line, lines[i + 1])) {
                i = try r.table(w, lines, i);
            } else if (htmlBlockStart(line)) {
                i = try r.htmlBlock(w, lines, i);
            } else {
                i = try r.paragraph(w, lines, i, tight);
            }
        }
    }

    fn fencedCode(r: *Renderer, w: *Writer, lines: []const []const u8, start: usize, f: Fence) Error!usize {
        var lang = f.info;
        if (mem.findAny(u8, lang, " \t{")) |sp| lang = lang[0..sp];

        var body: std.ArrayList(u8) = .empty;
        var i = start + 1;
        var first = true;
        while (i < lines.len and !isFenceClose(lines[i], f)) : (i += 1) {
            const line = lines[i];
            const strip = @min(f.indent, indentOf(line));
            if (!first) try body.append(r.a, '\n');
            try body.appendSlice(r.a, line[strip..]);
            first = false;
        }
        if (i < lines.len) i += 1; // closing fence

        if (eqlAny(lang, &.{ "math", "latex", "tex", "katex" })) {
            r.has_math = true;
            try w.writeAll("<div class=\"math display\">");
            try escape(w, body.items);
            try w.writeAll("</div>\n");
            return i;
        }

        const plain = lang.len == 0 or eqlAny(lang, &.{ "text", "txt", "plaintext", "output", "log", "console" });
        if (!plain) r.has_code = true;
        try w.writeAll("<pre><code class=\"language-");
        try escape(w, if (plain) "plaintext" else lang);
        try w.writeAll("\">");
        try escape(w, body.items);
        try w.writeAll("</code></pre>\n");
        return i;
    }

    fn indentedCode(r: *Renderer, w: *Writer, lines: []const []const u8, start: usize) Error!usize {
        var end = start;
        var i = start;
        while (i < lines.len and (isBlank(lines[i]) or indentOf(lines[i]) >= 4)) : (i += 1) {
            if (!isBlank(lines[i])) end = i + 1;
        }
        try w.writeAll("<pre><code class=\"language-plaintext\">");
        for (lines[start..end], 0..) |line, k| {
            if (k > 0) try w.writeByte('\n');
            try escape(w, if (line.len >= 4) line[4..] else "");
        }
        try w.writeAll("</code></pre>\n");
        _ = r;
        return end;
    }

    fn mathBlock(r: *Renderer, w: *Writer, lines: []const []const u8, start: usize) Error!usize {
        r.has_math = true;
        const t = trim(lines[start]);
        var body: std.ArrayList(u8) = .empty;
        var i = start + 1;
        if (t.len >= 4 and mem.endsWith(u8, t, "$$")) {
            try body.appendSlice(r.a, t[2 .. t.len - 2]);
        } else {
            try body.appendSlice(r.a, t[2..]);
            while (i < lines.len) {
                const lt = trimEnd(lines[i]);
                i += 1;
                if (mem.endsWith(u8, lt, "$$")) {
                    try body.append(r.a, '\n');
                    try body.appendSlice(r.a, lt[0 .. lt.len - 2]);
                    break;
                }
                try body.append(r.a, '\n');
                try body.appendSlice(r.a, lines[i - 1]);
            }
        }
        try w.writeAll("<div class=\"math display\">");
        try escape(w, trim(body.items));
        try w.writeAll("</div>\n");
        return i;
    }

    fn heading(r: *Renderer, w: *Writer, level: u8, text: []const u8) Error!void {
        var inner: Writer.Allocating = .init(r.a);
        try r.inlines(&inner.writer, text, false);
        const html = inner.written();

        const base = try slugify(r.a, text);
        var id = try mem.concat(r.a, u8, &.{ r.opts.id_prefix, base });
        var n: usize = 1;
        while (r.used_ids.contains(id)) : (n += 1) {
            id = try std.fmt.allocPrint(r.a, "{s}{s}-{d}", .{ r.opts.id_prefix, base, n });
        }
        try r.used_ids.put(r.a, id, {});
        try r.headings.append(r.a, .{ .level = level, .id = id, .html = html, .text = text });

        try w.print("<h{d} id=\"{s}\">{s}</h{d}>\n", .{ level, id, html, level });
    }

    fn quote(r: *Renderer, w: *Writer, lines: []const []const u8, start: usize) Error!usize {
        var inner: std.ArrayList([]const u8) = .empty;
        var i = start;
        while (i < lines.len) : (i += 1) {
            const line = lines[i];
            if (isQuote(line)) {
                var s = line[indentOf(line) + 1 ..];
                if (s.len > 0 and s[0] == ' ') s = s[1..];
                try inner.append(r.a, s);
            } else if (!isBlank(line) and inner.items.len > 0 and
                !isBlank(inner.items[inner.items.len - 1]) and !startsBlock(line))
            {
                try inner.append(r.a, line); // lazy continuation
            } else break;
        }
        try w.writeAll("<blockquote>\n");
        try r.blocks(w, inner.items, false);
        try w.writeAll("</blockquote>\n");
        return i;
    }

    fn list(r: *Renderer, w: *Writer, lines: []const []const u8, start: usize, first: Marker) Error!usize {
        var items: std.ArrayList(std.ArrayList([]const u8)) = .empty;
        var cur: std.ArrayList([]const u8) = .empty;
        try cur.append(r.a, first.content);
        var col = first.content_col;
        var loose = false;
        var pending_blank = false;
        var i = start + 1;

        while (i < lines.len) {
            const line = lines[i];
            if (isBlank(line)) {
                try cur.append(r.a, "");
                pending_blank = true;
                i += 1;
                continue;
            }
            if (indentOf(line) >= col) {
                if (pending_blank) loose = true;
                try cur.append(r.a, line[col..]);
                pending_blank = false;
                i += 1;
                continue;
            }
            if (listMarker(line)) |m| {
                if (m.ordered == first.ordered and m.ch == first.ch) {
                    if (pending_blank) loose = true;
                    trimTrailingBlank(&cur);
                    try items.append(r.a, cur);
                    cur = .empty;
                    try cur.append(r.a, m.content);
                    col = m.content_col;
                    pending_blank = false;
                    i += 1;
                    continue;
                }
            }
            if (!pending_blank and !startsBlock(line)) {
                try cur.append(r.a, trimStart(line)); // lazy continuation
                i += 1;
                continue;
            }
            break;
        }
        trimTrailingBlank(&cur);
        try items.append(r.a, cur);

        if (first.ordered) {
            if (first.start != 1) try w.print("<ol start=\"{d}\">\n", .{first.start}) else try w.writeAll("<ol>\n");
        } else try w.writeAll("<ul>\n");

        for (items.items) |item| {
            var item_lines = item.items;
            var checked: ?bool = null;
            if (item_lines.len > 0) {
                const fl = item_lines[0];
                if (mem.startsWith(u8, fl, "[ ] ") or mem.eql(u8, fl, "[ ]")) {
                    checked = false;
                } else if (mem.startsWith(u8, fl, "[x] ") or mem.startsWith(u8, fl, "[X] ") or
                    mem.eql(u8, fl, "[x]") or mem.eql(u8, fl, "[X]"))
                {
                    checked = true;
                }
                if (checked != null) {
                    const copy = try r.a.dupe([]const u8, item_lines);
                    copy[0] = if (fl.len > 4) fl[4..] else "";
                    item_lines = copy;
                }
            }
            if (checked) |c| {
                try w.writeAll(if (c)
                    "<li class=\"task\"><input type=\"checkbox\" disabled checked> "
                else
                    "<li class=\"task\"><input type=\"checkbox\" disabled> ");
            } else try w.writeAll("<li>");
            try r.blocks(w, item_lines, !loose);
            try trimTrailingNewline(w);
            try w.writeAll("</li>\n");
        }
        try w.writeAll(if (first.ordered) "</ol>\n" else "</ul>\n");
        return i;
    }

    fn table(r: *Renderer, w: *Writer, lines: []const []const u8, start: usize) Error!usize {
        const header = try splitRow(r.a, lines[start]);
        const delims = try splitRow(r.a, lines[start + 1]);
        const aligns = try r.a.alloc([]const u8, header.len);
        for (aligns, 0..) |*al, c| {
            al.* = "";
            if (c >= delims.len) continue;
            const d = delims[c];
            const left = d.len > 0 and d[0] == ':';
            const right = d.len > 0 and d[d.len - 1] == ':';
            if (left and right) al.* = " style=\"text-align:center\"" else if (right) al.* = " style=\"text-align:right\"" else if (left) al.* = " style=\"text-align:left\"";
        }

        try w.writeAll("<div class=\"table-wrap\"><table>\n<thead>\n<tr>");
        for (header, 0..) |cell, c| {
            try w.print("<th{s}>", .{aligns[c]});
            try r.inlines(w, cell, false);
            try w.writeAll("</th>");
        }
        try w.writeAll("</tr>\n</thead>\n<tbody>\n");
        var i = start + 2;
        while (i < lines.len and !isBlank(lines[i]) and mem.findScalar(u8, lines[i], '|') != null) : (i += 1) {
            const cells = try splitRow(r.a, lines[i]);
            try w.writeAll("<tr>");
            for (0..header.len) |c| {
                try w.print("<td{s}>", .{aligns[c]});
                if (c < cells.len) try r.inlines(w, cells[c], false);
                try w.writeAll("</td>");
            }
            try w.writeAll("</tr>\n");
        }
        try w.writeAll("</tbody>\n</table></div>\n");
        return i;
    }

    fn htmlBlock(r: *Renderer, w: *Writer, lines: []const []const u8, start: usize) Error!usize {
        const comment = mem.startsWith(u8, trimStart(lines[start]), "<!--");
        var i = start;
        while (i < lines.len) {
            const line = lines[i];
            if (!comment and isBlank(line)) break;
            try r.rawHtml(w, line);
            try w.writeByte('\n');
            i += 1;
            if (comment and mem.find(u8, line, "-->") != null) break;
        }
        return i;
    }

    fn paragraph(r: *Renderer, w: *Writer, lines: []const []const u8, start: usize, tight: bool) Error!usize {
        var text: std.ArrayList(u8) = .empty;
        var i = start;
        while (i < lines.len) : (i += 1) {
            const line = lines[i];
            if (i > start) {
                if (isBlank(line) or startsBlock(line)) break;
                if (i + 1 < lines.len and isTableStart(line, lines[i + 1])) break;
                try text.append(r.a, '\n');
            }
            try text.appendSlice(r.a, trimStart(line));
        }
        const t = trimEnd(text.items);

        if (try r.imagesOnly(w, t)) return i;

        if (!tight) try w.writeAll("<p>");
        try r.inlines(w, t, false);
        try w.writeAll(if (tight) "\n" else "</p>\n");
        return i;
    }

    /// Renders a paragraph made only of images as figures. Returns false
    /// (writing nothing) if the paragraph contains anything else.
    fn imagesOnly(r: *Renderer, w: *Writer, t: []const u8) Error!bool {
        var imgs: std.ArrayList(Link) = .empty;
        var i: usize = 0;
        while (i < t.len) {
            if (isWs(t[i])) {
                i += 1;
                continue;
            }
            if (t[i] != '!' or i + 1 >= t.len or t[i + 1] != '[') return false;
            const l = parseLink(t, i + 1) orelse return false;
            try imgs.append(r.a, l);
            i = l.end;
        }
        if (imgs.items.len == 0) return false;

        if (imgs.items.len > 1) try w.writeAll("<div class=\"figures\">\n");
        for (imgs.items) |l| {
            try w.writeAll("<figure><a href=\"");
            try r.url(w, l.url);
            try w.writeAll("\"><img src=\"");
            try r.url(w, l.url);
            try w.writeAll("\" alt=\"");
            try escape(w, l.label);
            try w.writeAll("\" loading=\"lazy\"></a>");
            const caption = l.title orelse l.label;
            if (caption.len > 0) {
                try w.writeAll("<figcaption>");
                try r.inlines(w, caption, true);
                try w.writeAll("</figcaption>");
            }
            try w.writeAll("</figure>\n");
        }
        if (imgs.items.len > 1) try w.writeAll("</div>\n");
        return true;
    }

    // ------------------------------------------------------------------
    // Inlines
    // ------------------------------------------------------------------

    fn inlines(r: *Renderer, w: *Writer, text: []const u8, in_link: bool) Error!void {
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            switch (c) {
                '\\' => {
                    if (i + 1 < text.len and text[i + 1] == '\n') {
                        try w.writeAll("<br>\n");
                        i += 2;
                    } else if (i + 1 < text.len and isPunct(text[i + 1])) {
                        try escape(w, text[i + 1 .. i + 2]);
                        i += 2;
                    } else {
                        try w.writeByte('\\');
                        i += 1;
                    }
                },
                '`' => {
                    if (codeSpan(text, i)) |cs| {
                        try w.writeAll("<code>");
                        try escape(w, cs.content);
                        try w.writeAll("</code>");
                        i = cs.end;
                    } else {
                        const n = runLen(text, i, '`');
                        try w.writeAll(text[i .. i + n]);
                        i += n;
                    }
                },
                '$' => {
                    if (mathSpan(text, i)) |ms| {
                        r.has_math = true;
                        try w.writeAll(if (ms.display) "<span class=\"math display\">" else "<span class=\"math\">");
                        try escape(w, ms.content);
                        try w.writeAll("</span>");
                        i = ms.end;
                    } else {
                        try w.writeByte('$');
                        i += 1;
                    }
                },
                '!' => {
                    if (i + 1 < text.len and text[i + 1] == '[') {
                        if (parseLink(text, i + 1)) |l| {
                            try w.writeAll("<img src=\"");
                            try r.url(w, l.url);
                            try w.writeAll("\" alt=\"");
                            try escape(w, l.label);
                            try w.writeByte('"');
                            if (l.title) |tt| {
                                try w.writeAll(" title=\"");
                                try escape(w, tt);
                                try w.writeByte('"');
                            }
                            try w.writeAll(" loading=\"lazy\">");
                            i = l.end;
                            continue;
                        }
                    }
                    try w.writeByte('!');
                    i += 1;
                },
                '[' => {
                    if (!in_link) {
                        if (parseLink(text, i)) |l| {
                            try w.writeAll("<a href=\"");
                            try r.url(w, l.url);
                            try w.writeByte('"');
                            if (l.title) |tt| {
                                try w.writeAll(" title=\"");
                                try escape(w, tt);
                                try w.writeByte('"');
                            }
                            try w.writeByte('>');
                            try r.inlines(w, l.label, true);
                            try w.writeAll("</a>");
                            i = l.end;
                            continue;
                        }
                    }
                    try w.writeByte('[');
                    i += 1;
                },
                '<' => {
                    if (autolink(text, i)) |al| {
                        try w.writeAll("<a href=\"");
                        try r.url(w, al.url);
                        try w.writeAll("\">");
                        try escape(w, al.url);
                        try w.writeAll("</a>");
                        i = al.end;
                    } else if (inlineHtmlEnd(text, i)) |end| {
                        try r.rawHtml(w, text[i..end]);
                        i = end;
                    } else {
                        try w.writeAll("&lt;");
                        i += 1;
                    }
                },
                '*', '_', '~' => {
                    if (try r.emphasis(w, text, i, in_link)) |end| {
                        i = end;
                    } else {
                        const n = runLen(text, i, c);
                        try w.writeAll(text[i .. i + n]);
                        i += n;
                    }
                },
                '{' => {
                    if (mem.startsWith(u8, text[i..], "{{time=")) {
                        if (mem.findPos(u8, text, i, "}}")) |close| {
                            try r.timeTag(w, text[i + "{{time=".len .. close], text[i .. close + 2]);
                            i = close + 2;
                            continue;
                        }
                    }
                    try w.writeByte('{');
                    i += 1;
                },
                '&' => {
                    if (entityEnd(text, i)) |end| {
                        try w.writeAll(text[i..end]);
                        i = end;
                    } else {
                        try w.writeAll("&amp;");
                        i += 1;
                    }
                },
                ' ' => {
                    const n = runLen(text, i, ' ');
                    if (i + n < text.len and text[i + n] == '\n') {
                        try w.writeAll(if (n >= 2) "<br>\n" else "\n");
                        i += n + 1;
                    } else if (i + n >= text.len) {
                        i += n;
                    } else {
                        try w.writeAll(text[i .. i + n]);
                        i += n;
                    }
                },
                'h' => {
                    if (!in_link and (i == 0 or !std.ascii.isAlphanumeric(text[i - 1]))) {
                        if (bareUrlEnd(text, i)) |end| {
                            try w.writeAll("<a href=\"");
                            try r.url(w, text[i..end]);
                            try w.writeAll("\">");
                            try escape(w, text[i..end]);
                            try w.writeAll("</a>");
                            i = end;
                            continue;
                        }
                    }
                    try w.writeByte('h');
                    i += 1;
                },
                else => {
                    try escape(w, text[i .. i + 1]);
                    i += 1;
                },
            }
        }
    }

    fn emphasis(r: *Renderer, w: *Writer, text: []const u8, i: usize, in_link: bool) Error!?usize {
        const c = text[i];
        const run = runLen(text, i, c);
        const after = i + run;
        if (after >= text.len or isWs(text[after])) return null;

        if (c == '~') {
            if (run != 2) return null;
            const cl = findCloser(text, after, c, 2) orelse return null;
            try w.writeAll("<del>");
            try r.inlines(w, text[after..cl], in_link);
            try w.writeAll("</del>");
            return cl + 2;
        }
        if (c == '_' and i > 0 and std.ascii.isAlphanumeric(text[i - 1])) return null;

        if (run >= 2) {
            if (findCloser(text, i + 2, c, 2)) |cl| {
                try w.writeAll("<strong>");
                try r.inlines(w, text[i + 2 .. cl], in_link);
                try w.writeAll("</strong>");
                return cl + 2;
            }
        }
        if (findCloser(text, i + 1, c, 1)) |cl| {
            try w.writeAll("<em>");
            try r.inlines(w, text[i + 1 .. cl], in_link);
            try w.writeAll("</em>");
            return cl + 1;
        }
        return null;
    }

    /// {{time='12/1/26 12:41AM'}} → <time> shown in the reader's timezone.
    fn timeTag(r: *Renderer, w: *Writer, arg: []const u8, raw: []const u8) Error!void {
        var v = mem.trim(u8, arg, " \t");
        if (v.len >= 2 and (v[0] == '\'' or v[0] == '"') and v[v.len - 1] == v[0]) v = v[1 .. v.len - 1];
        var tmp: Writer.Allocating = .init(r.a);
        if (localtime.writeTimeTag(&tmp.writer, r.opts.zones, v)) {
            const html = tmp.written();
            if (mem.find(u8, html, "localtime") != null) r.has_time = true;
            return w.writeAll(html);
        } else |err| {
            const why: []const u8 = switch (err) {
                error.InvalidTime => "can't read this time; write it like 12/1/26 12:41AM or 2026-12-01 00:41",
                error.UnknownZone => "unknown timezone; use a name like America/New_York, an abbreviation like PST, or an offset like +05:30",
                error.NoTimezone => "no timezone known; set `timezone:` in site.conf or write one after the time",
                error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            };
            try r.errors.append(r.a, try std.fmt.allocPrint(r.a, "{s}: {s}", .{ raw, why }));
            try escape(w, raw);
        }
    }

    /// Writes a URL attribute value: applies the prefix to relative URLs,
    /// records them as references, and percent-encodes unsafe bytes.
    fn url(r: *Renderer, w: *Writer, raw: []const u8) Error!void {
        if (isLocalRef(raw)) {
            try r.recordRef(raw);
            try encodeUrl(w, r.opts.url_prefix);
        }
        try encodeUrl(w, raw);
    }

    fn recordRef(r: *Renderer, raw: []const u8) Error!void {
        var s = raw;
        if (mem.findAny(u8, s, "?#")) |q| s = s[0..q];
        if (s.len == 0) return;
        const decoded = try percentDecode(r.a, s);
        var d: []const u8 = decoded;
        while (mem.startsWith(u8, d, "./")) d = d[2..];
        for (r.refs.items) |existing| if (mem.eql(u8, existing, d)) return;
        try r.refs.append(r.a, d);
    }

    /// Passes raw HTML through, rewriting relative src/href/poster values.
    fn rawHtml(r: *Renderer, w: *Writer, s: []const u8) Error!void {
        const attrs = [_][]const u8{ "src=\"", "href=\"", "poster=\"" };
        var last: usize = 0;
        var i: usize = 1;
        outer: while (i < s.len) : (i += 1) {
            if (!isWs(s[i - 1])) continue;
            for (attrs) |attr| {
                if (!mem.startsWith(u8, s[i..], attr)) continue;
                const vstart = i + attr.len;
                const vend = mem.findScalarPos(u8, s, vstart, '"') orelse continue;
                const val = s[vstart..vend];
                try w.writeAll(s[last..vstart]);
                if (isLocalRef(val)) {
                    try r.recordRef(val);
                    try w.writeAll(r.opts.url_prefix);
                }
                try w.writeAll(val);
                last = vend;
                i = vend;
                continue :outer;
            }
        }
        try w.writeAll(s[last..]);
    }
};

// ----------------------------------------------------------------------
// Line-level helpers
// ----------------------------------------------------------------------

fn splitLines(a: Allocator, src: []const u8) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| {
        var line = raw;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        // Expand tabs in leading whitespace to 4-column stops.
        var lead: usize = 0;
        while (lead < line.len and (line[lead] == ' ' or line[lead] == '\t')) lead += 1;
        if (mem.findScalar(u8, line[0..lead], '\t') != null) {
            var buf: std.ArrayList(u8) = .empty;
            for (line[0..lead]) |ch| {
                if (ch == '\t') {
                    try buf.append(a, ' ');
                    while (buf.items.len % 4 != 0) try buf.append(a, ' ');
                } else try buf.append(a, ' ');
            }
            try buf.appendSlice(a, line[lead..]);
            line = buf.items;
        }
        try lines.append(a, line);
    }
    return lines.items;
}

fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn isBlank(line: []const u8) bool {
    for (line) |c| if (!isWs(c)) return false;
    return true;
}

fn indentOf(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and line[n] == ' ') n += 1;
    return n;
}

fn trim(s: []const u8) []const u8 {
    return mem.trim(u8, s, " \t\r\n");
}
fn trimStart(s: []const u8) []const u8 {
    return mem.trimStart(u8, s, " \t");
}
fn trimEnd(s: []const u8) []const u8 {
    return mem.trimEnd(u8, s, " \t\r\n");
}

fn eqlAny(s: []const u8, options: []const []const u8) bool {
    for (options) |o| if (std.ascii.eqlIgnoreCase(s, o)) return true;
    return false;
}

fn runLen(text: []const u8, i: usize, c: u8) usize {
    var n: usize = 0;
    while (i + n < text.len and text[i + n] == c) n += 1;
    return n;
}

fn trimTrailingBlank(list: *std.ArrayList([]const u8)) void {
    while (list.items.len > 0 and isBlank(list.items[list.items.len - 1])) list.items.len -= 1;
}

fn trimTrailingNewline(w: *Writer) Writer.Error!void {
    // Writer.Allocating keeps everything buffered, so we can peek/undo.
    if (w.end > 0 and w.buffer[w.end - 1] == '\n') w.end -= 1;
}

const Fence = struct { ch: u8, len: usize, indent: usize, info: []const u8 };

fn fenceOpen(line: []const u8) ?Fence {
    const ind = indentOf(line);
    if (ind > 3) return null;
    const rest = line[ind..];
    if (rest.len < 3 or (rest[0] != '`' and rest[0] != '~')) return null;
    const n = runLen(rest, 0, rest[0]);
    if (n < 3) return null;
    const info = trim(rest[n..]);
    if (rest[0] == '`' and mem.findScalar(u8, info, '`') != null) return null;
    return .{ .ch = rest[0], .len = n, .indent = ind, .info = info };
}

fn isFenceClose(line: []const u8, f: Fence) bool {
    const ind = indentOf(line);
    if (ind > 3) return false;
    const rest = line[ind..];
    const n = runLen(rest, 0, f.ch);
    return n >= f.len and isBlank(rest[n..]);
}

fn isMathOpen(line: []const u8) bool {
    return indentOf(line) <= 3 and mem.startsWith(u8, trim(line), "$$");
}

const HeadingLine = struct { level: u8, text: []const u8 };

fn parseHeading(line: []const u8) ?HeadingLine {
    const ind = indentOf(line);
    if (ind > 3) return null;
    const rest = line[ind..];
    const n = runLen(rest, 0, '#');
    if (n == 0 or n > 6) return null;
    if (n < rest.len and rest[n] != ' ' and rest[n] != '\t') return null;
    var t = trim(rest[n..]);
    // Optional closing #'s.
    var j = t.len;
    while (j > 0 and t[j - 1] == '#') j -= 1;
    if (j == 0) t = "" else if (j < t.len and (t[j - 1] == ' ' or t[j - 1] == '\t')) t = trimEnd(t[0..j]);
    return .{ .level = @intCast(n), .text = t };
}

fn isHr(line: []const u8) bool {
    const ind = indentOf(line);
    if (ind > 3) return false;
    const rest = line[ind..];
    if (rest.len == 0) return false;
    const ch = rest[0];
    if (ch != '-' and ch != '*' and ch != '_') return false;
    var count: usize = 0;
    for (rest) |c| {
        if (c == ch) count += 1 else if (c != ' ' and c != '\t') return false;
    }
    return count >= 3;
}

fn isQuote(line: []const u8) bool {
    const ind = indentOf(line);
    return ind <= 3 and ind < line.len and line[ind] == '>';
}

const Marker = struct {
    ordered: bool,
    /// Bullet char for unordered lists, delimiter ('.' or ')') for ordered.
    ch: u8,
    start: u32,
    content_col: usize,
    content: []const u8,
};

fn listMarker(line: []const u8) ?Marker {
    const ind = indentOf(line);
    if (ind > 3) return null;
    const rest = line[ind..];
    if (rest.len == 0) return null;

    var m: Marker = .{ .ordered = false, .ch = 0, .start = 1, .content_col = 0, .content = "" };
    var mlen: usize = 0;
    if (rest[0] == '-' or rest[0] == '*' or rest[0] == '+') {
        if (isHr(line)) return null;
        m.ch = rest[0];
        mlen = 1;
    } else {
        var n: usize = 0;
        while (n < rest.len and n < 9 and std.ascii.isDigit(rest[n])) n += 1;
        if (n == 0 or n >= rest.len or (rest[n] != '.' and rest[n] != ')')) return null;
        m.ordered = true;
        m.ch = rest[n];
        m.start = std.fmt.parseInt(u32, rest[0..n], 10) catch 1;
        mlen = n + 1;
    }
    const after = rest[mlen..];
    if (after.len == 0 or isBlank(after)) {
        m.content_col = ind + mlen + 1;
        m.content = "";
        return m;
    }
    if (after[0] != ' ' and after[0] != '\t') return null;
    var sp = indentOf(after);
    if (sp > 4) sp = 1;
    m.content_col = ind + mlen + sp;
    m.content = after[sp..];
    return m;
}

const block_tags = [_][]const u8{
    "address", "article", "aside",    "audio",  "blockquote", "canvas", "center",  "details",
    "dialog",  "div",     "dl",       "embed",  "fieldset",   "figure", "footer",  "form",
    "h1",      "h2",      "h3",       "h4",     "h5",         "h6",     "header",  "hr",
    "iframe",  "img",     "nav",      "object", "ol",         "p",      "picture", "pre",
    "script",  "section", "style",    "svg",    "table",      "ul",     "video",   "figcaption",
    "summary", "source",  "noscript",
};

fn htmlBlockStart(line: []const u8) bool {
    const ind = indentOf(line);
    if (ind > 3) return false;
    const rest = line[ind..];
    if (rest.len < 2 or rest[0] != '<') return false;
    if (mem.startsWith(u8, rest, "<!--")) return true;
    var s = rest[1..];
    if (s.len > 0 and s[0] == '/') s = s[1..];
    var n: usize = 0;
    while (n < s.len and std.ascii.isAlphanumeric(s[n])) n += 1;
    if (n == 0) return false;
    if (n < s.len and s[n] != ' ' and s[n] != '>' and s[n] != '/' and s[n] != '\t') return false;
    for (block_tags) |t| if (std.ascii.eqlIgnoreCase(s[0..n], t)) return true;
    return false;
}

fn startsBlock(line: []const u8) bool {
    if (fenceOpen(line) != null or isMathOpen(line) or parseHeading(line) != null or
        isHr(line) or isQuote(line) or htmlBlockStart(line)) return true;
    if (listMarker(line)) |m| return m.content.len > 0 and (!m.ordered or m.start == 1);
    return false;
}

fn isDelimRow(line: []const u8) bool {
    const t = trim(line);
    if (t.len == 0 or mem.findScalar(u8, t, '-') == null) return false;
    for (t) |c| if (c != '|' and c != ':' and c != '-' and c != ' ' and c != '\t') return false;
    return true;
}

fn isTableStart(line: []const u8, next: []const u8) bool {
    if (mem.findScalar(u8, line, '|') == null or !isDelimRow(next)) return false;
    if (mem.findScalar(u8, next, '|') == null) return false;
    return countCells(line) == countCells(next);
}

fn countCells(line: []const u8) usize {
    var buf: [64][]const u8 = undefined;
    return splitRowInto(line, &buf);
}

fn splitRow(a: Allocator, line: []const u8) Allocator.Error![]const []const u8 {
    var buf: [64][]const u8 = undefined;
    const n = splitRowInto(line, &buf);
    return a.dupe([]const u8, buf[0..n]);
}

fn splitRowInto(line: []const u8, out: [][]const u8) usize {
    var t = trim(line);
    if (t.len > 0 and t[0] == '|') t = t[1..];
    if (t.len > 0 and t[t.len - 1] == '|' and !(t.len > 1 and t[t.len - 2] == '\\')) t = t[0 .. t.len - 1];
    var n: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < t.len) : (i += 1) {
        const c = t[i];
        if (c == '\\') {
            i += 1;
        } else if (c == '`') {
            if (codeSpan(t, i)) |cs| i = cs.end - 1;
        } else if (c == '|') {
            if (n < out.len) out[n] = trim(t[start..i]);
            n += 1;
            start = i + 1;
        }
    }
    if (n < out.len) out[n] = trim(t[start..]);
    n += 1;
    return @min(n, out.len);
}

// ----------------------------------------------------------------------
// Inline helpers
// ----------------------------------------------------------------------

const Span = struct { content: []const u8, end: usize, display: bool = false };

fn codeSpan(text: []const u8, i: usize) ?Span {
    const n = runLen(text, i, '`');
    var j = i + n;
    while (j < text.len) {
        if (text[j] == '`') {
            const m = runLen(text, j, '`');
            if (m == n) {
                var content = text[i + n .. j];
                if (content.len >= 2 and content[0] == ' ' and content[content.len - 1] == ' ' and !isBlank(content))
                    content = content[1 .. content.len - 1];
                return .{ .content = content, .end = j + m };
            }
            j += m;
        } else j += 1;
    }
    return null;
}

fn mathSpan(text: []const u8, i: usize) ?Span {
    if (i + 1 < text.len and text[i + 1] == '$') {
        const close = mem.findPos(u8, text, i + 2, "$$") orelse return null;
        if (close == i + 2) return null;
        return .{ .content = text[i + 2 .. close], .end = close + 2, .display = true };
    }
    if (i + 1 >= text.len or isWs(text[i + 1])) return null;
    var j = i + 1;
    while (j < text.len) : (j += 1) {
        if (text[j] == '\\') {
            j += 1;
            continue;
        }
        if (text[j] == '$') {
            if (!isWs(text[j - 1]) and (j + 1 >= text.len or !std.ascii.isDigit(text[j + 1])))
                return .{ .content = text[i + 1 .. j], .end = j + 1 };
        }
    }
    return null;
}

/// Finds a closing delimiter run of `c` usable to close an `n`-length opener.
/// Returns the index where the closing `n` characters start.
fn findCloser(text: []const u8, from: usize, c: u8, n: usize) ?usize {
    var j = from;
    while (j < text.len) {
        const ch = text[j];
        if (ch == '\\') {
            j += 2;
            continue;
        }
        if (ch == '`') {
            if (codeSpan(text, j)) |cs| {
                j = cs.end;
                continue;
            }
        }
        if (ch == '$') {
            if (mathSpan(text, j)) |ms| {
                j = ms.end;
                continue;
            }
        }
        if (ch == c) {
            const run = runLen(text, j, c);
            const can_close = j > from and !isWs(text[j - 1]) and
                !(c == '_' and j + run < text.len and std.ascii.isAlphanumeric(text[j + run]));
            if (can_close and (run == n or run >= 3)) return j + run - n;
            j += run;
            continue;
        }
        j += 1;
    }
    return null;
}

const Link = struct { label: []const u8, url: []const u8, title: ?[]const u8, end: usize };

/// Parses `[label](url "title")` starting at the `[`.
fn parseLink(text: []const u8, i: usize) ?Link {
    var depth: usize = 0;
    var j = i;
    while (j < text.len) {
        const ch = text[j];
        if (ch == '\\') {
            j += 2;
            continue;
        }
        if (ch == '`') {
            if (codeSpan(text, j)) |cs| {
                j = cs.end;
                continue;
            }
        }
        if (ch == '[') depth += 1 else if (ch == ']') {
            depth -= 1;
            if (depth == 0) break;
        }
        j += 1;
    }
    if (j >= text.len) return null;
    const label = text[i + 1 .. j];
    const k = j + 1;
    if (k >= text.len or text[k] != '(') return null;

    var pd: usize = 0;
    var m = k;
    while (m < text.len) : (m += 1) {
        const ch = text[m];
        if (ch == '\\') {
            m += 1;
            continue;
        }
        if (ch == '(') pd += 1 else if (ch == ')') {
            pd -= 1;
            if (pd == 0) break;
        }
    }
    if (m >= text.len) return null;

    var dest = trim(text[k + 1 .. m]);
    var title: ?[]const u8 = null;
    if (dest.len >= 2 and dest[dest.len - 1] == '"') {
        if (mem.findLast(u8, dest[0 .. dest.len - 1], " \"")) |q| {
            title = dest[q + 2 .. dest.len - 1];
            dest = trim(dest[0..q]);
        }
    }
    if (dest.len >= 2 and dest[0] == '<' and dest[dest.len - 1] == '>') dest = dest[1 .. dest.len - 1];
    return .{ .label = label, .url = dest, .title = title, .end = m + 1 };
}

const AutoLink = struct { url: []const u8, end: usize };

fn autolink(text: []const u8, i: usize) ?AutoLink {
    const rest = text[i + 1 ..];
    if (!(mem.startsWith(u8, rest, "http://") or mem.startsWith(u8, rest, "https://") or
        mem.startsWith(u8, rest, "mailto:"))) return null;
    var j: usize = 0;
    while (j < rest.len and rest[j] != '>') : (j += 1) {
        if (isWs(rest[j]) or rest[j] == '<') return null;
    }
    if (j >= rest.len) return null;
    return .{ .url = rest[0..j], .end = i + 1 + j + 1 };
}

fn bareUrlEnd(text: []const u8, i: usize) ?usize {
    const rest = text[i..];
    if (!(mem.startsWith(u8, rest, "http://") or mem.startsWith(u8, rest, "https://"))) return null;
    var j = i;
    while (j < text.len and !isWs(text[j]) and text[j] != '<') j += 1;
    // Trim trailing punctuation, and unbalanced closing parens.
    while (j > i) {
        const last = text[j - 1];
        if (mem.findScalar(u8, ".,:;!?*_~'\"", last) != null) {
            j -= 1;
        } else if (last == ')') {
            const opens = mem.count(u8, text[i..j], "(");
            const closes = mem.count(u8, text[i..j], ")");
            if (closes > opens) j -= 1 else break;
        } else break;
    }
    if (j - i <= "https://".len) return null;
    return j;
}

fn inlineHtmlEnd(text: []const u8, i: usize) ?usize {
    if (mem.startsWith(u8, text[i..], "<!--")) {
        const e = mem.findPos(u8, text, i + 4, "-->") orelse return null;
        return e + 3;
    }
    var j = i + 1;
    if (j < text.len and text[j] == '/') j += 1;
    if (j >= text.len or !std.ascii.isAlphabetic(text[j])) return null;
    while (j < text.len and (std.ascii.isAlphanumeric(text[j]) or text[j] == '-')) j += 1;
    if (j < text.len and !(isWs(text[j]) or text[j] == '>' or text[j] == '/')) return null;
    while (j < text.len and text[j] != '>') : (j += 1) {
        const ch = text[j];
        if (ch == '"' or ch == '\'') {
            j = mem.findScalarPos(u8, text, j + 1, ch) orelse return null;
        } else if (ch == '<') return null;
    }
    if (j >= text.len) return null;
    return j + 1;
}

fn entityEnd(text: []const u8, i: usize) ?usize {
    var j = i + 1;
    if (j < text.len and text[j] == '#') {
        j += 1;
        if (j < text.len and (text[j] == 'x' or text[j] == 'X')) j += 1;
    }
    const start = j;
    while (j < text.len and j - start < 32 and std.ascii.isAlphanumeric(text[j])) j += 1;
    if (j == start or j >= text.len or text[j] != ';') return null;
    return j + 1;
}

fn isPunct(c: u8) bool {
    return mem.findScalar(u8, "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~", c) != null;
}

/// True for relative URLs that point at files next to the post.
pub fn isLocalRef(u: []const u8) bool {
    if (u.len == 0 or u[0] == '#' or u[0] == '/' or u[0] == '?') return false;
    for (u) |c| switch (c) {
        ':' => return false, // has a scheme (http:, mailto:, data:, …)
        '/', '?', '#' => return true,
        else => {},
    };
    return true;
}

// ----------------------------------------------------------------------
// Escaping
// ----------------------------------------------------------------------

pub fn escape(w: *Writer, s: []const u8) Writer.Error!void {
    var last: usize = 0;
    for (s, 0..) |c, i| {
        const rep: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            else => continue,
        };
        try w.writeAll(s[last..i]);
        try w.writeAll(rep);
        last = i + 1;
    }
    try w.writeAll(s[last..]);
}

/// Writes a URL for use inside a double-quoted attribute.
pub fn encodeUrl(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| {
        if (c == '&') {
            try w.writeAll("&amp;");
        } else if (c <= ' ' or c >= 0x7f or c == '"' or c == '<' or c == '>' or c == '\\' or
            c == '^' or c == '`' or c == '{' or c == '|' or c == '}')
        {
            try w.print("%{X:0>2}", .{c});
        } else try w.writeByte(c);
    }
}

pub fn percentDecode(a: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out = try a.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                out[n] = b;
                n += 1;
                i += 2;
                continue;
            } else |_| {}
        }
        out[n] = s[i];
        n += 1;
    }
    return out[0..n];
}

/// "2026-12-01 — MAC array works!" → "2026-12-01-mac-array-works"
pub fn slugify(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var dash = true;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            try out.append(a, std.ascii.toLower(c));
            dash = false;
        } else if ((c == ' ' or c == '-' or c == '_' or c == '.' or c == '/') and !dash) {
            try out.append(a, '-');
            dash = true;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') out.items.len -= 1;
    if (out.items.len == 0) return "section";
    return out.items;
}

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

fn expectHtml(src: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const res = try render(arena.allocator(), src, .{});
    try testing.expectEqualStrings(expected, res.html);
}

test "headings get ids and dedupe" {
    try expectHtml("# Hello *World*\n## Results\n## Results ##",
        \\<h1 id="hello-world">Hello <em>World</em></h1>
        \\<h2 id="results">Results</h2>
        \\<h2 id="results-1">Results</h2>
        \\
    );
}

test "paragraphs, emphasis, strong, code, strike" {
    try expectHtml("Some **bold** and *it* and ***both*** and `x < y` and ~~old~~.\nnext line",
        "<p>Some <strong>bold</strong> and <em>it</em> and <strong><em>both</em></strong> and <code>x &lt; y</code> and <del>old</del>.\nnext line</p>\n");
}

test "intraword underscores and lone stars stay literal" {
    try expectHtml("snake_case_name and 2 * 3 * 4", "<p>snake_case_name and 2 * 3 * 4</p>\n");
}

test "nested emphasis inside em" {
    try expectHtml("*a **b** c*", "<p><em>a <strong>b</strong> c</em></p>\n");
}

test "escaping" {
    try expectHtml("a < b && c > d \\*not em\\* &amp; &copy;", "<p>a &lt; b &amp;&amp; c &gt; d *not em* &amp; &copy;</p>\n");
}

test "hard line break" {
    try expectHtml("line one  \nline two", "<p>line one<br>\nline two</p>\n");
}

test "fenced code with language" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const res = try render(arena.allocator(), "```verilog\nassign y = a & b;\n```\n", .{});
    try testing.expectEqualStrings("<pre><code class=\"language-verilog\">assign y = a &amp; b;</code></pre>\n", res.html);
    try testing.expect(res.has_code);
}

test "plain fence does not request highlighting" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const res = try render(arena.allocator(), "~~~\n<raw>\n\n  indented\n~~~", .{});
    try testing.expectEqualStrings("<pre><code class=\"language-plaintext\">&lt;raw&gt;\n\n  indented</code></pre>\n", res.html);
    try testing.expect(!res.has_code);
}

test "inline math protects underscores; dollars stay literal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const res = try render(arena.allocator(), "Let $a_i * b_i$ cost $5 or $10 each.", .{});
    try testing.expectEqualStrings("<p>Let <span class=\"math\">a_i * b_i</span> cost $5 or $10 each.</p>\n", res.html);
    try testing.expect(res.has_math);
}

test "display math block" {
    try expectHtml("$$\ny = \\sigma(Wx + \\sum_d D_d x)\n$$\n\n$$E=mc^2$$",
        \\<div class="math display">y = \sigma(Wx + \sum_d D_d x)</div>
        \\<div class="math display">E=mc^2</div>
        \\
    );
}

test "links, images, refs, and prefixes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const res = try render(arena.allocator(), "See [the *spec*](docs/spec.pdf \"Spec\") and ![scope](scope%20shot.png) and [web](https://x.dev).", .{ .url_prefix = "/posts/a/" });
    try testing.expectEqualStrings(
        "<p>See <a href=\"/posts/a/docs/spec.pdf\" title=\"Spec\">the <em>spec</em></a> and <img src=\"/posts/a/scope%20shot.png\" alt=\"scope\" loading=\"lazy\"> and <a href=\"https://x.dev\">web</a>.</p>\n",
        res.html,
    );
    try testing.expectEqual(@as(usize, 2), res.refs.len);
    try testing.expectEqualStrings("docs/spec.pdf", res.refs[0]);
    try testing.expectEqualStrings("scope shot.png", res.refs[1]);
}

test "image-only paragraph becomes figure; spaces in filenames encoded" {
    try expectHtml("![Block diagram](my diagram.png)",
        "<figure><a href=\"my%20diagram.png\"><img src=\"my%20diagram.png\" alt=\"Block diagram\" loading=\"lazy\"></a><figcaption>Block diagram</figcaption></figure>\n");
    try expectHtml("![a](1.png)\n![](2.png)",
        "<div class=\"figures\">\n<figure><a href=\"1.png\"><img src=\"1.png\" alt=\"a\" loading=\"lazy\"></a><figcaption>a</figcaption></figure>\n<figure><a href=\"2.png\"><img src=\"2.png\" alt=\"\" loading=\"lazy\"></a></figure>\n</div>\n");
}

test "bare and angle autolinks" {
    try expectHtml("Repo: https://github.com/x/y. Or <https://a.b/c>.",
        "<p>Repo: <a href=\"https://github.com/x/y\">https://github.com/x/y</a>. Or <a href=\"https://a.b/c\">https://a.b/c</a>.</p>\n");
}

test "tight nested lists and tasks" {
    try expectHtml(
        \\- one
        \\- two
        \\  - nested
        \\- [x] done
        \\- [ ] todo
        \\
        \\3. three
        \\4. four
    ,
        \\<ul>
        \\<li>one</li>
        \\<li>two
        \\<ul>
        \\<li>nested</li>
        \\</ul></li>
        \\<li class="task"><input type="checkbox" disabled checked> done</li>
        \\<li class="task"><input type="checkbox" disabled> todo</li>
        \\</ul>
        \\<ol start="3">
        \\<li>three</li>
        \\<li>four</li>
        \\</ol>
        \\
    );
}

test "loose list wraps paragraphs" {
    try expectHtml("- a\n\n- b\n  continued",
        "<ul>\n<li><p>a</p></li>\n<li><p>b\ncontinued</p></li>\n</ul>\n");
}

test "table with alignment" {
    try expectHtml(
        \\| Block | LUTs | Fmax |
        \\|:------|-----:|:----:|
        \\| MAC `a|b` | 1,204 | 250 MHz |
        \\| Dendrite | 88 |
    ,
        \\<div class="table-wrap"><table>
        \\<thead>
        \\<tr><th style="text-align:left">Block</th><th style="text-align:right">LUTs</th><th style="text-align:center">Fmax</th></tr>
        \\</thead>
        \\<tbody>
        \\<tr><td style="text-align:left">MAC <code>a|b</code></td><td style="text-align:right">1,204</td><td style="text-align:center">250 MHz</td></tr>
        \\<tr><td style="text-align:left">Dendrite</td><td style="text-align:right">88</td><td style="text-align:center"></td></tr>
        \\</tbody>
        \\</table></div>
        \\
    );
}

test "blockquote, hr, raw html with local src" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const res = try render(arena.allocator(), "> quoted\nlazy\n\n---\n\n<video controls src=\"run.mp4\"></video>", .{ .url_prefix = "e/" });
    try testing.expectEqualStrings("<blockquote>\n<p>quoted\nlazy</p>\n</blockquote>\n<hr>\n<video controls src=\"e/run.mp4\"></video>\n", res.html);
    try testing.expectEqualStrings("run.mp4", res.refs[0]);
}

test "indented code block" {
    try expectHtml("Text:\n\n    ![not](an-image.png)\n      <b>\n\nafter", "<p>Text:</p>\n<pre><code class=\"language-plaintext\">![not](an-image.png)\n  &lt;b&gt;</code></pre>\n<p>after</p>\n");
}

test "refs are deduplicated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const res = try render(arena.allocator(), "![x](a.png)\n\n[again](./a.png)", .{});
    try testing.expectEqual(@as(usize, 1), res.refs.len);
}

test "time tags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var zs: localtime.Zones = .{ .a = arena.allocator(), .io = null, .default = "EST5EDT,M3.2.0,M11.1.0" };
    const res = try render(arena.allocator(), "Posted {{time='12/1/26 12:41AM'}}, fixed {{time=\"12/2/26 9:15 PM PST\"}}. Bad: {{time='soon'}} and `{{time='12/1/26 1:00'}}`", .{ .zones = &zs });
    try testing.expectEqualStrings(
        "<p>Posted <time class=\"localtime\" datetime=\"2026-12-01T05:41:00Z\">Dec 1, 2026, 12:41 AM EST</time>, fixed <time class=\"localtime\" datetime=\"2026-12-03T05:15:00Z\">Dec 2, 2026, 9:15 PM PST</time>. Bad: {{time='soon'}} and <code>{{time='12/1/26 1:00'}}</code></p>\n",
        res.html,
    );
    try testing.expect(res.has_time);
    try testing.expectEqual(@as(usize, 1), res.errors.len);
}

test "inline html passes through" {
    try expectHtml("press <kbd>Ctrl</kbd> now", "<p>press <kbd>Ctrl</kbd> now</p>\n");
}

test "slugify" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("2026-12-01-mac-array-works", try slugify(arena.allocator(), "2026-12-01 — MAC array works!"));
}

test "isLocalRef" {
    try testing.expect(isLocalRef("img.png"));
    try testing.expect(isLocalRef("../x/y.png"));
    try testing.expect(!isLocalRef("https://a.b"));
    try testing.expect(!isLocalRef("mailto:a@b"));
    try testing.expect(!isLocalRef("/about/"));
    try testing.expect(!isLocalRef("#sec"));
}
