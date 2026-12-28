//! Writes events as HTML, in the exact form the CommonMark and GFM specs
//! print their examples in.
//!
//! It takes events from anywhere: a `Parser`, a `Document`, or your own code
//! that dropped or rewrote some on the way. It allocates nothing.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const Error = Io.Writer.Error;
const mem = std.mem;
const testing = std.testing;

const Event = @import("Event.zig");
const Element = Event.Element;

const HtmlWriter = @This();

out: *Io.Writer,
options: Options,
/// Whether the last byte written ended a line. Blocks start on their own.
line: enum { started, ended },
/// How many images are open. Inside one, only text counts: it is the `alt`
/// attribute, which holds no markup.
image_depth: u32,

/// What to do with the two things that make Markdown unsafe to serve. There
/// is no default, because only the caller knows who wrote the source.
pub const Options = struct {
    raw_html: RawHtml,
    urls: Urls,

    /// Everything the source says. This is the output the specs print, and it
    /// runs any script the author wrote.
    pub const trusted: Options = .{ .raw_html = .verbatim, .urls = .any };
    /// No raw HTML, and no URL that can run a script.
    pub const untrusted: Options = .{ .raw_html = .omit, .urls = .known_schemes };
};

pub const RawHtml = enum {
    verbatim,
    /// GFM's tag filter: `<` becomes `&lt;` in front of the nine tags that
    /// change how a browser reads what follows, such as `<script>` and
    /// `<title>`. Event handler attributes pass, so this is not a sanitizer.
    filter,
    /// A comment in place of each block or tag.
    omit,
};

pub const Urls = enum {
    any,
    /// A relative URL, or one whose scheme GFM's autolinks produce: `http`,
    /// `https`, `ftp`, `mailto`, and `xmpp`. Any other destination is written
    /// empty.
    known_schemes,
};

pub fn init(out: *Io.Writer, options: Options) HtmlWriter {
    return .{ .out = out, .options = options, .line = .ended, .image_depth = 0 };
}

/// Writes the markup for one event.
pub fn write(self: *HtmlWriter, event: Event) Error!void {
    if (self.image_depth > 0) return self.description(event.data);
    switch (event.data) {
        .enter => |element| try self.enter(element),
        .exit => |element| try self.exit(element),
        .text, .math => |bytes| try self.text(bytes),
        .html => |bytes| switch (self.options.raw_html) {
            .verbatim => try self.put(bytes),
            .filter => try self.filtered(bytes),
            .omit => {},
        },
        .soft_break => try self.put("\n"),
        .hard_break => try self.put("<br />\n"),
        .thematic_break => {
            try self.freshLine();
            try self.put("<hr />\n");
        },
    }
}

fn enter(self: *HtmlWriter, element: Element) Error!void {
    if (isBlock(element)) try self.freshLine();
    switch (element) {
        .block_quote => try self.put("<blockquote>\n"),
        .list => |list| switch (list.kind) {
            .bullet => try self.put("<ul>\n"),
            .ordered => |start| if (start == 1) {
                try self.put("<ol>\n");
            } else {
                try self.out.print("<ol start=\"{d}\">\n", .{start});
                self.line = .ended;
            },
        },
        .list_item => |item| {
            try self.put("<li>");
            if (item.task) |task| try self.put(switch (task.state) {
                .open => "<input disabled=\"\" type=\"checkbox\"> ",
                .done => "<input checked=\"\" disabled=\"\" type=\"checkbox\"> ",
            });
        },
        .paragraph => |spacing| if (spacing == .loose) {
            try self.freshLine();
            try self.put("<p>");
        },
        .heading => |heading| try self.put(switch (heading.level) {
            inline 1...6 => |level| std.fmt.comptimePrint("<h{d}>", .{level}),
            else => unreachable,
        }),
        .code_block => |block| if (block.language()) |language| {
            try self.put("<pre><code class=\"language-");
            try self.text(language);
            try self.put("\">");
        } else {
            try self.put("<pre><code>");
        },
        .html_block, .html_inline => if (self.options.raw_html == .omit) {
            try self.put("<!-- raw HTML omitted -->");
        },
        .table => try self.put("<table>\n"),
        .table_head => try self.put("<thead>\n"),
        .table_body => try self.put("<tbody>\n"),
        .table_row => try self.put("<tr>\n"),
        .table_cell => |cell| try self.enterCell(cell),
        .emphasis => try self.put("<em>"),
        .strong => try self.put("<strong>"),
        .strikethrough => try self.put("<del>"),
        .code_span => try self.put("<code>"),
        .inline_math => try self.put("<span class=\"math inline\">\\("),
        .display_math => try self.put("<span class=\"math display\">\\["),
        .link => |link| {
            try self.put("<a href=\"");
            try self.url(link.destination);
            try self.title(link);
            try self.put("\">");
        },
        .image => |image| {
            try self.put("<img src=\"");
            try self.url(image.destination);
            try self.put("\" alt=\"");
            self.image_depth = 1;
        },
        // Footnote layout needs the whole document, so the writer leaves
        // definitions in place and marks references with their source form.
        .footnote_definition => {},
        .footnote_reference => |note| {
            try self.put("[^");
            try self.text(note.label);
            try self.put("]");
        },
    }
}

fn enterCell(self: *HtmlWriter, cell: Event.TableCell) Error!void {
    try self.put(switch (cell.kind) {
        .header => "<th",
        .data => "<td",
    });
    try self.put(switch (cell.alignment) {
        .none => ">",
        .left => " align=\"left\">",
        .center => " align=\"center\">",
        .right => " align=\"right\">",
    });
}

fn exit(self: *HtmlWriter, element: Element) Error!void {
    switch (element) {
        .block_quote => {
            try self.freshLine();
            try self.put("</blockquote>\n");
        },
        .list => |list| try self.put(switch (list.kind) {
            .bullet => "</ul>\n",
            .ordered => "</ol>\n",
        }),
        .list_item => try self.put("</li>\n"),
        .paragraph => |spacing| if (spacing == .loose) try self.put("</p>\n"),
        .heading => |heading| try self.put(switch (heading.level) {
            inline 1...6 => |level| std.fmt.comptimePrint("</h{d}>\n", .{level}),
            else => unreachable,
        }),
        .code_block => try self.put("</code></pre>\n"),
        .html_block => try self.freshLine(),
        .html_inline => {},
        .table => try self.put("</table>\n"),
        .table_head => try self.put("</thead>\n"),
        .table_body => try self.put("</tbody>\n"),
        .table_row => try self.put("</tr>\n"),
        .table_cell => |cell| try self.put(switch (cell.kind) {
            .header => "</th>\n",
            .data => "</td>\n",
        }),
        .emphasis => try self.put("</em>"),
        .strong => try self.put("</strong>"),
        .strikethrough => try self.put("</del>"),
        .code_span => try self.put("</code>"),
        .inline_math => try self.put("\\)</span>"),
        .display_math => try self.put("\\]</span>"),
        .link => try self.put("</a>"),
        // `description` closes the image it opened.
        .image => unreachable,
        .footnote_definition, .footnote_reference => {},
    }
}

/// An event inside an image. The spec's `alt` is the plain text of the
/// description, and a nested image contributes its own.
fn description(self: *HtmlWriter, data: Event.Data) Error!void {
    switch (data) {
        .enter => |element| switch (element) {
            .image => self.image_depth += 1,
            .footnote_reference => |note| {
                try self.put("[^");
                try self.text(note.label);
                try self.put("]");
            },
            else => {},
        },
        .exit => |element| switch (element) {
            .image => {
                self.image_depth -= 1;
                if (self.image_depth > 0) return;
                try self.title(element.image);
                try self.put("\" />");
            },
            else => {},
        },
        .text, .html, .math => |bytes| try self.text(bytes),
        .soft_break, .hard_break => try self.put(" "),
        .thematic_break => {},
    }
}

/// Closes the attribute before it, and leaves its own open.
fn title(self: *HtmlWriter, link: Event.Link) Error!void {
    const bytes = link.title orelse return;
    if (bytes.len == 0) return;
    try self.put("\" title=\"");
    try self.text(bytes);
}

fn url(self: *HtmlWriter, destination: []const u8) Error!void {
    switch (self.options.urls) {
        .any => {},
        .known_schemes => if (!hasKnownScheme(destination)) return,
    }
    if (destination.len == 0) return;
    try writeUrl(self.out, destination);
    self.line = .started;
}

fn text(self: *HtmlWriter, bytes: []const u8) Error!void {
    if (bytes.len == 0) return;
    try writeText(self.out, bytes);
    self.line = if (bytes[bytes.len - 1] == '\n') .ended else .started;
}

fn put(self: *HtmlWriter, bytes: []const u8) Error!void {
    if (bytes.len == 0) return;
    try self.out.writeAll(bytes);
    self.line = if (bytes[bytes.len - 1] == '\n') .ended else .started;
}

fn freshLine(self: *HtmlWriter) Error!void {
    if (self.line == .started) try self.put("\n");
}

fn filtered(self: *HtmlWriter, bytes: []const u8) Error!void {
    var rest = bytes;
    while (mem.findScalar(u8, rest, '<')) |at| {
        try self.put(rest[0..at]);
        try self.put(if (isFilteredTag(rest[at + 1 ..])) "&lt;" else "<");
        rest = rest[at + 1 ..];
    }
    try self.put(rest);
}

/// Whether `tag`, the bytes after a `<`, opens or closes a tag GFM filters.
fn isFilteredTag(tag: []const u8) bool {
    const names = [_][]const u8{
        "title",   "textarea", "style",  "xmp",       "iframe",
        "noembed", "noframes", "script", "plaintext",
    };
    const name = if (mem.startsWith(u8, tag, "/")) tag[1..] else tag;
    for (names) |filtered_name| {
        if (!ascii.startsWithIgnoreCase(name, filtered_name)) continue;
        const rest = name[filtered_name.len..];
        // A piece of raw HTML can end where its line does.
        if (rest.len == 0) return true;
        return ascii.isWhitespace(rest[0]) or rest[0] == '>' or mem.startsWith(u8, rest, "/>");
    }
    return false;
}

/// A paragraph is left out: in a tight list it has no markup of its own.
fn isBlock(element: Element) bool {
    return switch (element) {
        .block_quote,
        .list,
        .list_item,
        .heading,
        .code_block,
        .html_block,
        .table,
        .table_head,
        .table_body,
        .table_row,
        .table_cell,
        .footnote_definition,
        => true,
        .paragraph,
        .emphasis,
        .strong,
        .strikethrough,
        .code_span,
        .html_inline,
        .inline_math,
        .display_math,
        .link,
        .image,
        .footnote_reference,
        => false,
    };
}

/// Whether a browser reads `destination` as relative, or as one of the
/// schemes in `Urls.known_schemes`. `writeUrl` percent-encodes the control
/// characters a browser would skip, so they cannot hide a scheme from this.
fn hasKnownScheme(destination: []const u8) bool {
    const end = mem.findAny(u8, destination, ":/?#") orelse return true;
    if (destination[end] != ':') return true;
    const known = [_][]const u8{ "http", "https", "ftp", "mailto", "xmpp" };
    for (known) |scheme| {
        if (ascii.eqlIgnoreCase(destination[0..end], scheme)) return true;
    }
    return false;
}

/// Writes `bytes` as character data or a quoted attribute value.
pub fn writeText(out: *Io.Writer, bytes: []const u8) Error!void {
    var rest = bytes;
    while (mem.findAny(u8, rest, "&<>\"")) |at| {
        try out.writeAll(rest[0..at]);
        try out.writeAll(switch (rest[at]) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            else => unreachable,
        });
        rest = rest[at + 1 ..];
    }
    try out.writeAll(rest);
}

/// Writes `bytes` as a URL in a quoted attribute value: percent-encoded where
/// a URL cannot hold the byte, and then escaped. A `%` is taken to be an
/// encoding that is already there.
pub fn writeUrl(out: *Io.Writer, bytes: []const u8) Error!void {
    var start: usize = 0;
    for (bytes, 0..) |byte, i| {
        const escape = switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9' => continue,
            '-', '_', '.', '+', '!', '*', '(', ')', ',', '%', '#', '@' => continue,
            '?', '=', ';', ':', '/', '$', '~' => continue,
            '&' => "&amp;",
            '\'' => "&#x27;",
            else => "",
        };
        try out.writeAll(bytes[start..i]);
        if (escape.len > 0) try out.writeAll(escape) else try out.print("%{X:0>2}", .{byte});
        start = i + 1;
    }
    try out.writeAll(bytes[start..]);
}

fn expectHtml(options: Options, events: []const Event.Data, want: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);
    var html: HtmlWriter = .init(&out, options);
    for (events) |data| try html.write(.{ .span = .init(0, 0), .data = data });
    try testing.expectEqualStrings(want, out.buffered());
}

test "a tight item drops its paragraph tags and keeps blocks on their own lines" {
    const list: Element = .{ .list = .{ .kind = .{ .ordered = 3 }, .spacing = .tight } };
    const item: Element = .{ .list_item = .{ .task = null } };
    try expectHtml(.trusted, &.{
        .{ .enter = list },
        .{ .enter = item },
        .{ .enter = .{ .paragraph = .tight } },
        .{ .text = "a" },
        .{ .exit = .{ .paragraph = .tight } },
        .{ .enter = .block_quote },
        .{ .enter = .{ .paragraph = .loose } },
        .{ .text = "b" },
        .{ .exit = .{ .paragraph = .loose } },
        .{ .exit = .block_quote },
        .{ .exit = item },
        .{ .exit = list },
    }, "<ol start=\"3\">\n<li>a\n<blockquote>\n<p>b</p>\n</blockquote>\n</li>\n</ol>\n");
}

test "an image description is text, however deep the markup in it" {
    const outer: Element = .{ .image = .{ .destination = "/a b", .title = "t\"" } };
    const inner: Element = .{ .image = .{ .destination = "/x", .title = "unused" } };
    try expectHtml(.trusted, &.{
        .{ .enter = outer },
        .{ .enter = .emphasis },
        .{ .text = "a&" },
        .{ .exit = .emphasis },
        .soft_break,
        .{ .enter = inner },
        .{ .text = "b" },
        .{ .exit = inner },
        .{ .exit = outer },
        .{ .text = "c" },
    }, "<img src=\"/a%20b\" alt=\"a&amp; b\" title=\"t&quot;\" />c");
}

test "raw HTML is written, filtered, or omitted" {
    const events = [_]Event.Data{
        .{ .enter = .html_block },
        .{ .html = "<XMP> </title><titles> <script" },
        .{ .html = "\n" },
        .{ .exit = .html_block },
        .{ .enter = .html_inline },
        .{ .html = "<b>" },
        .{ .exit = .html_inline },
    };
    try expectHtml(.trusted, &events, "<XMP> </title><titles> <script\n<b>");
    try expectHtml(
        .{ .raw_html = .filter, .urls = .any },
        &events,
        "&lt;XMP> &lt;/title><titles> &lt;script\n<b>",
    );
    try expectHtml(
        .untrusted,
        &events,
        "<!-- raw HTML omitted -->\n<!-- raw HTML omitted -->",
    );
}

test "an untrusted URL keeps its destination only for a known scheme" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "https://a.example/?b=1&c", "https://a.example/?b=1&amp;c" },
        .{ "MAILTO:a@b.example", "MAILTO:a@b.example" },
        .{ "../a:b", "../a:b" },
        .{ "#a:b", "#a:b" },
        .{ "a", "a" },
        .{ "javascript:alert(1)", "" },
        .{ "JavaScript:alert(1)", "" },
        .{ "\x01javascript:alert(1)", "" },
        .{ "java\nscript:alert(1)", "" },
        .{ "data:text/html,x", "" },
        .{ ":", "" },
    };
    for (cases) |case| {
        const destination, const want = case;
        var buffer: [128]u8 = undefined;
        const link: Element = .{ .link = .{ .destination = destination, .title = null } };
        const html = try mem.print(&buffer, "<a href=\"{s}\"></a>", .{want});
        try expectHtml(.untrusted, &.{ .{ .enter = link }, .{ .exit = link } }, html);
    }
}
