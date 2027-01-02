//! Tests for the guide's examples.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const markdown = @import("markdown");

test "parse a document" {
    const gpa = testing.allocator;
    const source = "# Title\n\n[link](https://example.com)\n";
    var parser: markdown.Parser = try .init(gpa, source, .{});
    defer parser.deinit();

    var found: ?markdown.Event = null;
    while (try parser.next()) |event| switch (event.data) {
        .enter => |element| if (element == .link) {
            found = event;
        },
        else => {},
    };

    const event = found.?;
    try testing.expectEqualStrings("https://example.com", event.data.enter.link.destination);
    try testing.expectEqualStrings("[link](https://example.com)", event.span.slice(source));
}

test "mask front matter and read a GitHub alert at its original offset" {
    const gpa = testing.allocator;
    const header = "---\r\ntitle: Build\r\n---\r\n";
    const body = "> [!NOTE]\r\n> Save the log.";
    const source = header ++ body ++ "\r\n\r\n> [!NOTE] in prose\r\n";
    const input = try gpa.dupe(u8, source);
    defer gpa.free(input);
    for (input[0..header.len]) |*byte| switch (byte.*) {
        '\r', '\n' => {},
        else => byte.* = ' ',
    };

    var parser: markdown.Parser = try .init(gpa, input, .{});
    defer parser.deinit();
    var note: ?markdown.Event.Span = null;
    while (try parser.next()) |event| {
        try testing.expect(event.span.start >= header.len);
        if (event.data != .enter or event.data.enter != .block_quote) continue;
        const quote = event.span.slice(source);
        const end = mem.findAny(u8, quote, "\r\n") orelse quote.len;
        if (mem.eql(u8, quote[0..end], "> [!NOTE]")) note = event.span;
    }
    const span = note orelse return error.MissingNote;
    try testing.expectEqual(header.len, span.start);
    try testing.expectEqualStrings(body, span.slice(source));
}

test "walk the document tree" {
    const gpa = testing.allocator;
    const source = "# One\n\nparagraph *emph*\n";
    var doc: markdown.Document = try .init(gpa, source, .{});
    defer doc.deinit();

    var children = doc.children(.root);
    const heading = children.next().?;
    switch (doc.node(heading).data) {
        .element => |element| try testing.expect(std.meta.activeTag(element) == .heading),
        else => return error.NotAnElement,
    }
    const paragraph = children.next().?;
    try testing.expect(children.next() == null);

    var events = doc.events(paragraph);
    var saw_emphasis = false;
    while (events.next()) |event| switch (event.data) {
        .enter => |element| if (element == .emphasis) {
            saw_emphasis = true;
        },
        else => {},
    };
    try testing.expect(saw_emphasis);
}

test "render trusted and untrusted HTML" {
    const gpa = testing.allocator;
    const source = "text <script>x</script>\n\n[bad](javascript:alert(1)) [ok](https://example.com)\n";

    var trusted_buffer: [512]u8 = undefined;
    var trusted: std.Io.Writer = .fixed(&trusted_buffer);
    try markdown.renderHtml(gpa, source, &trusted, .{}, .trusted);
    try testing.expectEqualStrings(
        "<p>text <script>x</script></p>\n" ++
            "<p><a href=\"javascript:alert(1)\">bad</a> <a href=\"https://example.com\">ok</a></p>\n",
        trusted.buffered(),
    );

    var untrusted_buffer: [512]u8 = undefined;
    var untrusted: std.Io.Writer = .fixed(&untrusted_buffer);
    try markdown.renderHtml(gpa, source, &untrusted, .{}, .untrusted);
    try testing.expectEqualStrings(
        "<p>text <!-- raw HTML omitted -->x<!-- raw HTML omitted --></p>\n" ++
            "<p><a href=\"\">bad</a> <a href=\"https://example.com\">ok</a></p>\n",
        untrusted.buffered(),
    );
}

test "HtmlWriter writes events from a Document" {
    const gpa = testing.allocator;
    var doc: markdown.Document = try .init(gpa, "- [x] done\n", .{});
    defer doc.deinit();

    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var html: markdown.HtmlWriter = .init(&out, .trusted);
    var events = doc.events(.root);
    while (events.next()) |event| try html.write(event);
    try testing.expectEqualStrings(
        "<ul>\n<li><input checked=\"\" disabled=\"\" type=\"checkbox\"> done</li>\n</ul>\n",
        out.buffered(),
    );
}

test "math and footnotes opt in" {
    const gpa = testing.allocator;
    const source = "Inline $x^2$ and a note[^a].\n\n[^a]: The note.\n";

    var extensions = markdown.gfm;
    extensions.insert(.math);
    extensions.insert(.footnotes);
    var parser: markdown.Parser = try .init(gpa, source, .{ .extensions = extensions });
    defer parser.deinit();

    var math: ?[]const u8 = null;
    var reference: ?[]const u8 = null;
    while (try parser.next()) |event| switch (event.data) {
        .math => |bytes| math = bytes,
        .enter => |element| switch (element) {
            .footnote_reference => |footnote| reference = footnote.label,
            else => {},
        },
        else => {},
    };
    try testing.expectEqualStrings("x^2", math.?);
    try testing.expectEqualStrings("a", reference.?);
}

test "extensions off is plain CommonMark" {
    const gpa = testing.allocator;
    const source = "~~struck~~ and $x$\n";

    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try markdown.renderHtml(gpa, source, &out, .{ .extensions = .empty }, .trusted);
    try testing.expectEqualStrings("<p>~~struck~~ and $x$</p>\n", out.buffered());
}
