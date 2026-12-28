//! Replays the event-stream properties on a corpus under `just test`, and
//! mutates the same input space under `just fuzz`.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

const markdown = @import("markdown");
const testingx = @import("testingx");

test "document properties hold on the seed corpus" {
    try testingx.fuzzBytes({}, 2048, check, .{ .corpus = &.{
        "",
        "a",
        "# A *b* **c** ~~d~~ `e` [f](g \"h\") ![i](j)",
        "> - one\n> - two\n>\n> para\n\n1. x\n2. y\n",
        "***\n---\n___\n\n    code\n\n```zig\nfn f() void {}\n```\n",
        "| a | b |\n| :- | -: |\n| 1 |\n| 2 | 3 | 4 |\n| only |\n",
        "www.example.com http://a.b/c?d=e https://x.y/(z) foo@bar.baz mailto:a@b.c xmpp:a@b.c/r",
        "foo <b>bar</b> <!-- c --> <script>x</script> <?p?> <!D [ ]>",
        "&amp; &#35; &#x23; &#0; &copy; &ngE; &MadeUp; &nbsp",
        "\\*not em\\* \\<tag\\> \\\\ \\",
        "[a]: /url \"title\"\n[b]: <a b>\n[c]: /u 't'\n\n[a] [B] [c][] ![a]\n",
        "- [ ] open\n- [x] done\n- [X] done\n- [] no\n",
        "a\tb\t\tc\n\n\tcode\tblock\n",
        "line  \nbreak\\\nnext\r\nwin\rline",
        "\x00abc\x00",
        "\xef\xbb\xbf# bom heading",
        "\xff\xfe invalid \xc3 utf8 \xed\xa0\x80",
        "~~strike~~ ~one~ ~~~no~~~ ~unclosed\n",
        "a | b\n- | -\nc | d\n",
        &deep_quotes,
        &nested_brackets,
        &nested_emphasis,
        "[x](<a b>(c)) [y](url \"ti(tle)\") [z](<>)",
        "x a_b@c.example y",
        "x a.b@c.example y a_b@c a+b@c.d mailto:a_b@c.d xmpp:a_b@c.d/r",
        "x [t](u \"a(b\") y [t](u 'a(b') z [t](u (a(b))",
        "<a x y> <a x=1 y> <a =1> </a x> <http://a.b c>",
        "&#1234567; &#12345678; &#x10FFFF; &#x110000; &#xFFFFFF; &#;",
        "[a\u{00A0}b]\n\n[a b]: /u\n",
        "\u{FEFF}# bom\n\u{FEFF}next",
        "- [ ] #\n- [x] ~~~\n- [ ] <!-- c -->\n",
        "[a b]: /u\nx | y\n:- | -:\n",
        "o@.o@ o@.o a@b.example a_b@c.d a@b..c http:// http://a http://&#9;foo",
        "|\\\\a@.c &gE;b@.e a\\_b@c.d a&amp;b@c.d a\\b@c.d",
        "a|b\n-|-\n~\n<!-----> <!-- foo---> <!--> <!--->",
        "**foo*\n***foo***\n*foo***\n",
        ">  <div>\n| a | b |\n|---|:-:|\n| 1 |\n```zig\nx\n```\n",
        "&amp;x\\*y\n",
        "line one\nline two\n\nnext\n",
        "a\r\n\r\nb",
        "a\rb\r\r c",
        "a\nb|c\n-|-\n",
        "|\na||\n:-|-",
        "a|b\r\n-:|\r\nc|d\r\n",
        "http://_ a@-b.c",
        "setext\n===\n\nsetext\n---\n",
        "# h1\n## h2\n### h3\n#### h4\n##### h5\n###### h6\n",
        "- a\n+ b\n* c\n1. d\n2) e\n",
        "    indented\n\n    code\n",
        "[foo]: <a b>(c) 'title'\n[bar]:\n /url\n (title)\n\n[foo] [bar][] [x][foo] ![foo]\n",
        "<http://a.b> <a@b.c> <mailto:a@b.c> <xmpp:a@b.c/r>\n",
        "![alt *em* `code` **b**](img \"title\")\n",
        "\u{03b1}_\u{03b2}_\u{03b3} *\u{00a3}* _\u{20ac}_\n",
        "[\u{1e9e}]\n\n[SS]: /u\n",
        "```inf&amp;o\\`\ncode\x00\n```\n",
        "<!DOCTYPE html>\n<?pi?>\n<![CDATA[x]]>\n<textarea>\ntext\n</textarea>\n",
        "a | b\n--- | :-:\n`x\\|y` | [a]\n\n[a]: /u\n",
        "&[]()&copy;\n&**b**&copy;\n&<g>&copy;\n",
        "http://a_ http://a.b_ www.a.b_ http://a__ http://a_b\n",
        "d~_c_\n**>d~*a** \n",
        "-mailto:@b.c\n",
        "- ***\n\n  foo\n",
        "www.\" www.&\n",
        "[a]: u\n---\n[a]: u\n-\n",
        "b|\t\n--|-\n",
        "本|| \n-:|-|\n",
        ";|2\n-:|\n|\n",
        "a  \t\nb\na\t  \nb\nfoo\n-\t\n",
        "+ [X]\t\n\n+ \n",
        "Let $x$ and $y$ be integers such that\n$$x=y + 2$$",
        "This is not math: 2000$.\nAnd neither is this $ 4 $.\nOr this $4\n$.",
        "$$a\n\\text{Hello $x^2$}\n$$",
        "$1$2$3\n\n$1$2$3$\n\n$1{$2$}3$",
        "$a%$ ignored\n+b$\n\n$a%$\n\n$$a%$$ ignored\n+b$$\n\n$$a%$$",
        "$b<a>c$ $\\text{\\$}$ $a\\\\%$\nb$ $a\\%{b$c$}$",
        "$$a $ b$$ $$$$ $$x$ $x$$x$ $a$$b$ $\\$ $\\\\$",
        "refs: [^a] [^A] [^b] [^c] [^nope] [^a b] ![^a] [a[^b]](url)\n\n" ++
            "[^a]: first\n[^A]: duplicate\n\n" ++
            "para\n[^b]: one\ntwo\n\n[^c]: /url \"title\"\n\n[^a b]: link ref\n",
        "> [^q]: quote def\n>\n> [^q] body\n\n- [^l]: list def\n  more\n\n[^l] [^q]\n",
        "[^x]:\n        code\n\n    para\n\n[^x]\n",
        "[^unused]: unused\n\n[^bad\n\n\\[^a]\n\n[^a]: def\n",
        "$$\n\\text{Hello $x^2$}\n$$\n$\\text{Hello $x$ there!}$\n",
        "a@b.c \x00 xmpp:a@b.c/r",
        "a@b.c &amp; xmpp:a@b.c/r",
        "a@b.c &amp; b@c.d",
    } });
}

fn repeated(comptime unit: []const u8, comptime times: usize) [unit.len * times]u8 {
    var buffer: [unit.len * times]u8 = undefined;
    for (0..times) |i| {
        @memcpy(buffer[i * unit.len ..][0..unit.len], unit);
    }
    return buffer;
}

const deep_quotes = repeated("> > > deep\n\n", 20);
const nested_brackets = blk: {
    const open = repeated("[", 40);
    const close = repeated("]", 40);
    var buffer: [open.len + 1 + close.len]u8 = undefined;
    @memcpy(buffer[0..open.len], &open);
    buffer[open.len] = 'x';
    @memcpy(buffer[open.len + 1 ..], &close);
    break :blk buffer;
};
const nested_emphasis = blk: {
    const open = repeated("*a **b ", 20);
    const close = repeated(" b** a*", 20);
    var buffer: [open.len + 1 + close.len]u8 = undefined;
    @memcpy(buffer[0..open.len], &open);
    buffer[open.len] = 'c';
    @memcpy(buffer[open.len + 1 ..], &close);
    break :blk buffer;
};

/// One arena reused across inputs: the reset is a bump-pointer rewind and the
/// 1M-run fuzz loop cannot afford per-input heap setup. Leak checking lives in
/// the other suites.
var fuzz_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

fn check(_: void, source: []const u8) !void {
    errdefer std.debug.print("fuzz input: {f}\n", .{std.zig.fmtString(source)});
    _ = fuzz_arena.reset(.retain_capacity);
    const gpa = fuzz_arena.allocator();
    const options: markdown.Parser.Options = .{ .extensions = .full };

    var first: markdown.Parser = try .init(gpa, source, options);
    defer first.deinit();
    var second: markdown.Parser = try .init(gpa, source, options);
    defer second.deinit();

    var events: std.ArrayList(markdown.Event) = .empty;
    try checkStream(gpa, gpa, source, &first, &second, &events);

    // The document tree, when read back, gives the same event stream as the
    // parser did.
    var document: markdown.Document = try .init(gpa, source, options);
    defer document.deinit();
    var from_tree = document.events(.root);
    for (events.items) |stored| {
        const current = from_tree.next() orelse return error.TreeTooShort;
        if (!stored.eql(current)) return error.DocumentDiffersFromParser;
    }
    if (from_tree.next() != null) return error.TreeTooLong;

    // The untrusted writer never emits raw HTML and never keeps a scheme
    // outside its fixed allowlist. Drive it from the document events; the
    // conformance suites cover renderHtml itself on every example.
    var untrusted: Io.Writer.Allocating = .init(gpa);
    defer untrusted.deinit();
    var untrusted_writer: markdown.HtmlWriter = .init(&untrusted.writer, .untrusted);
    var untrusted_events = document.events(.root);
    while (untrusted_events.next()) |event| try untrusted_writer.write(event);
    try checkUntrustedHtml(untrusted.written());
    if (mem.findScalar(u8, untrusted.written(), 0) != null) {
        return error.NulInHtml;
    }
}

const untrusted_tags = [_][]const u8{
    "a",   "blockquote", "br",     "code",  "del",   "em",    "h1", "h2",    "h3",
    "h4",  "h5",         "h6",     "hr",    "img",   "input", "li", "ol",    "p",
    "pre", "span",       "strong", "table", "tbody", "td",    "th", "thead", "tr",
    "ul",
};

fn isUntrustedTag(name: []const u8) bool {
    for (untrusted_tags) |tag| {
        if (mem.eql(u8, tag, name)) return true;
    }
    return false;
}

fn isAllowedUrl(value: []const u8) bool {
    const end = mem.findAny(u8, value, ":/?#") orelse return true;
    if (value[end] != ':') return true;
    const schemes = [_][]const u8{ "http", "https", "ftp", "mailto", "xmpp" };
    for (schemes) |scheme| {
        if (std.ascii.eqlIgnoreCase(value[0..end], scheme)) return true;
    }
    return false;
}

/// Every `<` in `.untrusted` output must open or close one of the writer's
/// fixed tags, or be the raw-HTML-omitted comment. Every href and src must be
/// empty, relative, or a known scheme.
fn checkUntrustedHtml(html: []const u8) !void {
    const omitted = "<!-- raw HTML omitted -->";
    var i: usize = 0;
    while (mem.findScalarPos(u8, html, i, '<')) |at| {
        i = at;
        if (mem.startsWith(u8, html[i..], omitted)) {
            i += omitted.len;
            continue;
        }
        i += 1;
        const closing = i < html.len and html[i] == '/';
        if (closing) i += 1;
        const name_start = i;
        while (i < html.len and std.ascii.isAlphanumeric(html[i])) i += 1;
        if (!isUntrustedTag(html[name_start..i])) return error.UnexpectedTag;
        if (closing) {
            if (i >= html.len or html[i] != '>') return error.BadTag;
            i += 1;
            continue;
        }
        while (true) {
            while (i < html.len and html[i] == ' ') i += 1;
            if (i >= html.len) return error.BadTag;
            if (html[i] == '>') {
                i += 1;
                break;
            }
            if (html[i] == '/' and i + 1 < html.len and html[i + 1] == '>') {
                i += 2;
                break;
            }
            const attr_start = i;
            while (i < html.len and html[i] != '=' and html[i] != ' ' and
                html[i] != '>' and html[i] != '/') i += 1;
            const attr_name = html[attr_start..i];
            if (attr_name.len == 0) return error.BadAttribute;
            if (i >= html.len or html[i] != '=') return error.BadAttribute;
            i += 1;
            if (i >= html.len or (html[i] != '"' and html[i] != '\'')) {
                return error.BadAttribute;
            }
            const quote = html[i];
            i += 1;
            const value_start = i;
            while (i < html.len and html[i] != quote) i += 1;
            if (i >= html.len) return error.BadAttribute;
            const value = html[value_start..i];
            i += 1;
            if (mem.eql(u8, attr_name, "href") or mem.eql(u8, attr_name, "src")) {
                if (!isAllowedUrl(value)) return error.UnknownScheme;
            }
        }
    }
}

test "untrusted HTML checks reject unsafe writer options" {
    const gpa = testing.allocator;
    const source = "<script>alert(1)</script>\n[x](javascript:alert(1))\n";

    var verbatim: Io.Writer.Allocating = .init(gpa);
    defer verbatim.deinit();
    try markdown.renderHtml(gpa, source, &verbatim.writer, .{}, .{
        .raw_html = .verbatim,
        .urls = .known_schemes,
    });
    try testing.expectError(error.UnexpectedTag, checkUntrustedHtml(verbatim.written()));

    var any_url: Io.Writer.Allocating = .init(gpa);
    defer any_url.deinit();
    try markdown.renderHtml(gpa, source, &any_url.writer, .{}, .{
        .raw_html = .omit,
        .urls = .any,
    });
    try testing.expectError(error.UnknownScheme, checkUntrustedHtml(any_url.written()));

    var safe: Io.Writer.Allocating = .init(gpa);
    defer safe.deinit();
    try markdown.renderHtml(gpa, source, &safe.writer, .{}, .untrusted);
    try checkUntrustedHtml(safe.written());
}

const Frame = struct {
    enter: markdown.Event,
    element: markdown.Event.Element,
    /// The smallest start offset the next child may have.
    last_end: u32,
    /// Whether a math element has already emitted its single `.math` event.
    math_seen: bool = false,
};

const TableState = struct {
    alignments: []const markdown.Event.Alignment,
    in_row: bool = false,
    row_cells: u32 = 0,
    in_head: bool = false,
    in_body: bool = false,
    head_rows: u32 = 0,
    body_rows: u32 = 0,
    cells: u32 = 0,
};

/// Checks every stream invariant while stepping `first` against `second`, and
/// appends the first parser's events for the caller.
fn cloneElement(arena: mem.Allocator, element: markdown.Event.Element) !markdown.Event.Element {
    return switch (element) {
        .code_block => |block| switch (block) {
            .indented => .{ .code_block = .indented },
            .fenced => |info| .{ .code_block = .{ .fenced = try arena.dupe(u8, info) } },
        },
        .table => |table| .{ .table = .{
            .alignments = try arena.dupe(markdown.Event.Alignment, table.alignments),
        } },
        .link => |link| .{ .link = .{
            .destination = try arena.dupe(u8, link.destination),
            .title = if (link.title) |title| try arena.dupe(u8, title) else null,
        } },
        .image => |image| .{ .image = .{
            .destination = try arena.dupe(u8, image.destination),
            .title = if (image.title) |title| try arena.dupe(u8, title) else null,
        } },
        .footnote_definition => |note| .{ .footnote_definition = .{
            .label = try arena.dupe(u8, note.label),
        } },
        .footnote_reference => |note| .{ .footnote_reference = .{
            .label = try arena.dupe(u8, note.label),
        } },
        inline else => |payload, tag| @unionInit(markdown.Event.Element, @tagName(tag), payload),
    };
}

/// Deep-copies an event so later comparisons detect slices the parser has
/// overwritten.
fn cloneEvent(arena: mem.Allocator, event: markdown.Event) !markdown.Event {
    const data: markdown.Event.Data = switch (event.data) {
        .enter => |element| .{ .enter = try cloneElement(arena, element) },
        .exit => |element| .{ .exit = try cloneElement(arena, element) },
        .text => |bytes| .{ .text = try arena.dupe(u8, bytes) },
        .html => |bytes| .{ .html = try arena.dupe(u8, bytes) },
        .math => |bytes| .{ .math = try arena.dupe(u8, bytes) },
        .soft_break => .soft_break,
        .hard_break => .hard_break,
        .thematic_break => .thematic_break,
    };
    return .{ .span = event.span, .data = data };
}

fn checkStream(
    gpa: mem.Allocator,
    clone_arena: mem.Allocator,
    source: []const u8,
    first: *markdown.Parser,
    second: *markdown.Parser,
    events: *std.ArrayList(markdown.Event),
) !void {
    var frames: std.ArrayList(Frame) = .empty;
    defer frames.deinit(gpa);
    var root_last_end: u32 = 0;
    var table: ?TableState = null;
    const source_len: u32 = @intCast(source.len);

    while (true) {
        const a = try first.next();
        const b = try second.next();
        if ((a == null) != (b == null)) return error.NondeterministicStreamLength;
        if (a == null) break;
        const event = a.?;
        const twin = b.?;
        if (!event.eql(twin)) return error.NondeterministicEvent;
        try events.append(gpa, try cloneEvent(clone_arena, event));

        if (event.span.start > event.span.end) return error.InvertedSpan;
        if (event.span.end > source_len) return error.SpanPastSource;

        // Containment in the open parent.
        if (frames.items.len > 0) {
            const parent = frames.items[frames.items.len - 1].enter.span;
            if (event.span.start < parent.start) return error.ChildBeforeParent;
            if (event.span.end > parent.end) return error.ChildPastParent;
        } else if (event.span.start < root_last_end) {
            return error.OverlappingSiblings;
        }

        // Only the events an element allows inside it.
        if (frames.items.len > 0) {
            const parent_frame = &frames.items[frames.items.len - 1];
            switch (parent_frame.element) {
                .code_span => switch (event.data) {
                    .text => {},
                    .exit => |element| {
                        if (std.meta.activeTag(element) != .code_span) {
                            return error.NestedInCodeSpan;
                        }
                    },
                    else => return error.NonTextInCodeSpan,
                },
                .html_inline, .html_block => switch (event.data) {
                    .html => {},
                    .exit => |element| {
                        const tag = std.meta.activeTag(element);
                        if (tag != .html_inline and tag != .html_block) return error.NestedInHtml;
                    },
                    else => return error.NonHtmlInHtml,
                },
                .inline_math, .display_math => switch (event.data) {
                    .math => |bytes| {
                        if (parent_frame.math_seen) return error.MultipleMathContent;
                        if (bytes.len == 0) return error.EmptyMath;
                        parent_frame.math_seen = true;
                    },
                    .exit => |element| {
                        const tag = std.meta.activeTag(element);
                        if (tag != .inline_math and tag != .display_math) {
                            return error.NestedInMath;
                        }
                        if (!parent_frame.math_seen) return error.MissingMathContent;
                    },
                    else => return error.NonMathInMath,
                },
                .footnote_reference => switch (event.data) {
                    .exit => |element| {
                        if (std.meta.activeTag(element) != .footnote_reference) {
                            return error.NestedInFootnoteReference;
                        }
                    },
                    else => return error.ContentInFootnoteReference,
                },
                .footnote_definition => switch (event.data) {
                    .enter => |element| if (!isBlockElement(element)) {
                        return error.InlineInFootnoteDefinition;
                    },
                    .thematic_break => {},
                    .exit => |element| {
                        if (std.meta.activeTag(element) != .footnote_definition) {
                            return error.NestedInFootnoteDefinition;
                        }
                    },
                    else => return error.InlineInFootnoteDefinition,
                },
                else => {},
            }
        }

        // No zero-length span may carry content, except a synthesized newline
        // at EOF for a code or HTML block with no final line ending.
        switch (event.data) {
            .text, .html, .math => |bytes| if (bytes.len > 0 and event.span.len() == 0) {
                const eof_newline = bytes.len == 1 and bytes[0] == '\n' and
                    event.span.start == source_len and event.span.end == source_len;
                if (!eof_newline) {
                    std.debug.print("empty span event: span={d}..{d} data={f}\n", .{
                        event.span.start, event.span.end, std.zig.fmtString(bytes),
                    });
                    return error.EmptySpanWithContent;
                }
            },
            else => {},
        }

        // NUL never reaches a consumer, text, HTML, or math.
        switch (event.data) {
            .text => |bytes| if (mem.findScalar(u8, bytes, 0) != null) return error.NulInText,
            .html => |bytes| if (mem.findScalar(u8, bytes, 0) != null) return error.NulInHtmlEvent,
            .math => |bytes| if (mem.findScalar(u8, bytes, 0) != null) return error.NulInMath,
            else => {},
        }

        switch (event.data) {
            .enter => |element| {
                const parent_level_last_end = if (frames.items.len > 0)
                    &frames.items[frames.items.len - 1].last_end
                else
                    &root_last_end;
                if (event.span.start < parent_level_last_end.*) return error.OverlappingSiblings;
                parent_level_last_end.* = event.span.end;

                try checkEnter(element, frames.items, &table, event.span, source);
                try frames.append(gpa, .{
                    .enter = event,
                    .element = element,
                    .last_end = event.span.start,
                });
            },
            .exit => |element| {
                if (frames.items.len == 0) return error.ExitWithoutEnter;
                const frame = frames.pop().?;
                const frame_tag = std.meta.activeTag(frame.element);
                if (frame_tag != std.meta.activeTag(element)) return error.MismatchedExit;
                const as_enter = markdown.Event{
                    .span = frame.enter.span,
                    .data = .{ .enter = element },
                };
                if (!as_enter.eql(.{ .span = event.span, .data = .{ .enter = element } })) {
                    return error.ExitDiffersFromEnter;
                }
                try checkExit(element, &table);
            },
            else => {
                const level_last_end = if (frames.items.len > 0)
                    &frames.items[frames.items.len - 1].last_end
                else
                    &root_last_end;
                if (event.span.start < level_last_end.*) return error.OverlappingSiblings;
                level_last_end.* = event.span.end;
            },
        }
    }
    if (frames.items.len != 0) return error.UnclosedElement;
    if (table != null) return error.TableOutsideEvents;
}

fn isBlockElement(element: markdown.Event.Element) bool {
    return switch (element) {
        .paragraph,
        .heading,
        .code_block,
        .html_block,
        .block_quote,
        .list,
        .table,
        .footnote_definition,
        => true,
        else => false,
    };
}

fn checkFootnoteLabel(label: []const u8) !void {
    if (label.len == 0) return error.EmptyFootnoteLabel;
    for (label) |c| {
        if (std.ascii.isWhitespace(c) or c == '[' or c == ']') {
            return error.BadFootnoteLabel;
        }
    }
}

fn checkEnter(
    element: markdown.Event.Element,
    open: []const Frame,
    table: *?TableState,
    span: markdown.Event.Span,
    source: []const u8,
) !void {
    switch (element) {
        .footnote_definition => |note| {
            try checkFootnoteLabel(note.label);
            if (span.end > source.len or span.start >= span.end) return error.BadFootnoteSpan;
            if (!mem.startsWith(u8, span.slice(source), "[^")) return error.BadFootnoteSpan;
        },
        .footnote_reference => |note| {
            try checkFootnoteLabel(note.label);
            const slice = span.slice(source);
            if (!mem.startsWith(u8, slice, "[^") or !mem.endsWith(u8, slice, "]")) {
                return error.BadFootnoteReferenceSpan;
            }
        },
        .inline_math => {
            if (span.slice(source)[0] != '$') return error.BadMathSpan;
        },
        .display_math => {
            if (!mem.startsWith(u8, span.slice(source), "$$")) return error.BadMathSpan;
        },
        .paragraph => |spacing| if (spacing == .tight) {
            if (open.len < 2) return error.TightParagraphOutsideItem;
            if (open[open.len - 1].element != .list_item) return error.TightParagraphNotInItem;
            switch (open[open.len - 2].element) {
                .list => |list| if (list.spacing != .tight) return error.TightParagraphInLooseList,
                else => return error.TightParagraphNotInList,
            }
        },
        .table => |t| {
            if (table.* != null) return error.NestedTable;
            table.* = .{ .alignments = t.alignments };
        },
        .table_head => {
            const state = if (table.*) |*s| s else return error.TablePartOutsideTable;
            if (state.in_head or state.in_body or state.head_rows != 0) {
                return error.MultipleTableHeads;
            }
            state.in_head = true;
        },
        .table_body => {
            const state = if (table.*) |*s| s else return error.TablePartOutsideTable;
            if (state.in_head or state.in_body) return error.MisplacedTableBody;
            state.in_body = true;
        },
        .table_row => {
            const state = if (table.*) |*s| s else return error.TablePartOutsideTable;
            if (state.in_row) return error.NestedTableRow;
            if (!state.in_head and !state.in_body) return error.RowOutsideSection;
            state.in_row = true;
            state.row_cells = 0;
        },
        .table_cell => |cell| {
            const state = if (table.*) |*s| s else return error.TablePartOutsideTable;
            if (!state.in_row) return error.CellOutsideRow;
            if (state.in_head != (cell.kind == .header)) return error.WrongCellKind;
            if (state.row_cells >= state.alignments.len) return error.ExtraCell;
            if (cell.alignment != state.alignments[state.row_cells]) {
                return error.WrongCellAlignment;
            }
            state.row_cells += 1;
            state.cells += 1;
        },
        else => {},
    }
}

fn checkExit(element: markdown.Event.Element, table: *?TableState) !void {
    switch (element) {
        .table_row => {
            const state = if (table.*) |*s| s else return error.TablePartOutsideTable;
            if (state.row_cells != state.alignments.len) return error.IncompleteRow;
            state.in_row = false;
            if (state.in_head) {
                state.head_rows += 1;
            } else {
                state.body_rows += 1;
            }
        },
        .table_head => {
            const state = if (table.*) |*s| s else return error.TablePartOutsideTable;
            state.in_head = false;
        },
        .table_body => {
            const state = if (table.*) |*s| s else return error.TablePartOutsideTable;
            state.in_body = false;
        },
        .table => {
            const state = if (table.*) |*s| s else return error.TablePartOutsideTable;
            if (state.head_rows != 1) return error.TableWithoutHeadRow;
            if (state.in_head or state.in_body or state.in_row) return error.TableUnclosedSection;
            if (state.body_rows == 0 and state.in_body) return error.EmptyTableBody;
            table.* = null;
        },
        else => {},
    }
}
