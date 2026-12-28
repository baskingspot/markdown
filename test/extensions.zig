//! Verification suites for the opt-in extensions and span regressions.
//!
//! Every expected result is written against the source bytes, not against a
//! previous parser output. A span that does not slice the bytes it claims is a
//! failure. math.txt is the commonmark-hs math test corpus; see math.LICENSE.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

const markdown = @import("markdown");

const ElementTag = std.meta.Tag(markdown.Event.Element);

const math_only: std.EnumSet(markdown.Extension) = .initOne(.math);
const footnotes_only: std.EnumSet(markdown.Extension) = .initOne(.footnotes);
const gfm_math: std.EnumSet(markdown.Extension) = .initMany(&[_]markdown.Extension{
    .tables,
    .strikethrough,
    .autolinks,
    .task_items,
    .math,
});

const Parsed = struct {
    parser: markdown.Parser,
    events: []markdown.Event,
    gpa: mem.Allocator,

    fn deinit(self: *Parsed) void {
        self.gpa.free(self.events);
        self.parser.deinit();
        self.* = undefined;
    }

    fn enterCount(self: *const Parsed, tag: ElementTag) u32 {
        var count: u32 = 0;
        for (self.events) |event| {
            switch (event.data) {
                .enter => |element| {
                    if (std.meta.activeTag(element) == tag) count += 1;
                },
                else => {},
            }
        }
        return count;
    }
};

fn parse(
    gpa: mem.Allocator,
    source: []const u8,
    extensions: std.EnumSet(markdown.Extension),
) !Parsed {
    var parser: markdown.Parser = try .init(gpa, source, .{ .extensions = extensions });
    errdefer parser.deinit();
    var events: std.ArrayList(markdown.Event) = .empty;
    errdefer events.deinit(gpa);
    while (try parser.next()) |event| try events.append(gpa, event);
    return .{
        .parser = parser,
        .events = try events.toOwnedSlice(gpa),
        .gpa = gpa,
    };
}

fn renderHtml(
    gpa: mem.Allocator,
    source: []const u8,
    extensions: std.EnumSet(markdown.Extension),
) ![]u8 {
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try markdown.renderHtml(
        gpa,
        source,
        &output.writer,
        .{ .extensions = extensions },
        .trusted,
    );
    return gpa.dupe(u8, output.written());
}

fn enterIndex(events: []const markdown.Event, tag: ElementTag) ?usize {
    for (events, 0..) |event, index| {
        switch (event.data) {
            .enter => |element| {
                if (std.meta.activeTag(element) == tag) return index;
            },
            else => {},
        }
    }
    return null;
}

fn eventText(gpa: mem.Allocator, events: []const markdown.Event) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (events) |event| {
        switch (event.data) {
            .text => |bytes| try out.appendSlice(gpa, bytes),
            .soft_break, .hard_break => try out.append(gpa, '\n'),
            else => {},
        }
    }
    return out.toOwnedSlice(gpa);
}

fn expectNewlineEvents(
    gpa: mem.Allocator,
    source: []const u8,
    data_tag: std.meta.Tag(markdown.Event.Data),
    expected: []const markdown.Event.Span,
) !void {
    var parsed = try parse(gpa, source, .{});
    defer parsed.deinit();
    var found: std.ArrayList(markdown.Event.Span) = .empty;
    defer found.deinit(gpa);
    for (parsed.events) |event| {
        if (std.meta.activeTag(event.data) != data_tag) continue;
        const bytes = switch (event.data) {
            .html => |bytes| bytes,
            .text => |bytes| bytes,
            else => unreachable,
        };
        if (!mem.eql(u8, bytes, "\n")) continue;
        if (event.span.start == source.len and event.span.end == source.len) continue;
        try found.append(gpa, event.span);
        try testing.expectEqual(@as(u32, 1), event.span.len());
        try testing.expectEqualStrings("\n", event.span.slice(source));
    }
    try testing.expectEqual(expected.len, found.items.len);
    for (expected, found.items) |want, got| try testing.expectEqual(want, got);
}

test "#1 html block trailing newlines have spans that slice the source newline" {
    const gpa = testing.allocator;
    try expectNewlineEvents(gpa, "<p>x</p>\n\n", .html, &.{
        .init(8, 9),
    });
    try expectNewlineEvents(gpa, "<p>x</p>\n", .html, &.{
        .init(8, 9),
    });
    try expectNewlineEvents(gpa, "<div>\nx\n\n", .html, &.{
        .init(5, 6),
        .init(7, 8),
    });
    try expectNewlineEvents(gpa, "> <p>x</p>\n>\n", .html, &.{
        .init(10, 11),
    });
}

test "#1 code block trailing newlines have spans that slice the source newline" {
    const gpa = testing.allocator;
    try expectNewlineEvents(gpa, "    code\n\n", .text, &.{
        .init(8, 9),
    });
    try expectNewlineEvents(gpa, "\tcode\tblock\n", .text, &.{
        .init(11, 12),
    });
    try expectNewlineEvents(gpa, "```zig\nx\n```\n", .text, &.{
        .init(8, 9),
    });
    try expectNewlineEvents(gpa, "```\nx\n", .text, &.{
        .init(5, 6),
    });
    try expectNewlineEvents(gpa, "```\nx\n\n", .text, &.{
        .init(5, 6),
        .init(6, 7),
    });
    try expectNewlineEvents(gpa, "> ```\n> x\n", .text, &.{
        .init(9, 10),
    });
}

test "#1 a synthesized EOF newline has an empty span at source end" {
    const gpa = testing.allocator;
    const Case = struct {
        source: []const u8,
        data: std.meta.Tag(markdown.Event.Data),
    };
    const cases = [_]Case{
        .{ .source = "    code", .data = .text },
        .{ .source = "<p>x</p>", .data = .html },
    };
    for (cases) |case| {
        var parsed = try parse(gpa, case.source, .{});
        defer parsed.deinit();
        var found = false;
        for (parsed.events) |event| {
            if (std.meta.activeTag(event.data) != case.data) continue;
            const bytes = switch (event.data) {
                .text => |bytes| bytes,
                .html => |bytes| bytes,
                else => unreachable,
            };
            if (!mem.eql(u8, bytes, "\n")) continue;
            found = true;
            try testing.expectEqual(markdown.Event.Span.init(8, 8), event.span);
            try testing.expectEqual(@as(u32, 0), event.span.len());
        }
        try testing.expect(found);
    }
}

test "#1 html block span contains its trailing newline event" {
    const gpa = testing.allocator;
    const source = "<p>x</p>\n\n";
    var parsed = try parse(gpa, source, .{});
    defer parsed.deinit();
    const enter = enterIndex(parsed.events, .html_block).?;
    var newline: ?markdown.Event = null;
    for (parsed.events) |event| switch (event.data) {
        .html => |bytes| if (mem.eql(u8, bytes, "\n")) {
            newline = event;
        },
        else => {},
    };
    const block = parsed.events[enter].span;
    const line = newline.?;
    try testing.expectEqual(markdown.Event.Span.init(0, 9), block);
    try testing.expectEqual(markdown.Event.Span.init(8, 9), line.span);
    try testing.expect(block.start <= line.span.start and block.end >= line.span.end);
}

const MathExample = struct {
    markdown: []const u8,
    html: []const u8,
};

const math_fence = "````````````````````````````````";

fn loadMathExamples(gpa: mem.Allocator, fixture: []const u8) ![]MathExample {
    var examples: std.ArrayList(MathExample) = .empty;
    errdefer examples.deinit(gpa);
    var position: usize = 0;
    while (nextLine(fixture, &position)) |line| {
        if (!mem.startsWith(u8, line, math_fence) or
            line.len < math_fence.len + " example".len) continue;
        if (!mem.startsWith(u8, line[math_fence.len..], " example")) continue;
        const markdown_start = position;
        const markdown_end = findLine(fixture, &position, ".") orelse
            return error.MathFixtureMissingSeparator;
        const html_start = position;
        const html_end = findLine(fixture, &position, math_fence) orelse
            return error.MathFixtureMissingFence;
        try examples.append(gpa, .{
            .markdown = fixture[markdown_start..markdown_end],
            .html = fixture[html_start..html_end],
        });
    }
    return examples.toOwnedSlice(gpa);
}

fn nextLine(text: []const u8, position: *usize) ?[]const u8 {
    if (position.* >= text.len) return null;
    const start = position.*;
    const end = mem.findScalarPos(u8, text, start, '\n') orelse text.len;
    position.* = if (end < text.len) end + 1 else text.len;
    return text[start..end];
}

fn findLine(text: []const u8, position: *usize, want: []const u8) ?usize {
    while (nextLine(text, position)) |line| {
        if (mem.eql(u8, line, want)) return position.* - (line.len + 1);
    }
    return null;
}

test "math: every commonmark-hs math.md vector renders as expected" {
    const gpa = testing.allocator;
    const fixture = @embedFile("math.txt");
    const examples = try loadMathExamples(gpa, fixture);
    defer gpa.free(examples);
    try testing.expectEqual(@as(usize, 31), examples.len);

    for (examples, 0..) |example, index| {
        const actual = try renderHtml(gpa, example.markdown, math_only);
        defer gpa.free(actual);
        if (!mem.eql(u8, example.html, actual)) {
            std.debug.print("math example {d} mismatch\n--- markdown ---\n{s}\n", .{
                index + 1,
                example.markdown,
            });
            std.debug.print("--- expected ---\n{s}\n--- actual ---\n{s}\n", .{
                example.html,
                actual,
            });
            return error.MathExampleMismatch;
        }
    }
}

test "math: inline math is opaque and spans its delimiters" {
    const gpa = testing.allocator;
    const source = "$a*b*c$";
    var parsed = try parse(gpa, source, math_only);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 5), parsed.events.len);
    try testing.expectEqual(markdown.Event.Span.init(0, 7), parsed.events[0].span);
    try testing.expect(parsed.events[0].data == .enter);
    try testing.expect(parsed.events[0].data.enter == .paragraph);
    try testing.expect(parsed.events[1].data == .enter);
    try testing.expect(parsed.events[1].data.enter == .inline_math);
    try testing.expectEqual(markdown.Event.Span.init(0, 7), parsed.events[1].span);
    try testing.expectEqualStrings("$a*b*c$", parsed.events[1].span.slice(source));
    try testing.expect(parsed.events[2].data == .math);
    try testing.expectEqual(markdown.Event.Span.init(1, 6), parsed.events[2].span);
    try testing.expectEqualStrings("a*b*c", parsed.events[2].data.math);
    try testing.expectEqualStrings("a*b*c", parsed.events[2].span.slice(source));
    try testing.expect(parsed.events[3].data == .exit);
    try testing.expect(parsed.events[3].data.exit == .inline_math);
    try testing.expectEqual(markdown.Event.Span.init(0, 7), parsed.events[3].span);
    try testing.expect(parsed.events[4].data == .exit);
    try testing.expect(parsed.events[4].data.exit == .paragraph);
    try testing.expectEqual(@as(u32, 0), parsed.enterCount(.emphasis));
    try testing.expectEqual(@as(u32, 0), parsed.enterCount(.strong));
    try testing.expectEqual(@as(u32, 1), parsed.enterCount(.inline_math));

    const html = try renderHtml(gpa, source, math_only);
    defer gpa.free(html);
    try testing.expectEqualStrings(
        "<p><span class=\"math inline\">\\(a*b*c\\)</span></p>\n",
        html,
    );
}

test "math: display math spans lines and normalizes line endings" {
    const gpa = testing.allocator;
    {
        const source = "$$a\nb$$";
        var parsed = try parse(gpa, source, math_only);
        defer parsed.deinit();
        try testing.expectEqual(@as(usize, 5), parsed.events.len);
        try testing.expect(parsed.events[1].data == .enter);
        try testing.expect(parsed.events[1].data.enter == .display_math);
        try testing.expectEqual(markdown.Event.Span.init(0, 7), parsed.events[1].span);
        try testing.expectEqualStrings("$$a\nb$$", parsed.events[1].span.slice(source));
        try testing.expect(parsed.events[2].data == .math);
        try testing.expectEqual(markdown.Event.Span.init(2, 5), parsed.events[2].span);
        try testing.expectEqualStrings("a\nb", parsed.events[2].data.math);
        try testing.expectEqualStrings("a\nb", parsed.events[2].span.slice(source));

        const html = try renderHtml(gpa, source, math_only);
        defer gpa.free(html);
        try testing.expectEqualStrings(
            "<p><span class=\"math display\">\\[a\nb\\]</span></p>\n",
            html,
        );
    }
    {
        const source = "$$a\r\nb$$";
        var parsed = try parse(gpa, source, math_only);
        defer parsed.deinit();
        const index = enterIndex(parsed.events, .display_math).?;
        try testing.expectEqual(markdown.Event.Span.init(0, 8), parsed.events[index].span);
        try testing.expectEqualStrings("$$a\r\nb$$", parsed.events[index].span.slice(source));
        const content = parsed.events[index + 1];
        try testing.expect(content.data == .math);
        try testing.expectEqual(markdown.Event.Span.init(2, 6), content.span);
        try testing.expectEqualStrings("a\r\nb", content.span.slice(source));
        try testing.expectEqualStrings("a\nb", content.data.math);
    }
}

test "math: inline syntax rules and fallback to literal text" {
    const gpa = testing.allocator;
    const cases = [_]struct {
        source: []const u8,
        math: []const u8,
        before: []const u8,
    }{
        .{ .source = "$a $b$", .math = "b", .before = "$a " },
        .{ .source = "$1$2$3$", .math = "3", .before = "$1$2" },
        .{ .source = "$1$2$3", .math = "", .before = "$1$2$3" },
        .{ .source = "$$$$", .math = "", .before = "$$$$" },
        .{ .source = "$$x$", .math = "", .before = "$$x$" },
        .{ .source = "$\\$", .math = "", .before = "$$" },
    };
    for (cases) |case| {
        var parsed = try parse(gpa, case.source, math_only);
        defer parsed.deinit();
        const found = enterIndex(parsed.events, .inline_math) orelse
            enterIndex(parsed.events, .display_math);
        if (case.math.len == 0) {
            try testing.expect(found == null);
        } else {
            const index = found.?;
            try testing.expect(parsed.events[index].data.enter == .inline_math);
            try testing.expect(parsed.events[index + 1].data == .math);
            try testing.expectEqualStrings(case.math, parsed.events[index + 1].data.math);
        }
        const text = try eventText(gpa, parsed.events);
        defer gpa.free(text);
        try testing.expectStringStartsWith(text, case.before);
    }

    const raw = "$[x](y) *e* &amp; `c`$ $x$ $a\n\nb$";
    var parsed = try parse(gpa, raw, math_only);
    defer parsed.deinit();
    try testing.expectEqual(@as(u32, 2), parsed.enterCount(.inline_math));
    try testing.expectEqual(@as(u32, 0), parsed.enterCount(.link));
    try testing.expectEqual(@as(u32, 0), parsed.enterCount(.emphasis));
    try testing.expectEqual(@as(u32, 0), parsed.enterCount(.code_span));
    const math_index = enterIndex(parsed.events, .inline_math).?;
    try testing.expectEqualStrings(
        "[x](y) *e* &amp; `c`",
        parsed.events[math_index + 1].data.math,
    );
}

test "math: NUL becomes U+FFFD and the extension is off by default" {
    const gpa = testing.allocator;
    const source = "$a\x00b$";
    var parsed = try parse(gpa, source, math_only);
    defer parsed.deinit();
    const index = enterIndex(parsed.events, .inline_math).?;
    try testing.expect(parsed.events[index + 1].data == .math);
    try testing.expectEqualStrings("a\xef\xbf\xbdb", parsed.events[index + 1].data.math);
    try testing.expect(mem.findScalar(u8, parsed.events[index + 1].data.math, 0) == null);

    var off = try parse(gpa, "$a*b*c$", .{});
    defer off.deinit();
    try testing.expectEqual(@as(u32, 0), off.enterCount(.inline_math));
    try testing.expectEqual(@as(u32, 0), off.enterCount(.display_math));
    try testing.expect(off.enterCount(.emphasis) >= 1);

    var commonmark = try parse(gpa, "$a*b*c$", .empty);
    defer commonmark.deinit();
    try testing.expectEqual(@as(u32, 0), commonmark.enterCount(.inline_math));
    try testing.expect(commonmark.enterCount(.emphasis) >= 1);
}

test "math: math inside GFM table cells is opaque" {
    const gpa = testing.allocator;
    const source = "| a | b |\n| - | - |\n| $x\\|y$ | *z* |\n";
    var parsed = try parse(gpa, source, gfm_math);
    defer parsed.deinit();
    try testing.expectEqual(@as(u32, 1), parsed.enterCount(.inline_math));
    try testing.expectEqual(@as(u32, 1), parsed.enterCount(.emphasis));
    const html = try renderHtml(gpa, source, gfm_math);
    defer gpa.free(html);
    try testing.expect(mem.find(u8, html, "<span class=\"math inline\">\\(x|y\\)</span>") != null);
}

const Note = struct {
    label: []const u8,
    span: markdown.Event.Span,
    index: usize,
};

fn notes(
    gpa: mem.Allocator,
    parsed: *const Parsed,
    comptime definition: bool,
) ![]Note {
    var list: std.ArrayList(Note) = .empty;
    errdefer list.deinit(gpa);
    for (parsed.events, 0..) |event, index| {
        switch (event.data) {
            .enter => |element| {
                const label: ?[]const u8 = if (definition) switch (element) {
                    .footnote_definition => |note| note.label,
                    else => null,
                } else switch (element) {
                    .footnote_reference => |note| note.label,
                    else => null,
                };
                if (label) |value| try list.append(gpa, .{
                    .label = value,
                    .span = event.span,
                    .index = index,
                });
            },
            else => {},
        }
    }
    return list.toOwnedSlice(gpa);
}

fn directChildTags(
    gpa: mem.Allocator,
    parsed: *const Parsed,
    container_index: usize,
) ![]ElementTag {
    var list: std.ArrayList(ElementTag) = .empty;
    errdefer list.deinit(gpa);
    var depth: u32 = 0;
    var index = container_index + 1;
    while (index < parsed.events.len) : (index += 1) {
        switch (parsed.events[index].data) {
            .enter => |element| {
                if (depth == 0) try list.append(gpa, std.meta.activeTag(element));
                depth += 1;
            },
            .exit => {
                if (depth == 0) break;
                depth -= 1;
            },
            else => {},
        }
    }
    return list.toOwnedSlice(gpa);
}

fn parentTag(parsed: *const Parsed, target_index: usize) ?ElementTag {
    var stack: [128]ElementTag = undefined;
    var depth: usize = 0;
    for (parsed.events, 0..) |event, index| {
        if (index == target_index) return if (depth == 0) null else stack[depth - 1];
        switch (event.data) {
            .enter => |element| {
                stack[depth] = std.meta.activeTag(element);
                depth += 1;
            },
            .exit => {
                if (depth > 0) depth -= 1;
            },
            else => {},
        }
    }
    return null;
}

fn hasLink(parsed: *const Parsed, destination: []const u8) bool {
    for (parsed.events) |event| switch (event.data) {
        .enter => |element| switch (element) {
            .link => |link| if (mem.eql(u8, link.destination, destination)) return true,
            else => {},
        },
        else => {},
    };
    return false;
}

test "footnotes: definitions take precedence over link reference definitions" {
    const gpa = testing.allocator;
    const source = "[^a]: /url \"title\"\n\n[^a]\n";
    const ref_start = mem.find(u8, source, "[^a]\n").?;

    {
        var parsed = try parse(gpa, source, footnotes_only);
        defer parsed.deinit();
        const defs = try notes(gpa, &parsed, true);
        defer gpa.free(defs);
        const refs = try notes(gpa, &parsed, false);
        defer gpa.free(refs);
        try testing.expectEqual(@as(usize, 1), defs.len);
        try testing.expectEqualStrings("a", defs[0].label);
        try testing.expectEqualStrings("a", refs[0].label);
        try testing.expectEqual(markdown.Event.Span.init(0, 18), defs[0].span);
        try testing.expectEqual(markdown.Event.Span.init(
            @intCast(ref_start),
            @intCast(ref_start + 4),
        ), refs[0].span);
        try testing.expectEqualStrings("[^a]", refs[0].span.slice(source));
        try testing.expectEqual(@as(u32, 0), parsed.enterCount(.link));
        const text = try eventText(gpa, parsed.events);
        defer gpa.free(text);
        try testing.expectEqualStrings("/url \"title\"", text);

        const html = try renderHtml(gpa, source, footnotes_only);
        defer gpa.free(html);
        try testing.expectEqualStrings(
            "<p>/url &quot;title&quot;</p>\n<p>[^a]</p>\n",
            html,
        );
    }
    {
        // With footnotes off, the definition is a link reference definition and
        // the reference is an ordinary link.
        const off = try renderHtml(gpa, source, .{});
        defer gpa.free(off);
        try testing.expectEqualStrings(
            "<p><a href=\"/url\" title=\"title\">^a</a></p>\n",
            off,
        );
        var parsed = try parse(gpa, source, .{});
        defer parsed.deinit();
        const defs = try notes(gpa, &parsed, true);
        defer gpa.free(defs);
        const refs = try notes(gpa, &parsed, false);
        defer gpa.free(refs);
        try testing.expectEqual(@as(usize, 0), defs.len);
        try testing.expectEqual(@as(usize, 0), refs.len);
        try testing.expect(hasLink(&parsed, "/url"));
    }
}

test "footnotes: labels are normalized and the first duplicate wins" {
    const gpa = testing.allocator;
    const source =
        \\refs: [^SS] [^ß] [^A] [^a]
        \\
        \\[^ß]: sharp s body
        \\
        \\[^A]: upper body
        \\
        \\[^a]: duplicate lower
        \\
        \\[^unused]: unused body
        \\
        \\[^A] [^unused]
        \\
    ;
    var parsed = try parse(gpa, source, footnotes_only);
    defer parsed.deinit();
    const defs = try notes(gpa, &parsed, true);
    defer gpa.free(defs);
    const refs = try notes(gpa, &parsed, false);
    defer gpa.free(refs);

    try testing.expectEqual(@as(usize, 3), defs.len);
    try testing.expectEqualStrings("ss", defs[0].label);
    try testing.expectEqualStrings("a", defs[1].label);
    try testing.expectEqualStrings("unused", defs[2].label);
    try testing.expectEqual(@as(usize, 6), refs.len);
    const expected_refs = [_][]const u8{ "ss", "ss", "a", "a", "a", "unused" };
    for (expected_refs, refs) |want, note| {
        try testing.expectEqualStrings(want, note.label);
        try testing.expectEqualStrings("[^", note.span.slice(source)[0..2]);
        try testing.expect(note.span.slice(source)[note.span.len() - 1] == ']');
    }
    for (defs) |note| {
        try testing.expectEqualStrings("[^", note.span.slice(source)[0..2]);
        try testing.expect(note.span.start < note.span.end);
    }

    const text = try eventText(gpa, parsed.events);
    defer gpa.free(text);
    try testing.expect(mem.find(u8, text, "duplicate lower") == null);
    try testing.expect(mem.find(u8, text, "sharp s body") != null);
    try testing.expect(mem.find(u8, text, "upper body") != null);
    try testing.expect(mem.find(u8, text, "unused body") != null);
}

test "footnotes: invalid label syntax stays a link reference definition or text" {
    const gpa = testing.allocator;
    {
        const source = "[^a b]: /url\n\n[^a b]\n";
        var parsed = try parse(gpa, source, footnotes_only);
        defer parsed.deinit();
        const defs = try notes(gpa, &parsed, true);
        defer gpa.free(defs);
        const refs = try notes(gpa, &parsed, false);
        defer gpa.free(refs);
        try testing.expectEqual(@as(usize, 0), defs.len);
        try testing.expectEqual(@as(usize, 0), refs.len);
        try testing.expect(hasLink(&parsed, "/url"));
    }
    for ([_][]const u8{
        "[^]: /url\n\n[^]\n",
        "[^ a]: /url\n\n[^ a]\n",
        "[^a\tb]: /url\n\n[^a\tb]\n",
    }) |source| {
        var parsed = try parse(gpa, source, footnotes_only);
        defer parsed.deinit();
        const defs = try notes(gpa, &parsed, true);
        defer gpa.free(defs);
        const refs = try notes(gpa, &parsed, false);
        defer gpa.free(refs);
        try testing.expectEqual(@as(usize, 0), defs.len);
        try testing.expectEqual(@as(usize, 0), refs.len);
    }
}

test "footnotes: references fall back, links win, and images split" {
    const gpa = testing.allocator;
    const source =
        \\[^a]: def
        \\
        \\[^a] [^nope] \[^a] [^a](/url) ![^a] ![^a](/img) [^a][^a] [^a][] [x[^a]](/x)
        \\
    ;
    var parsed = try parse(gpa, source, footnotes_only);
    defer parsed.deinit();
    const defs = try notes(gpa, &parsed, true);
    defer gpa.free(defs);
    const refs = try notes(gpa, &parsed, false);
    defer gpa.free(refs);

    try testing.expectEqual(@as(usize, 1), defs.len);
    try testing.expectEqual(@as(usize, 6), refs.len);
    for (refs) |note| try testing.expectEqualStrings("a", note.label);
    try testing.expect(hasLink(&parsed, "/url"));
    try testing.expect(hasLink(&parsed, "/img"));
    try testing.expect(hasLink(&parsed, "/x"));
    try testing.expectEqual(@as(u32, 3), parsed.enterCount(.link));
    try testing.expectEqual(@as(u32, 0), parsed.enterCount(.image));

    const text = try eventText(gpa, parsed.events);
    defer gpa.free(text);
    try testing.expect(mem.find(u8, text, "[^nope]") != null);
    try testing.expect(mem.find(u8, text, "[^a]") != null);
    try testing.expect(mem.find(u8, text, "[]") != null);
    try testing.expect(mem.find(u8, text, "!") != null);

    const html = try renderHtml(gpa, source, footnotes_only);
    defer gpa.free(html);
    try testing.expect(mem.find(u8, html, "href=\"/url\"") != null);
    try testing.expect(mem.find(u8, html, "href=\"/img\"") != null);
    try testing.expect(mem.find(u8, html, "href=\"/x\"") != null);
    try testing.expect(mem.find(u8, html, "<img") == null);
}

test "footnotes: lazy continuations stay in the definition, block starts end it" {
    const gpa = testing.allocator;
    const source =
        \\refs [^a] [^b] [^c] [^d]
        \\
        \\[^a]: one
        \\two
        \\# heading
        \\
        \\[^b]: one
        \\- item
        \\
        \\[^c]: one
        \\> quote
        \\
        \\[^d]: body
        \\
        \\  two spaces
        \\
        \\[^a] [^b] [^c] [^d]
        \\
    ;
    var parsed = try parse(gpa, source, footnotes_only);
    defer parsed.deinit();
    const defs = try notes(gpa, &parsed, true);
    defer gpa.free(defs);
    try testing.expectEqual(@as(usize, 4), defs.len);
    try testing.expectEqualStrings("a", defs[0].label);
    try testing.expectEqualStrings("b", defs[1].label);
    try testing.expectEqualStrings("c", defs[2].label);
    try testing.expectEqualStrings("d", defs[3].label);

    const a_children = try directChildTags(gpa, &parsed, defs[0].index);
    defer gpa.free(a_children);
    try testing.expectEqualSlices(ElementTag, &.{.paragraph}, a_children);
    const b_children = try directChildTags(gpa, &parsed, defs[1].index);
    defer gpa.free(b_children);
    try testing.expectEqualSlices(ElementTag, &.{.paragraph}, b_children);
    const c_children = try directChildTags(gpa, &parsed, defs[2].index);
    defer gpa.free(c_children);
    try testing.expectEqualSlices(ElementTag, &.{.paragraph}, c_children);
    const d_children = try directChildTags(gpa, &parsed, defs[3].index);
    defer gpa.free(d_children);
    try testing.expectEqualSlices(ElementTag, &.{.paragraph}, d_children);

    // Heading, list, quote, and the two-space line are top-level blocks outside
    // their definitions.
    try testing.expectEqual(@as(u32, 1), parsed.enterCount(.heading));
    try testing.expectEqual(@as(u32, 1), parsed.enterCount(.list));
    try testing.expectEqual(@as(u32, 1), parsed.enterCount(.block_quote));

    const text = try eventText(gpa, parsed.events);
    defer gpa.free(text);
    try testing.expect(mem.find(u8, text, "one\ntwo") != null);
    try testing.expect(mem.find(u8, text, "two spaces") != null);
}

test "footnotes: indented continuations build nested blocks and preserve blank lines" {
    const gpa = testing.allocator;
    const source =
        \\refs [^a] [^b]
        \\
        \\[^a]: one
        \\
        \\    para indent
        \\
        \\[^b]: one
        \\    - item indent
        \\    - item two
        \\
        \\[^a] [^b]
        \\
    ;
    var parsed = try parse(gpa, source, footnotes_only);
    defer parsed.deinit();
    const defs = try notes(gpa, &parsed, true);
    defer gpa.free(defs);
    try testing.expectEqual(@as(usize, 2), defs.len);
    const a_children = try directChildTags(gpa, &parsed, defs[0].index);
    defer gpa.free(a_children);
    try testing.expectEqualSlices(ElementTag, &.{ .paragraph, .paragraph }, a_children);
    const b_children = try directChildTags(gpa, &parsed, defs[1].index);
    defer gpa.free(b_children);
    try testing.expectEqualSlices(ElementTag, &.{ .paragraph, .list }, b_children);
    try testing.expectEqual(@as(u32, 2), parsed.enterCount(.list_item));

    const text = try eventText(gpa, parsed.events);
    defer gpa.free(text);
    try testing.expect(mem.find(u8, text, "para indent") != null);
    try testing.expect(mem.find(u8, text, "item indent") != null);
    try testing.expect(mem.find(u8, text, "item two") != null);
}

test "footnotes: definitions sit inside quotes and list items" {
    const gpa = testing.allocator;
    const source =
        \\> [^q]: quote def
        \\>
        \\> text [^q]
        \\
        \\- [^l]: list def
        \\
        \\[^q] [^l]
        \\
    ;
    var parsed = try parse(gpa, source, footnotes_only);
    defer parsed.deinit();
    const defs = try notes(gpa, &parsed, true);
    defer gpa.free(defs);
    try testing.expectEqual(@as(usize, 2), defs.len);
    try testing.expectEqualStrings("q", defs[0].label);
    try testing.expectEqualStrings("l", defs[1].label);
    try testing.expectEqual(ElementTag.block_quote, parentTag(&parsed, defs[0].index).?);
    try testing.expectEqual(ElementTag.list_item, parentTag(&parsed, defs[1].index).?);
    const refs = try notes(gpa, &parsed, false);
    defer gpa.free(refs);
    try testing.expectEqual(@as(usize, 3), refs.len);
}

test "footnotes: GFM extensions.txt footnote examples produce the expected events" {
    const gpa = testing.allocator;
    const fixture = @embedFile("gfm/extensions.txt");
    const examples = try loadFootnoteExamples(gpa, fixture);
    defer gpa.free(examples);
    try testing.expectEqual(@as(usize, 3), examples.len);

    {
        var parsed = try parse(gpa, examples[0].markdown, footnotes_only);
        defer parsed.deinit();
        const defs = try notes(gpa, &parsed, true);
        defer gpa.free(defs);
        const refs = try notes(gpa, &parsed, false);
        defer gpa.free(refs);
        const want_defs = [_][]const u8{
            "other-note",
            "codeblock-note",
            "1",
            "footnote",
            "unused",
        };
        const want_refs = [_][]const u8{ "1", "footnote", "other-note", "codeblock-note" };
        try testing.expectEqual(want_defs.len, defs.len);
        for (want_defs, defs) |want, note| try testing.expectEqualStrings(want, note.label);
        try testing.expectEqual(want_refs.len, refs.len);
        for (want_refs, refs) |want, note| try testing.expectEqualStrings(want, note.label);
        const fixture_text = try eventText(gpa, parsed.events);
        defer gpa.free(fixture_text);
        try testing.expect(mem.find(u8, fixture_text, "[^nope]") != null);

        const want_children = [_][]const ElementTag{
            &.{.paragraph},
            &.{.code_block},
            &.{.paragraph},
            &.{ .block_quote, .code_block, .paragraph },
            &.{.paragraph},
        };
        for (want_children, defs) |want, note| {
            const children = try directChildTags(gpa, &parsed, note.index);
            defer gpa.free(children);
            try testing.expectEqualSlices(ElementTag, want, children);
        }
        const one = try directChildTags(gpa, &parsed, defs[2].index);
        defer gpa.free(one);
        // Emphasis inside the definition body.
        try testing.expectEqual(@as(u32, 1), parsed.enterCount(.emphasis));
    }
    {
        var parsed = try parse(gpa, examples[1].markdown, footnotes_only);
        defer parsed.deinit();
        const defs = try notes(gpa, &parsed, true);
        defer gpa.free(defs);
        const refs = try notes(gpa, &parsed, false);
        defer gpa.free(refs);
        try testing.expectEqual(@as(usize, 1), defs.len);
        try testing.expectEqualStrings("a-footnote", defs[0].label);
        try testing.expectEqual(@as(usize, 3), refs.len);
        for (refs) |note| try testing.expectEqualStrings("a-footnote", note.label);
    }
    {
        var parsed = try parse(gpa, examples[2].markdown, footnotes_only);
        defer parsed.deinit();
        const defs = try notes(gpa, &parsed, true);
        defer gpa.free(defs);
        const refs = try notes(gpa, &parsed, false);
        defer gpa.free(refs);
        const label = "\"><script>alert(1)</script>";
        try testing.expectEqual(@as(usize, 1), defs.len);
        try testing.expectEqualStrings(label, defs[0].label);
        try testing.expectEqual(@as(usize, 1), refs.len);
        try testing.expectEqualStrings(label, refs[0].label);
        const html = try renderUntrustedHtml(gpa, examples[2].markdown, footnotes_only);
        defer gpa.free(html);
        try testing.expect(mem.find(u8, html, "<script") == null);
        try testing.expect(mem.find(u8, html, "&lt;script&gt;") != null);
    }
}

fn renderUntrustedHtml(
    gpa: mem.Allocator,
    source: []const u8,
    extensions: std.EnumSet(markdown.Extension),
) ![]u8 {
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try markdown.renderHtml(
        gpa,
        source,
        &output.writer,
        .{ .extensions = extensions },
        .untrusted,
    );
    return gpa.dupe(u8, output.written());
}

fn loadFootnoteExamples(gpa: mem.Allocator, fixture: []const u8) ![]MathExample {
    const fence = math_fence;
    var examples: std.ArrayList(MathExample) = .empty;
    errdefer examples.deinit(gpa);
    var in_footnotes = false;
    var position: usize = 0;
    while (nextLine(fixture, &position)) |line| {
        if (mem.startsWith(u8, line, "## ")) {
            in_footnotes = mem.startsWith(u8, line, "## Footnotes") or
                mem.startsWith(u8, line, "## When a footnote") or
                mem.startsWith(u8, line, "## Footnote reference");
            continue;
        }
        if (!in_footnotes) continue;
        if (!mem.startsWith(u8, line, fence) or
            line.len < fence.len + " example".len) continue;
        if (!mem.startsWith(u8, line[fence.len..], " example")) continue;
        const markdown_start = position;
        const markdown_end = findLine(fixture, &position, ".") orelse
            return error.FootnoteFixtureMissingSeparator;
        const html_start = position;
        const html_end = findLine(fixture, &position, fence) orelse
            return error.FootnoteFixtureMissingFence;
        try examples.append(gpa, .{
            .markdown = fixture[markdown_start..markdown_end],
            .html = fixture[html_start..html_end],
        });
    }
    return examples.toOwnedSlice(gpa);
}

test "footnotes: default options do not treat footnotes as a footnote extension" {
    const gpa = testing.allocator;
    const source = "a [^x]\n\n[^x]: def\n";
    var parsed = try parse(gpa, source, .{});
    defer parsed.deinit();
    const defs = try notes(gpa, &parsed, true);
    defer gpa.free(defs);
    const refs = try notes(gpa, &parsed, false);
    defer gpa.free(refs);
    try testing.expectEqual(@as(usize, 0), defs.len);
    try testing.expectEqual(@as(usize, 0), refs.len);
    try testing.expect(hasLink(&parsed, "def"));
}

test "footnotes: render keeps definition blocks in place and writes literal references" {
    const gpa = testing.allocator;
    const source = "text [^a]\n\n[^a]: body *em*\n";
    const html = try renderHtml(gpa, source, footnotes_only);
    defer gpa.free(html);
    try testing.expectEqualStrings(
        "<p>text [^a]</p>\n<p>body <em>em</em></p>\n",
        html,
    );
}

test "extensions: math and footnotes do not change unrelated GFM parsing" {
    const gpa = testing.allocator;
    const source = "| a | b |\n| - | - |\n| ~~x~~ | www.example.com |\n";
    const plain = try renderHtml(gpa, source, markdown.gfm);
    defer gpa.free(plain);
    const extended = try renderHtml(gpa, source, .full);
    defer gpa.free(extended);
    try testing.expectEqualStrings(plain, extended);
}

test "gfm: underscores in the last two domain segments stay literal" {
    const gpa = testing.allocator;
    const Case = struct { source: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{
            .source = "http://_.a.\n",
            .expected = "<p>http://_.a.</p>\n",
        },
        .{
            .source = "http://a_.c.\n",
            .expected = "<p>http://a_.c.</p>\n",
        },
        .{
            .source = "http://_..b\n",
            .expected = "<p><a href=\"http://_..b\">http://_..b</a></p>\n",
        },
        .{
            .source = "www._xxx.yyy.zzz\n",
            .expected = "<p><a href=\"http://www._xxx.yyy.zzz\">www._xxx.yyy.zzz</a></p>\n",
        },
    };
    for (cases) |case| {
        const html = try renderHtml(gpa, case.source, markdown.gfm);
        defer gpa.free(html);
        try testing.expectEqualStrings(case.expected, html);
    }
}

test "gfm: autolink spans stay exact after decoded NUL and entity runs" {
    const gpa = testing.allocator;
    const Case = struct {
        source: []const u8,
        links: []const markdown.Event.Span,
        text_span: markdown.Event.Span,
        text_data: []const u8,
    };
    const cases = [_]Case{
        .{
            .source = "a@b.c \x00 xmpp:a@b.c/r",
            .links = &.{ .init(0, 5), .init(8, 20) },
            .text_span = .init(5, 8),
            .text_data = " \xef\xbf\xbd ",
        },
        .{
            .source = "a@b.c &amp; xmpp:a@b.c/r",
            .links = &.{ .init(0, 5), .init(12, 24) },
            .text_span = .init(5, 12),
            .text_data = " & ",
        },
        .{
            .source = "a@b.c &amp; b@c.d",
            .links = &.{ .init(0, 5), .init(12, 17) },
            .text_span = .init(5, 12),
            .text_data = " & ",
        },
    };
    for (cases) |case| {
        var parsed = try parse(gpa, case.source, markdown.gfm);
        defer parsed.deinit();
        var links: std.ArrayList(markdown.Event.Span) = .empty;
        defer links.deinit(gpa);
        var text_found = false;
        for (parsed.events) |event| switch (event.data) {
            .enter => |element| switch (element) {
                .link => try links.append(gpa, event.span),
                else => {},
            },
            .text => |bytes| if (event.span.start == case.text_span.start) {
                try testing.expectEqual(case.text_span, event.span);
                try testing.expectEqualStrings(case.text_data, bytes);
                text_found = true;
            },
            else => {},
        };
        try testing.expectEqualSlices(markdown.Event.Span, case.links, links.items);
        for (links.items) |span| {
            try testing.expect(span.len() > 0);
            try testing.expect(span.end <= case.source.len);
        }
        try testing.expect(text_found);
    }
}
