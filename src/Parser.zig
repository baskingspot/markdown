//! The pull parser: CommonMark block structure first, then inline events over
//! borrowed source. The parser owns only its arena; the caller owns the source.

const std = @import("std");
const ArrayList = std.ArrayList;
const EnumSet = std.EnumSet;
const ArenaAllocator = std.heap.ArenaAllocator;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const block = @import("block.zig");
const Event = @import("Event.zig");
const inline_parser = @import("inline.zig");
const link_scan = @import("link_scan.zig");
const options = @import("options.zig");

pub const Extension = options.Extension;
/// The four GFM extensions, the default set.
pub const gfm = options.gfm;

const Parser = @This();
pub const Options = struct {
    /// Defaults to the four GFM extensions. Add `math` or `footnotes` to opt
    /// in; `.empty` is CommonMark.
    extensions: EnumSet(Extension) = gfm,
};
pub const InitError = Allocator.Error || error{SourceTooLong};

gpa: Allocator,
arena: ArenaAllocator,
scratch: ArenaAllocator,
tree: block.Tree,
extensions: EnumSet(Extension),
pending: ArrayList(Step),
inline_events: ?[]const Event,
inline_index: usize,
inline_lists: inline_parser.Scratch,
line_buffer: ArrayList(u8),
offset_buffer: ArrayList(u32),
reference_expansion: u64,
reference_expansion_limit: u64,

const Step = union(enum) {
    enter: block.Index,
    exit: Exit,
    event: Event,
    content: Content,
    code: CodeCursor,

    const Exit = struct {
        index: block.Index,
        element: Event.Element,
    };

    const Content = struct {
        span: Event.Span,
        data: Data,

        const Data = union(enum) {
            text: []const u8,
            html: []const u8,
        };
    };

    const CodeCursor = struct {
        first: u32,
        end: u32,
        html: bool,
        block_end: u32,
        piece: Piece = .tab,

        const Piece = enum { tab, text, newline };
    };
};

/// Run the block pass. Inline leaves are parsed on demand by `next`.
pub fn init(gpa: Allocator, source: []const u8, parser_options: Options) InitError!Parser {
    var arena: ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var tree = try block.parse(arena.allocator(), gpa, source, parser_options.extensions);
    errdefer tree.deinit(gpa);
    var pending: ArrayList(Step) = .empty;
    errdefer pending.deinit(gpa);
    if (tree.node(.root).first_child != .none) {
        try pending.append(gpa, .{ .enter = tree.node(.root).first_child });
    }
    return .{
        .gpa = gpa,
        .arena = arena,
        .scratch = .init(gpa),
        .tree = tree,
        .extensions = parser_options.extensions,
        .pending = pending,
        .inline_events = null,
        .inline_index = 0,
        .inline_lists = .{},
        .line_buffer = .empty,
        .offset_buffer = .empty,
        .reference_expansion = 0,
        .reference_expansion_limit = @max(100000, source.len),
    };
}

pub fn deinit(self: *Parser) void {
    self.inline_lists.deinit(self.gpa);
    self.pending.deinit(self.gpa);
    self.tree.deinit(self.gpa);
    self.line_buffer.deinit(self.gpa);
    self.offset_buffer.deinit(self.gpa);
    self.scratch.deinit();
    self.arena.deinit();
    self.* = undefined;
}

/// Return the next event, or null after the document ends. Event slices stay
/// valid until `deinit`; the source must stay alive and unchanged as well.
pub fn next(self: *Parser) Allocator.Error!?Event {
    while (self.inline_events != null or self.pending.items.len != 0) {
        if (self.inline_events) |events| {
            if (self.inline_index < events.len) {
                const event = events[self.inline_index];
                self.inline_index += 1;
                return event;
            }
            self.inline_events = null;
            self.inline_index = 0;
        }
        const step = self.pending.pop().?;
        switch (step) {
            .event => |event| return event,
            .content => |content| return .{
                .span = content.span,
                .data = switch (content.data) {
                    .text => |text| .{ .text = text },
                    .html => |html| .{ .html = html },
                },
            },
            .code => |cursor| {
                if (try self.nextCode(cursor)) |event| return event;
            },
            .exit => |exit| return .{
                .span = self.tree.node(exit.index).span,
                .data = .{ .exit = exit.element },
            },
            .enter => |index| {
                if (self.tree.node(index).next_sibling != .none) {
                    try self.pending.append(self.gpa, .{
                        .enter = self.tree.node(index).next_sibling,
                    });
                }
                if (self.tree.node(index).data == .removed) continue;
                return try self.enter(index);
            },
        }
    }
    return null;
}

fn enter(self: *Parser, index: block.Index) Allocator.Error!Event {
    const node = self.tree.node(index);
    if (node.data == .thematic_break) {
        return .{ .span = node.span, .data = .thematic_break };
    }
    const event_element = try self.element(index);
    try self.pending.append(self.gpa, .{ .exit = .{
        .index = index,
        .element = event_element,
    } });
    if (node.first_child != .none) {
        try self.pending.append(self.gpa, .{ .enter = node.first_child });
    } else {
        try self.queueLeaf(index);
    }
    return .{ .span = node.span, .data = .{ .enter = event_element } };
}

fn queueLeaf(self: *Parser, index: block.Index) Allocator.Error!void {
    switch (self.tree.node(index).data) {
        .paragraph => |content| try self.queueText(content),
        .heading => |heading| try self.queueText(heading.content),
        .table_cell => |cell| try self.queueTableCell(cell),
        .code_block => |code| try self.queueCode(
            code.content,
            false,
            self.tree.node(index).span.end,
        ),
        .html_block => |html| try self.queueCode(
            html.content,
            true,
            self.tree.node(index).span.end,
        ),
        else => {},
    }
}

fn queueTableCell(self: *Parser, cell: block.Cell) Allocator.Error!void {
    const content = self.tree.contentForLine(&cell.content);
    const prepared = try self.prepareTableCell(content);
    return self.queueContent(prepared);
}

fn prepareTableCell(self: *Parser, content: block.Content) Allocator.Error!block.Content {
    const raw = content.slice();
    var escaped = false;
    for (raw, 0..) |c, index| {
        if (c == '\\' and index + 1 < raw.len and raw[index + 1] == '|') {
            escaped = true;
            break;
        }
    }
    if (!escaped) return content;

    var bytes: ArrayList(u8) = .empty;
    var map: ArrayList(u32) = .empty;
    const arena = self.arena.allocator();
    const base = content.lines[0].start;
    var offset = content.start;
    while (offset < content.end) {
        // An escaped pipe maps to its backslash, so a span that starts at the
        // pipe covers both bytes, and one that ends there covers neither.
        try map.append(arena, base + offset);
        if (content.bytes[offset] == '\\' and offset + 1 < content.end and
            content.bytes[offset + 1] == '|') offset += 1;
        try bytes.append(arena, content.bytes[offset]);
        offset += 1;
    }
    try map.append(arena, base + content.end);
    return .{
        .bytes = bytes.items,
        .lines = content.lines,
        .start = 0,
        .end = @intCast(bytes.items.len),
        .source_map = map.items,
    };
}

fn queueText(self: *Parser, value: block.BlockContent) Allocator.Error!void {
    const joined = try self.tree.content(value, self.gpa, &self.line_buffer, &self.offset_buffer);
    return self.queueContent(joined);
}

fn queueContent(self: *Parser, content: block.Content) Allocator.Error!void {
    try inline_parser.parseInto(
        &self.scratch,
        self.arena.allocator(),
        self.gpa,
        &self.inline_lists,
        content,
        &self.tree.references,
        &self.tree.footnotes,
        self.extensions,
        &self.reference_expansion,
        self.reference_expansion_limit,
        &self.inline_lists.events,
    );
    const events = self.inline_lists.events.items;
    if (content.offsets != null and content.source_map == null) {
        for (events) |*event| switch (event.data) {
            .text, .math, .html => |*bytes| bytes.* = try self.keep(bytes.*, event.span),
            else => {},
        };
    }
    self.inline_events = events;
    self.inline_index = 0;
}

/// `bytes`, somewhere that lasts until `deinit`. A leaf of several lines is
/// parsed in `line_buffer`, which the next leaf overwrites. Text never crosses
/// a line there, so the source nearly always holds the same bytes.
fn keep(self: *Parser, bytes: []const u8, span: Event.Span) Allocator.Error![]const u8 {
    const buffer = self.line_buffer.items;
    const start = @intFromPtr(buffer.ptr);
    const at = @intFromPtr(bytes.ptr);
    if (at < start or at >= start + buffer.len) return bytes;
    const original = span.slice(self.tree.source);
    if (mem.eql(u8, original, bytes)) return original;
    return self.arena.allocator().dupe(u8, bytes);
}

fn queueCode(
    self: *Parser,
    content: block.BlockContent,
    html: bool,
    block_end: u32,
) Allocator.Error!void {
    if (content.count == 0) return;
    try self.pending.append(self.gpa, .{ .code = .{
        .first = content.first,
        .end = content.first + content.count,
        .html = html,
        .block_end = block_end,
    } });
}

fn nextCode(self: *Parser, initial: Step.CodeCursor) Allocator.Error!?Event {
    var cursor = initial;
    while (cursor.first < cursor.end) {
        const line = self.tree.lines[cursor.first];
        switch (cursor.piece) {
            .tab => {
                cursor.piece = .text;
                if (line.tab_spaces == 0) continue;
                try self.queueCodeContinuation(cursor);
                return .{
                    .span = .init(line.start - 1, line.start),
                    .data = if (cursor.html)
                        .{ .html = "   "[0..line.tab_spaces] }
                    else
                        .{ .text = "   "[0..line.tab_spaces] },
                };
            },
            .text => {
                cursor.piece = .newline;
                if (line.end == line.start) continue;
                const bytes = try link_scan.replaceNul(
                    self.arena.allocator(),
                    self.tree.source[line.start..line.end],
                );
                try self.queueCodeContinuation(cursor);
                return .{
                    .span = .init(line.start, line.end),
                    .data = if (cursor.html) .{ .html = bytes } else .{ .text = bytes },
                };
            },
            .newline => {
                cursor.first += 1;
                cursor.piece = .tab;
                if (!line.newline) continue;
                try self.queueCodeContinuation(cursor);
                const source_end = line.end + line.ending;
                return .{
                    .span = .init(
                        line.end,
                        if (source_end > cursor.block_end) line.end else source_end,
                    ),
                    .data = if (cursor.html) .{ .html = "\n" } else .{ .text = "\n" },
                };
            },
        }
    }
    return null;
}

fn queueCodeContinuation(self: *Parser, cursor: Step.CodeCursor) Allocator.Error!void {
    if (cursor.first == cursor.end) return;
    try self.pending.append(self.gpa, .{ .code = cursor });
}

fn element(self: *Parser, index: block.Index) Allocator.Error!Event.Element {
    const node = self.tree.node(index);
    return switch (node.data) {
        .block_quote => .block_quote,
        .list => |list| .{ .list = .{ .kind = list.kind, .spacing = list.spacing } },
        .item => |item| .{ .list_item = .{ .task = item.task } },
        .paragraph => .{ .paragraph = self.paragraphSpacing(index) },
        .heading => |heading| .{ .heading = .{ .level = heading.level } },
        .code_block => |code| .{ .code_block = try self.codeBlock(code) },
        .html_block => .html_block,
        .footnote_definition => |note| .{ .footnote_definition = .{ .label = note.label } },
        .table => |table| .{ .table = .{ .alignments = table.alignments } },
        .table_head => .table_head,
        .table_body => .table_body,
        .table_row => .table_row,
        .table_cell => |cell| .{ .table_cell = .{
            .kind = if (self.tree.node(self.tree.node(node.parent).parent).data == .table_head)
                .header
            else
                .data,
            .alignment = self.tree.node(
                self.tree.node(self.tree.node(node.parent).parent).parent,
            ).data.table.alignments[cell.column],
        } },
        else => unreachable,
    };
}

fn paragraphSpacing(self: *Parser, index: block.Index) Event.Spacing {
    const item = self.tree.node(index).parent;
    if (self.tree.node(item).data != .item) return .loose;
    const list = self.tree.node(item).parent;
    return self.tree.node(list).data.list.spacing;
}

fn codeBlock(self: *Parser, code: block.Code) Allocator.Error!Event.CodeBlock {
    return switch (code.kind) {
        .indented => .indented,
        .fenced => blk: {
            const raw = mem.trim(
                u8,
                self.tree.source[code.info.start..code.info.end],
                " \t\n",
            );
            break :blk .{ .fenced = try link_scan.decode(self.arena.allocator(), raw) };
        },
    };
}

test "pull events nest and finish" {
    var parser: Parser = try .init(testing.allocator, "# head\n\n- one\n- two\n", .{});
    defer parser.deinit();
    var depth: u32 = 0;
    var events: u32 = 0;
    while (try parser.next()) |event| {
        events += 1;
        switch (event.data) {
            .enter => depth += 1,
            .exit => depth -= 1,
            else => {},
        }
    }
    try testing.expectEqual(@as(u32, 0), depth);
    try testing.expect(events > 10);
    try testing.expectEqual(@as(?Event, null), try parser.next());
}

test "siblings stay in source order at every depth" {
    var parser: Parser = try .init(
        testing.allocator,
        "# A *b*\n\n> - one\n> - two `c`\n\n***\n",
        .{},
    );
    defer parser.deinit();
    const first = (try parser.next()).?;
    try testing.expect(first.data.enter == .heading);
    var saw_one = false;
    var saw_two = false;
    var saw_quote = false;
    var last = first;
    while (try parser.next()) |event| {
        if (event.data == .enter and event.data.enter == .block_quote) saw_quote = true;
        if (event.data == .text and mem.eql(u8, event.data.text, "one")) {
            try testing.expect(!saw_two);
            saw_one = true;
        }
        if (event.data == .text and mem.eql(u8, event.data.text, "two ")) saw_two = true;
        last = event;
    }
    try testing.expect(saw_quote);
    try testing.expect(saw_one);
    try testing.expect(saw_two);
    try testing.expect(last.data == .thematic_break);
}

test "the parser can move after init" {
    const original: Parser = try .init(testing.allocator, "text\n", .{});
    var moved = original;
    defer moved.deinit();
    const first = (try moved.next()).?;
    try testing.expect(first.data == .enter);
    try testing.expect(first.data.enter == .paragraph);
}

test "emphasis spans use only the delimiters that formed the element" {
    const Case = struct {
        source: []const u8,
        strong: bool,
        start: u32,
        end: u32,
    };
    const cases = [_]Case{
        .{ .source = "**foo*", .strong = false, .start = 1, .end = 6 },
        .{ .source = "***foo***", .strong = true, .start = 1, .end = 8 },
        .{ .source = "*foo***", .strong = false, .start = 0, .end = 5 },
    };
    for (cases) |case| {
        var parser: Parser = try .init(testing.allocator, case.source, .{});
        defer parser.deinit();
        var found = false;
        while (try parser.next()) |event| {
            if (event.data != .enter) continue;
            const matches = if (case.strong)
                event.data.enter == .strong
            else
                event.data.enter == .emphasis;
            if (!matches) continue;
            try testing.expectEqual(Event.Span.init(case.start, case.end), event.span);
            found = true;
        }
        try testing.expect(found);
    }
}

test "table and HTML block spans include their source prefixes and delimiters" {
    var table: Parser = try .init(testing.allocator, "| a | b |\n|---|:-:|\n| 1 |\n", .{});
    defer table.deinit();
    var head_seen = false;
    var row_seen = false;
    while (try table.next()) |event| {
        if (event.data != .enter) continue;
        if (event.data.enter == .table_head) {
            try testing.expectEqual(Event.Span.init(0, 9), event.span);
            head_seen = true;
        }
        if (event.data.enter == .table_row and !row_seen) {
            try testing.expectEqual(Event.Span.init(0, 9), event.span);
            row_seen = true;
        }
    }
    try testing.expect(head_seen and row_seen);

    var html: Parser = try .init(testing.allocator, ">  <div>", .{});
    defer html.deinit();
    var block_seen = false;
    var chunk_seen = false;
    while (try html.next()) |event| {
        if (event.data == .enter and event.data.enter == .html_block) {
            try testing.expectEqual(Event.Span.init(2, 8), event.span);
            block_seen = true;
        }
        if (event.data == .html and !chunk_seen) {
            try testing.expectEqual(Event.Span.init(2, 8), event.span);
            chunk_seen = true;
        }
    }
    try testing.expect(block_seen and chunk_seen);
}

test "code line endings have source spans and decoded text keeps its pieces" {
    var code: Parser = try .init(testing.allocator, "```zig\nx\n```\n", .{});
    defer code.deinit();
    var newline_seen = false;
    while (try code.next()) |event| {
        if (event.data == .text and mem.eql(u8, event.data.text, "\n")) {
            try testing.expectEqual(Event.Span.init(8, 9), event.span);
            newline_seen = true;
        }
    }
    try testing.expect(newline_seen);

    var text: Parser = try .init(testing.allocator, "&amp;x\\*y", .{});
    defer text.deinit();
    const Expected = struct { span: Event.Span, bytes: []const u8 };
    const expected = [_]Expected{
        .{ .span = .init(0, 5), .bytes = "&" },
        .{ .span = .init(5, 6), .bytes = "x" },
        .{ .span = .init(6, 8), .bytes = "*" },
        .{ .span = .init(8, 9), .bytes = "y" },
    };
    var index: usize = 0;
    while (try text.next()) |event| {
        if (event.data != .text) continue;
        try testing.expect(index < expected.len);
        try testing.expectEqual(expected[index].span, event.span);
        try testing.expectEqualStrings(expected[index].bytes, event.data.text);
        index += 1;
    }
    try testing.expectEqual(expected.len, index);
}

test "an event's strings outlive the events after it" {
    const gpa = testing.allocator;
    const sources = [_][]const u8{
        "a\nb\n\nc\nd\n",
        "a\r\n\r\nb",
        "> a *b\n> c* `d\n> e` <f\n> g>\n\n> h [i\n> j](/k\n> 'l') &amp; \\*\n\n> m\n> n\n",
        "a\\|b | c\n-|-\n`x\\|y` | z\n*q* | r\n",
        "- a\n\tb@c.d\n- e\n  f\n",
    };
    for (sources) |source| {
        var parser: Parser = try .init(gpa, source, .{});
        defer parser.deinit();
        // What each event said when it arrived, next to the event itself.
        var copies: ArenaAllocator = .init(gpa);
        defer copies.deinit();
        const arena = copies.allocator();
        var events: ArrayList(Event) = .empty;
        var early: ArrayList([]const u8) = .empty;
        while (try parser.next()) |event| {
            try events.append(arena, event);
            try early.append(arena, try arena.dupe(u8, eventString(event)));
        }
        for (events.items, early.items) |event, want| {
            try testing.expectEqualStrings(want, eventString(event));
        }
    }
}

fn eventString(event: Event) []const u8 {
    return switch (event.data) {
        .text, .html => |bytes| bytes,
        .enter, .exit => |opened| switch (opened) {
            .link, .image => |link| link.destination,
            .code_block => |code| if (code == .fenced) code.fenced else "",
            else => "",
        },
        else => "",
    };
}

test "a span covers the backslash of an escaped pipe" {
    const source = "a|b\n-|-\n\\|x*y*\\||`\\|`\n";
    var parser: Parser = try .init(testing.allocator, source, .{});
    defer parser.deinit();
    const Want = struct { u32, u32, []const u8 };
    const wants = [_]Want{
        .{ 0, 1, "a" },   .{ 2, 3, "b" },   .{ 8, 11, "|x" },
        .{ 12, 13, "y" }, .{ 14, 16, "|" }, .{ 18, 20, "|" },
    };
    var index: usize = 0;
    while (try parser.next()) |event| {
        if (event.data != .text) continue;
        const start, const end, const text = wants[index];
        try testing.expectEqual(Event.Span.init(start, end), event.span);
        try testing.expectEqualStrings(text, event.data.text);
        index += 1;
    }
    try testing.expectEqual(wants.len, index);
}

test "multiline reference definitions remain available to links" {
    const source = "[a]:\n  /url\n  \"title\"\n\n[a]\n";
    var parser: Parser = try .init(testing.allocator, source, .{});
    defer parser.deinit();
    var saw_link = false;
    var saw_text = false;
    while (try parser.next()) |event| {
        switch (event.data) {
            .enter => |opened| if (opened == .link) {
                try testing.expectEqualStrings("/url", opened.link.destination);
                try testing.expectEqualStrings("title", opened.link.title.?);
                saw_link = true;
            },
            .text => |bytes| {
                if (mem.eql(u8, bytes, "a")) saw_text = true;
            },
            else => {},
        }
    }
    try testing.expect(saw_link);
    try testing.expect(saw_text);
}

test "empty paragraph content from a table header still finalizes" {
    const source = "| a | b |\n| - | - |\n";
    var parser: Parser = try .init(testing.allocator, source, .{});
    defer parser.deinit();
    var saw_table = false;
    while (try parser.next()) |event| {
        if (event.data == .enter and event.data.enter == .table) saw_table = true;
    }
    try testing.expect(saw_table);
}

test "split-tab code prefixes keep their expanded spaces" {
    const source = "-   \tfoo\n";
    var parser: Parser = try .init(testing.allocator, source, .{});
    defer parser.deinit();
    var in_code = false;
    var text: ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    while (try parser.next()) |event| switch (event.data) {
        .enter => |opened| if (opened == .code_block) {
            in_code = true;
        },
        .exit => |opened| if (opened == .code_block) {
            in_code = false;
        },
        .text => |bytes| if (in_code) try text.appendSlice(testing.allocator, bytes),
        else => {},
    };
    try testing.expectEqualStrings("  foo\n", text.items);
}
