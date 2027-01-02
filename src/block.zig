//! CommonMark phase 1: lines and container prefixes in, a private block tree
//! out. Inline content stays raw until every link reference definition is known.

const std = @import("std");
const ArrayList = std.ArrayList;
const ascii = std.ascii;
const assert = std.debug.assert;
const EnumSet = std.EnumSet;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Event = @import("Event.zig");
const html_scan = @import("html_scan.zig");
const link_scan = @import("link_scan.zig");
const options = @import("options.zig");

pub const Extension = options.Extension;

pub const Extensions = EnumSet(Extension);
pub const Span = Event.Span;

/// Normalized footnote labels that have a definition. The key and value are
/// the same arena-owned normalized label.
pub const Footnotes = std.StringHashMapUnmanaged([]const u8);

// Matches cmark-gfm's amplification bound for cells absent from short rows.
const max_autocompleted_cells: u32 = 0x80000;
pub const Index = enum(u32) {
    root = 0,
    none = math.maxInt(u32),
    _,
};

/// One source line after its block prefixes. `ending` is the original line
/// ending length. `tab_spaces` is the 0 to 3 spaces left by a split tab.
pub const Line = struct {
    start: u32,
    end: u32,
    ending: u8,
    tab_spaces: u8,
    newline: bool,
};

/// A contiguous run in the document's line list, plus the bytes an inline
/// pass needs. `bytes` borrows the source or a caller-owned join buffer.
pub const Content = struct {
    bytes: []const u8,
    lines: []const Line,
    start: u32,
    end: u32,
    offsets: ?[]const u32 = null,
    source_map: ?[]const u32 = null,

    pub fn slice(self: *const Content) []const u8 {
        return self.bytes[self.start..self.end];
    }

    pub fn span(self: *const Content, start: u32, end: u32) Span {
        assert(start >= self.start);
        assert(start <= self.end);
        assert(end >= start);
        assert(end <= self.end);
        if (start == end) {
            const at = self.sourceAt(start, true);
            return .init(at, at);
        }
        return .init(self.sourceAt(start, false), self.sourceAt(end, true));
    }

    fn sourceAt(self: *const Content, offset: u32, end: bool) u32 {
        if (self.source_map) |map| return map[offset];
        if (self.offsets) |offsets| {
            if (self.lines.len == 0) return 0;
            var low: usize = 0;
            var high: usize = self.lines.len;
            while (low < high) {
                const middle = (low + high + 1) / 2;
                if (offsets[middle] <= offset) low = middle else high = middle - 1;
            }
            var index = low;
            if (!end and index + 1 < self.lines.len and offset == offsets[index + 1]) index += 1;
            const line = self.lines[index];
            const text_len = line.end - line.start;
            const relative = offset - offsets[index];
            if (relative < line.tab_spaces) return line.start - 1;
            const text_relative = relative - line.tab_spaces;
            if (end and text_relative == text_len) return line.end;
            if (end and text_relative > text_len) return line.end + line.ending;
            return line.start + text_relative;
        }
        if (self.lines.len == 1 and self.lines[0].tab_spaces == 0) {
            const line = self.lines[0];
            const text_len = line.end - line.start;
            const line_len = text_len + @as(u32, if (line.newline) 1 else 0);
            if (offset <= line_len) {
                if (end and offset == text_len) return line.end;
                if (end and offset > text_len) return line.end + line.ending;
                return line.start + offset;
            }
            return line.end + line.ending;
        }
        var output: u32 = 0;
        for (self.lines) |line| {
            const text_len = line.end - line.start;
            const line_len = line.tab_spaces + text_len + @as(u32, if (line.newline) 1 else 0);
            if (offset <= output + line_len) {
                const relative = offset - output;
                if (relative < line.tab_spaces) return line.start - 1;
                const text_relative = relative - line.tab_spaces;
                if (end and text_relative == text_len) return line.end;
                if (end and text_relative > text_len) return line.end + line.ending;
                return line.start + text_relative;
            }
            output += line_len;
        }
        if (self.lines.len == 0) return 0;
        const last = self.lines[self.lines.len - 1];
        return last.end + last.ending;
    }
};

pub const Tree = struct {
    source: []const u8,
    nodes: []Node,
    lines: []Line,
    nodes_allocation: []Node,
    lines_allocation: []Line,
    references: std.StringHashMapUnmanaged(Reference),
    footnotes: Footnotes,

    pub fn deinit(self: *Tree, gpa: Allocator) void {
        if (self.nodes_allocation.len != 0) gpa.free(self.nodes_allocation);
        if (self.lines_allocation.len != 0) gpa.free(self.lines_allocation);
        self.* = undefined;
    }

    pub fn node(self: *const Tree, index: Index) *const Node {
        return &self.nodes[@backingInt(index)];
    }

    pub fn contentForLine(self: *const Tree, line: *const Line) Content {
        return .{
            .bytes = self.source[line.start..line.end],
            .lines = line[0..1],
            .start = 0,
            .end = line.end - line.start,
        };
    }

    pub fn content(
        self: *const Tree,
        value: BlockContent,
        gpa: Allocator,
        buffer: *ArrayList(u8),
        offsets: *ArrayList(u32),
    ) Allocator.Error!Content {
        const lines = self.lines[value.first .. value.first + value.count];
        if (lines.len == 1 and lines[0].tab_spaces == 0 and
            directSourceLine(self.source, lines[0]))
        {
            return .{
                .bytes = sourceLineBytes(self.source, lines[0]),
                .lines = lines,
                .start = 0,
                .end = lines[0].end - lines[0].start + lines[0].ending,
            };
        }
        buffer.clearRetainingCapacity();
        offsets.clearRetainingCapacity();
        try offsets.append(gpa, 0);
        for (lines) |line| {
            try buffer.appendSlice(gpa, "   "[0..line.tab_spaces]);
            try buffer.appendSlice(gpa, self.source[line.start..line.end]);
            if (line.newline) try buffer.append(gpa, '\n');
            try offsets.append(gpa, @intCast(buffer.items.len));
        }
        return .{
            .bytes = buffer.items,
            .lines = lines,
            .start = 0,
            .end = @intCast(buffer.items.len),
            .offsets = offsets.items,
        };
    }
};

pub const BlockContent = struct {
    first: u32,
    count: u32,
};

pub const Reference = struct {
    destination: []const u8,
    title: ?[]const u8,
};

pub const Node = struct {
    span: Span,
    parent: Index,
    first_child: Index,
    last_child: Index,
    next_sibling: Index,
    data: Data,
    open: bool,
    last_line_blank: bool,
    last_line_checked: bool,
};

pub const Data = union(enum) {
    document,
    block_quote,
    list: List,
    item: Item,
    paragraph: BlockContent,
    heading: Heading,
    thematic_break,
    code_block: Code,
    html_block: Html,
    table: Table,
    table_head,
    table_body,
    table_row,
    table_cell: Cell,
    footnote_definition: Footnote,
    /// A paragraph with nothing left in it: it held only link definitions, or
    /// a table took its one line. It makes no events, but it stays in the tree,
    /// because a blank line between definitions and a block makes a list loose.
    removed,
};

comptime {
    assert(@sizeOf(Node) == 80);
    assert(@sizeOf(Line) == 12);
}

pub const List = struct {
    kind: Event.List.Kind,
    bullet: u8,
    delimiter: u8,
    spacing: Event.Spacing,
};

pub const Item = struct {
    marker_offset: u32,
    padding: u32,
    task: ?Event.Task,
};

pub const Heading = struct {
    level: u3,
    content: BlockContent,
};

pub const Code = struct {
    kind: Kind,
    info: Line,
    content: BlockContent,
    opening_line: u32,

    pub const Kind = union(enum) {
        indented,
        fenced: Fence,
    };

    pub const Fence = struct {
        character: u8,
        length: u32,
        offset: u32,
    };
};

pub const Html = struct {
    kind: html_scan.BlockKind,
    content: BlockContent,
};

pub const Table = struct {
    alignments: []const Event.Alignment,
    rows: u32 = 0,
    nonempty_cells: u32 = 0,
};

pub const Cell = struct {
    column: u16,
    content: Line,
};

pub const Footnote = struct {
    label: []const u8,
    /// A later definition with the same label is consumed, then removed.
    duplicate: bool = false,
};

const SourceLine = struct {
    start: u32,
    end: u32,
    end_with_ending: u32,

    fn endingLength(self: SourceLine) u8 {
        return @intCast(self.end_with_ending - self.end);
    }
};

const Cursor = struct {
    source: []const u8,
    line: SourceLine,
    offset: u32,
    column: u32,
    first_nonspace: u32,
    first_nonspace_column: u32,
    indent: u32,
    blank: bool,
    thematic_start_min: u32,
    partially_consumed_tab: bool,

    fn init(source: []const u8, line: SourceLine) Cursor {
        var cursor: Cursor = .{
            .source = source,
            .line = line,
            .offset = line.start,
            .column = 0,
            .first_nonspace = line.start,
            .first_nonspace_column = 0,
            .indent = 0,
            .blank = false,
            .thematic_start_min = line.start,
            .partially_consumed_tab = false,
        };
        cursor.findFirstNonspace();
        return cursor;
    }

    fn peek(self: *const Cursor, at: u32) u8 {
        return if (at < self.line.end) self.source[at] else 0;
    }

    fn findFirstNonspace(self: *Cursor) void {
        if (self.first_nonspace <= self.offset) {
            var at = self.offset;
            var column = self.column;
            while (at < self.line.end) {
                switch (self.source[at]) {
                    ' ' => {
                        at += 1;
                        column += 1;
                    },
                    '\t' => {
                        at += 1;
                        column += 4 - (column % 4);
                    },
                    else => break,
                }
            }
            self.first_nonspace = at;
            self.first_nonspace_column = column;
        }
        self.indent = self.first_nonspace_column - self.column;
        self.blank = self.first_nonspace == self.line.end;
    }

    const Unit = enum { bytes, columns };

    fn advance(self: *Cursor, count: u32, unit: Unit) void {
        var remaining = count;
        while (remaining != 0 and self.offset < self.line.end) {
            if (self.peek(self.offset) == '\t') {
                const tab_width = 4 - (self.column % 4);
                if (unit == .columns) {
                    const step = @min(remaining, tab_width);
                    self.partially_consumed_tab = tab_width > remaining;
                    self.column += step;
                    if (!self.partially_consumed_tab) self.offset += 1;
                    remaining -= step;
                } else {
                    self.partially_consumed_tab = false;
                    self.column += tab_width;
                    self.offset += 1;
                    remaining -= 1;
                }
            } else {
                self.partially_consumed_tab = false;
                self.offset += 1;
                self.column += 1;
                remaining -= 1;
            }
        }
        self.findFirstNonspace();
    }

    const Remaining = struct {
        text: []const u8,
        source_start: u32,
        prefix_spaces: u8,
    };

    fn takeRemaining(self: *Cursor) Remaining {
        var prefix_spaces: u8 = 0;
        if (self.partially_consumed_tab) {
            prefix_spaces = @intCast(4 - (self.column % 4));
            self.offset += 1;
            self.partially_consumed_tab = false;
        }
        return .{
            .text = self.source[self.offset..self.line.end],
            .source_start = self.offset,
            .prefix_spaces = prefix_spaces,
        };
    }
};

const Parser = struct {
    arena: Allocator,
    gpa: Allocator,
    source: []const u8,
    extensions: Extensions,
    nodes: ArrayList(Node) = .empty,
    lines: ArrayList(Line) = .empty,
    stack: ArrayList(Index) = .empty,
    references: std.StringHashMapUnmanaged(Reference) = .empty,
    footnotes: Footnotes = .empty,
    cells: ArrayList(CellRange) = .empty,
    cell_lines: ArrayList(Line) = .empty,
    position: u32 = 0,
    line_number: u32 = 0,
    line_end: u32 = 0,
    /// First item that consumed a blank remainder on the last line, but only
    /// if every open block continued. Such a line leaves the stack intact.
    blank_item: Index = .none,

    fn current(self: *const Parser) Index {
        return self.stack.items[self.stack.items.len - 1];
    }

    fn node(self: *Parser, index: Index) *Node {
        return &self.nodes.items[@backingInt(index)];
    }

    fn nextLine(self: *Parser) ?SourceLine {
        if (self.position >= self.source.len) return null;
        const start = self.position;
        var i = start;
        while (i < self.source.len and self.source[i] != '\n' and self.source[i] != '\r') i += 1;
        const end = i;
        if (i < self.source.len) {
            if (self.source[i] == '\r') {
                i += 1;
                if (i < self.source.len and self.source[i] == '\n') i += 1;
            } else {
                i += 1;
            }
        }
        self.position = @intCast(i);
        return .{ .start = start, .end = end, .end_with_ending = @intCast(i) };
    }

    fn processLine(self: *Parser, line: SourceLine) Allocator.Error!void {
        var cursor: Cursor = .init(self.source, line);
        if (self.line_number == 0 and line.start == 0 and line.end >= 3 and
            mem.eql(u8, self.source[0..3], "\xef\xbb\xbf"))
        {
            cursor.offset = 3;
            cursor.findFirstNonspace();
        }
        self.line_number += 1;
        self.line_end = line.end;
        const matched = try self.checkOpenBlocks(&cursor);
        const repeat_blank = matched.blank_item != .none and matched.blank_item == self.blank_item;
        self.blank_item = matched.blank_item;
        if (matched.stop) return;
        const old_current = self.current();
        var container = matched.index;
        try self.openNewBlocks(&container, &cursor, matched.all);
        // A repeat leaves the same marks, but code and HTML still need the line.
        if (!repeat_blank) self.markBlankLines(container, cursor.blank);
        try self.addText(container, matched.index, old_current, cursor.blank, &cursor);
    }

    const Matched = struct { index: Index, all: bool, stop: bool, blank_item: Index = .none };

    fn checkOpenBlocks(self: *Parser, cursor: *Cursor) Allocator.Error!Matched {
        var blank_item: Index = .none;
        var depth: usize = 1;
        while (depth < self.stack.items.len) : (depth += 1) {
            const index = self.stack.items[depth];
            const action = try self.continueBlock(index, cursor);
            switch (action) {
                .stop => return .{ .index = self.current(), .all = false, .stop = true },
                .no => return .{
                    .index = self.stack.items[depth - 1],
                    .all = false,
                    .stop = false,
                },
                .yes => {},
            }
            // Match quote markers and indentation first. Once an item consumes
            // the rest, all descendants see the same empty input as last time.
            if (cursor.blank and blank_item == .none and self.node(index).data == .item) {
                blank_item = index;
                if (index == self.blank_item) break;
            }
        }
        return .{ .index = self.current(), .all = true, .stop = false, .blank_item = blank_item };
    }

    const Continuation = enum { yes, no, stop };

    fn continueBlock(self: *Parser, index: Index, cursor: *Cursor) Allocator.Error!Continuation {
        return switch (self.node(index).data) {
            .document, .list, .table_head => .yes,
            .table, .table_body => if (cursor.blank) .no else .yes,
            .block_quote => if (consumeBlockQuote(cursor)) .yes else .no,
            .item => |item| self.continueItem(index, item, cursor),
            .paragraph => if (cursor.blank) .no else .yes,
            .heading, .thematic_break, .table_row, .table_cell, .removed => .no,
            .code_block => |code| self.continueCode(index, code, cursor),
            .html_block => |html| if (@backingInt(html.kind) <= 5 or !cursor.blank) .yes else .no,
            .footnote_definition => self.continueFootnote(cursor),
        };
    }

    fn continueFootnote(self: *Parser, cursor: *Cursor) Continuation {
        _ = self;
        if (cursor.indent >= 4) {
            cursor.advance(4, .columns);
            return .yes;
        }
        if (cursor.blank) return .yes;
        return .no;
    }

    fn continueItem(self: *Parser, index: Index, item: Item, cursor: *Cursor) Continuation {
        const item_node = self.node(index);
        if (cursor.blank) {
            if (item_node.first_child == .none) return .no;
            cursor.advance(cursor.first_nonspace - cursor.offset, .bytes);
            return .yes;
        }
        const required = item.marker_offset + item.padding;
        if (cursor.indent >= required) {
            cursor.advance(required, .columns);
            return .yes;
        }
        return .no;
    }

    fn continueCode(
        self: *Parser,
        index: Index,
        code: Code,
        cursor: *Cursor,
    ) Allocator.Error!Continuation {
        switch (code.kind) {
            .indented => {
                if (cursor.indent >= 4) {
                    cursor.advance(4, .columns);
                    return .yes;
                }
                if (cursor.blank) {
                    cursor.advance(cursor.first_nonspace - cursor.offset, .bytes);
                    return .yes;
                }
                return .no;
            },
            .fenced => |fence| {
                if (cursor.indent <= 3 and cursor.peek(cursor.first_nonspace) == fence.character) {
                    const run = fenceRun(
                        cursor.source[cursor.first_nonspace..cursor.line.end],
                        fence.character,
                    );
                    if (run >= fence.length and onlySpacesTabs(
                        cursor.source[cursor.first_nonspace + run .. cursor.line.end],
                    )) {
                        self.node(index).span.end = cursor.line.end;
                        try self.closeToParent(index);
                        return .stop;
                    }
                }
                var remaining = fence.offset;
                while (remaining != 0 and
                    (cursor.peek(cursor.offset) == ' ' or cursor.peek(cursor.offset) == '\t'))
                {
                    cursor.advance(1, .columns);
                    remaining -= 1;
                }
                return .yes;
            },
        }
    }

    fn openNewBlocks(
        self: *Parser,
        container: *Index,
        cursor: *Cursor,
        all_matched: bool,
    ) Allocator.Error!void {
        var maybe_lazy = self.node(self.current()).data == .paragraph;
        while (self.node(container.*).data != .code_block and
            self.node(container.*).data != .html_block)
        {
            cursor.findFirstNonspace();
            const indented = cursor.indent >= 4;
            const first = cursor.peek(cursor.first_nonspace);
            if (!indented and first == '>') {
                try self.startBlockQuote(container, cursor);
            } else if (!indented and first == '#' and try self.startAtxHeading(container, cursor)) {
                // The heading consumed the line.
            } else if (!indented and (first == '`' or first == '~') and
                try self.startFencedCode(container, cursor))
            {
                // The fence consumed the opening line.
            } else if (!indented and first == '<' and try self.startHtml(container, cursor)) {
                // The HTML block consumed the opening line.
            } else if (!indented and self.extensions.contains(.footnotes) and
                try self.startFootnote(container, cursor))
            {
                // The definition consumed the marker and its leading spaces.
            } else if (!indented and self.node(container.*).data == .paragraph) {
                const paragraph_index = container.*;
                if (!try self.startSetext(container, cursor, all_matched)) {
                    if (self.node(paragraph_index).data == .removed) break;
                    if (!try self.startThematicOrList(
                        container,
                        cursor,
                        all_matched,
                        maybe_lazy,
                    )) break;
                }
            } else if (!try self.startThematicOrList(container, cursor, all_matched, maybe_lazy)) {
                if (indented and !maybe_lazy and !cursor.blank) {
                    try self.startIndentedCode(container, cursor);
                } else {
                    break;
                }
            }
            if (acceptsLines(self.node(container.*).data)) break;
            maybe_lazy = false;
        }
    }

    fn startFootnote(self: *Parser, container: *Index, cursor: *Cursor) Allocator.Error!bool {
        const line = cursor.source[cursor.first_nonspace..cursor.line.end];
        if (line.len < 4 or line[0] != '[' or line[1] != '^') return false;
        var close: usize = 2;
        while (close < line.len and line[close] != ']') close += 1;
        if (close >= line.len or close + 1 >= line.len or line[close + 1] != ':') return false;
        const raw_label = line[2..close];
        if (!link_scan.footnoteLabelValid(raw_label)) return false;
        const start = cursor.first_nonspace;
        var content = close + 2;
        while (content < line.len and (line[content] == ' ' or line[content] == '\t')) content += 1;
        const normalized = try link_scan.normalizeLabel(self.arena, raw_label);
        const duplicate = self.footnotes.contains(normalized);
        if (!duplicate) try self.footnotes.put(self.arena, normalized, normalized);
        cursor.advance(start + @as(u32, @intCast(content)) - cursor.offset, .bytes);
        container.* = try self.addChild(container.*, .{ .footnote_definition = .{
            .label = normalized,
            .duplicate = duplicate,
        } }, start);
        return true;
    }

    fn startBlockQuote(self: *Parser, container: *Index, cursor: *Cursor) Allocator.Error!void {
        const start = cursor.first_nonspace;
        cursor.advance(cursor.first_nonspace + 1 - cursor.offset, .bytes);
        if (cursor.peek(cursor.offset) == ' ' or cursor.peek(cursor.offset) == '\t') {
            cursor.advance(1, .columns);
        }
        container.* = try self.addChild(container.*, .block_quote, start);
    }

    fn startAtxHeading(self: *Parser, container: *Index, cursor: *Cursor) Allocator.Error!bool {
        const start = cursor.first_nonspace;
        const run = fenceRun(cursor.source[start..cursor.line.end], '#');
        if (run == 0 or run > 6) return false;
        const after = start + run;
        if (after < cursor.line.end and
            cursor.source[after] != ' ' and cursor.source[after] != '\t') return false;
        cursor.advance(after - cursor.offset, .bytes);
        container.* = try self.addChild(container.*, .{ .heading = .{
            .level = @intCast(run),
            .content = .{ .first = 0, .count = 0 },
        } }, start);
        return true;
    }

    fn startFencedCode(self: *Parser, container: *Index, cursor: *Cursor) Allocator.Error!bool {
        const start = cursor.first_nonspace;
        const character = cursor.source[start];
        const run = fenceRun(cursor.source[start..cursor.line.end], character);
        if (run < 3) return false;
        const info_start = start + run;
        if (character == '`' and
            mem.findScalar(u8, cursor.source[info_start..cursor.line.end], '`') != null)
        {
            return false;
        }
        const fence_offset = cursor.first_nonspace_column - cursor.column;
        cursor.advance(info_start - cursor.offset, .bytes);
        container.* = try self.addChild(container.*, .{ .code_block = .{
            .kind = .{ .fenced = .{
                .character = character,
                .length = run,
                .offset = fence_offset,
            } },
            .info = .{
                .start = info_start,
                .end = cursor.line.end,
                .ending = cursor.line.endingLength(),
                .tab_spaces = 0,
                .newline = true,
            },
            .content = .{ .first = @intCast(self.lines.items.len), .count = 0 },
            .opening_line = cursor.line.start,
        } }, start);
        return true;
    }

    fn startHtml(self: *Parser, container: *Index, cursor: *Cursor) Allocator.Error!bool {
        const line = cursor.source[cursor.first_nonspace..cursor.line.end];
        const kind = html_scan.blockStart(line) orelse return false;
        if (kind == .complete_tag and self.node(self.current()).data == .paragraph) return false;
        container.* = try self.addChild(container.*, .{ .html_block = .{
            .kind = kind,
            .content = .{ .first = @intCast(self.lines.items.len), .count = 0 },
        } }, cursor.offset);
        return true;
    }

    fn startSetext(
        self: *Parser,
        container: *Index,
        cursor: *Cursor,
        all_matched: bool,
    ) Allocator.Error!bool {
        if (!all_matched) return false;
        const level = setextLevel(
            cursor.source[cursor.first_nonspace..cursor.line.end],
        ) orelse return false;
        const index = container.*;
        try self.closeToParent(index);
        if (self.node(index).data == .removed) {
            container.* = self.current();
            return false;
        }
        const content = self.node(index).data.paragraph;
        self.node(index).data = .{ .heading = .{ .level = level, .content = content } };
        self.node(index).span.end = cursor.line.end;
        cursor.offset = cursor.line.end;
        container.* = index;
        return true;
    }

    fn startThematicOrList(
        self: *Parser,
        container: *Index,
        cursor: *Cursor,
        all_matched: bool,
        maybe_lazy: bool,
    ) Allocator.Error!bool {
        cursor.findFirstNonspace();
        const indented = cursor.indent >= 4;
        if (!indented and !(self.node(container.*).data == .paragraph and !all_matched) and
            thematicBreak(cursor))
        {
            container.* = try self.addChild(container.*, .thematic_break, cursor.first_nonspace);
            cursor.offset = cursor.line.end;
            return true;
        }
        if ((!indented or self.node(container.*).data == .list) and cursor.indent < 4) {
            if (listMarker(cursor, self.node(container.*).data == .paragraph)) |marker| {
                try self.startListItem(container, cursor, marker);
                return true;
            }
        }
        if (indented and !maybe_lazy and !cursor.blank) {
            try self.startIndentedCode(container, cursor);
            return true;
        }
        if (self.extensions.contains(.tables)) {
            return self.startTable(container, cursor);
        }
        return false;
    }

    fn startTable(self: *Parser, container: *Index, cursor: *Cursor) Allocator.Error!bool {
        return switch (self.node(container.*).data) {
            .paragraph => self.startTableHeader(container, cursor),
            .table, .table_body => self.startTableRow(container, cursor),
            else => false,
        };
    }

    fn startTableHeader(self: *Parser, container: *Index, cursor: *Cursor) Allocator.Error!bool {
        if (cursor.indent >= 4) return false;
        const paragraph_index = container.*;
        const content = self.node(paragraph_index).data.paragraph;
        if (content.count == 0) return false;
        const header: BlockContent = .{
            .first = content.first + content.count - 1,
            .count = 1,
        };
        const header_content = try self.contentForBlock(header);
        const delimiter_line = cursor.source[cursor.first_nonspace..cursor.line.end];
        const candidate_alignments = try delimiterAlignments(
            self.gpa,
            delimiter_line,
            &self.cells,
        ) orelse return false;
        defer self.gpa.free(candidate_alignments);
        const header_text_len = header_content.bytes.len -
            @as(usize, if (header_content.lines[0].newline) 1 else 0);
        const header_cells = try splitRow(
            self.gpa,
            &self.cells,
            header_content.bytes[0..header_text_len],
        ) orelse return false;
        if (header_cells.len != candidate_alignments.len) return false;
        const table_span = header_content.span(0, @intCast(header_text_len));
        self.cell_lines.clearRetainingCapacity();
        for (header_cells) |range| {
            const span = header_content.span(range.start, range.end);
            try self.cell_lines.append(self.gpa, .{
                .start = span.start,
                .end = span.end,
                .ending = 0,
                .tab_spaces = 0,
                .newline = false,
            });
        }

        self.node(paragraph_index).data.paragraph.count -= 1;
        if (self.node(paragraph_index).data.paragraph.count != 0) {
            const last = self.lines.items[
                self.node(paragraph_index).data.paragraph.first +
                    self.node(paragraph_index).data.paragraph.count - 1
            ];
            self.node(paragraph_index).span.end = last.end;
        }
        try self.closeToParent(paragraph_index);
        container.* = self.current();
        const alignments = try self.arena.dupe(Event.Alignment, candidate_alignments);
        const table = try self.addChild(container.*, .{ .table = .{
            .alignments = alignments,
        } }, table_span.start);
        const head = try self.addChild(table, .table_head, table_span.start);
        const row = try self.addChild(head, .table_row, table_span.start);
        for (self.cell_lines.items, 0..) |line, column| {
            const cell = try self.addChild(row, .{ .table_cell = .{
                .column = @intCast(column),
                .content = line,
            } }, line.start);
            self.node(cell).span = .init(line.start, line.end);
        }
        self.node(row).span = table_span;
        self.node(head).span = table_span;
        try self.closeTo(table);
        container.* = table;
        cursor.offset = cursor.line.end;
        return true;
    }

    fn startTableRow(self: *Parser, container: *Index, cursor: *Cursor) Allocator.Error!bool {
        if (cursor.offset == cursor.line.end) return false;
        const table = if (self.node(container.*).data == .table_body)
            self.node(container.*).parent
        else
            container.*;
        const line = cursor.source[cursor.first_nonspace..cursor.line.end];
        const ranges = try splitRow(self.gpa, &self.cells, line) orelse {
            try self.closeTo(table);
            try self.closeToParent(table);
            container.* = self.current();
            return false;
        };
        const columns = self.node(table).data.table.alignments.len;
        const actual = @min(ranges.len, columns);
        const old_data = self.node(table).data.table;
        const completed = @as(u64, old_data.rows) * @as(u64, @intCast(columns)) -
            old_data.nonempty_cells;
        if (completed > max_autocompleted_cells) return false;
        const body = if (self.node(container.*).data == .table_body)
            container.*
        else
            try self.addChild(table, .table_body, cursor.first_nonspace);
        const row = try self.addChild(body, .table_row, cursor.first_nonspace);
        for (0..columns) |column| {
            var line_data: Line = .{
                .start = cursor.line.end,
                .end = cursor.line.end,
                .ending = 0,
                .tab_spaces = 0,
                .newline = false,
            };
            if (column < actual) {
                const range = ranges[column];
                line_data.start = cursor.first_nonspace + range.start;
                line_data.end = cursor.first_nonspace + range.end;
            }
            const cell = try self.addChild(row, .{ .table_cell = .{
                .column = @intCast(column),
                .content = line_data,
            } }, line_data.start);
            self.node(cell).span = .init(line_data.start, line_data.end);
        }
        self.node(table).data.table.rows += 1;
        self.node(table).data.table.nonempty_cells += @intCast(actual);
        self.node(row).span = .init(cursor.first_nonspace, cursor.line.end);
        try self.closeTo(body);
        container.* = body;
        cursor.offset = cursor.line.end;
        return true;
    }

    fn startIndentedCode(self: *Parser, container: *Index, cursor: *Cursor) Allocator.Error!void {
        cursor.advance(4, .columns);
        container.* = try self.addChild(container.*, .{ .code_block = .{
            .kind = .indented,
            .info = .{
                .start = cursor.offset,
                .end = cursor.offset,
                .ending = 0,
                .tab_spaces = 0,
                .newline = false,
            },
            .content = .{ .first = @intCast(self.lines.items.len), .count = 0 },
            .opening_line = cursor.line.start,
        } }, cursor.offset);
    }

    fn startListItem(
        self: *Parser,
        container: *Index,
        cursor: *Cursor,
        marker: ListMarker,
    ) Allocator.Error!void {
        const start = cursor.first_nonspace;
        cursor.advance(marker.end - cursor.offset, .bytes);
        const save_offset = cursor.offset;
        const save_column = cursor.column;
        const save_partial = cursor.partially_consumed_tab;
        while (cursor.column - save_column <= 5 and
            (cursor.peek(cursor.offset) == ' ' or cursor.peek(cursor.offset) == '\t'))
        {
            cursor.advance(1, .columns);
        }
        const spaces = cursor.column - save_column;
        var padding = marker.length + 1;
        if (spaces >= 5 or spaces < 1 or cursor.blank) {
            cursor.offset = save_offset;
            cursor.column = save_column;
            cursor.partially_consumed_tab = save_partial;
            if (spaces != 0) cursor.advance(1, .columns);
        } else {
            padding = marker.length + spaces;
        }
        var list = marker.list;
        list.spacing = .tight;
        if (self.node(container.*).data != .list or
            !listsMatch(self.node(container.*).data.list, list))
        {
            container.* = try self.addChild(container.*, .{ .list = list }, start);
        }
        const task = if (self.extensions.contains(.task_items)) taskMarker(cursor) else null;
        container.* = try self.addChild(container.*, .{ .item = .{
            .marker_offset = marker.offset,
            .padding = padding,
            .task = task,
        } }, start);
    }

    fn addText(
        self: *Parser,
        container: Index,
        last_matched: Index,
        old_current: Index,
        line_blank: bool,
        cursor: *Cursor,
    ) Allocator.Error!void {
        cursor.findFirstNonspace();
        const lazy = old_current != last_matched and container == last_matched and
            !line_blank and self.node(old_current).data == .paragraph;
        if (lazy) {
            try self.appendLine(old_current, cursor);
            self.node(old_current).span.end = cursor.line.end;
            return;
        }
        if (old_current != last_matched and self.node(old_current).open) {
            try self.closeTo(last_matched);
        }
        switch (self.node(container).data) {
            .code_block => |code| {
                if (code.kind != .fenced or code.opening_line != cursor.line.start) {
                    try self.appendLine(container, cursor);
                    self.node(container).span.end = contentLineEnd(cursor);
                }
            },
            .html_block => |html| {
                try self.appendLine(container, cursor);
                self.node(container).span.end = contentLineEnd(cursor);
                if (html_scan.blockEnd(
                    html.kind,
                    cursor.source[cursor.first_nonspace..cursor.line.end],
                )) {
                    self.node(container).span.end = contentLineEnd(cursor);
                    try self.closeToParent(container);
                }
            },
            .heading => try self.addHeadingText(container, cursor),
            .paragraph => {
                cursor.advance(cursor.first_nonspace - cursor.offset, .bytes);
                try self.appendLine(container, cursor);
                self.node(container).span.end = cursor.line.end;
            },
            .thematic_break, .table, .table_head, .table_body, .table_row, .table_cell => {},
            else => try self.addImplicitParagraph(container, cursor, line_blank),
        }
    }

    fn addHeadingText(self: *Parser, container: Index, cursor: *Cursor) Allocator.Error!void {
        if (cursor.offset == cursor.line.end) return;
        const content = atxContent(cursor.source[cursor.first_nonspace..cursor.line.end]);
        self.node(container).data.heading.content = .{
            .first = @intCast(self.lines.items.len),
            .count = 1,
        };
        try self.lines.append(self.gpa, .{
            .start = cursor.first_nonspace,
            .end = cursor.first_nonspace + @as(u32, @intCast(content.len)),
            .ending = cursor.line.endingLength(),
            .tab_spaces = 0,
            .newline = true,
        });
    }

    fn addImplicitParagraph(
        self: *Parser,
        container: Index,
        cursor: *Cursor,
        line_blank: bool,
    ) Allocator.Error!void {
        if (line_blank or cursor.offset == cursor.line.end) return;
        const task = if (self.node(container).data == .item and
            self.node(container).first_child == .none)
            self.node(container).data.item.task
        else
            null;
        if (task != null and task.?.marker.start == cursor.first_nonspace) {
            cursor.advance(3, .bytes);
            if (onlySpacesTabs(cursor.source[cursor.offset..cursor.line.end])) return;
        }
        const paragraph = try self.addChild(
            container,
            .{ .paragraph = .{ .first = @intCast(self.lines.items.len), .count = 0 } },
            cursor.first_nonspace,
        );
        cursor.advance(cursor.first_nonspace - cursor.offset, .bytes);
        try self.appendLine(paragraph, cursor);
    }

    fn appendLine(self: *Parser, index: Index, cursor: *Cursor) Allocator.Error!void {
        const rest = cursor.takeRemaining();
        try self.lines.append(self.gpa, .{
            .start = rest.source_start,
            .end = cursor.line.end,
            .ending = cursor.line.endingLength(),
            .tab_spaces = rest.prefix_spaces,
            .newline = true,
        });
        switch (self.node(index).data) {
            .paragraph => self.node(index).data.paragraph.count += 1,
            .code_block => self.node(index).data.code_block.content.count += 1,
            .html_block => self.node(index).data.html_block.content.count += 1,
            else => {},
        }
    }

    fn markBlankLines(self: *Parser, container: Index, line_blank: bool) void {
        if (line_blank and self.node(container).last_child != .none) {
            self.setLastLineBlank(self.node(container).last_child, true);
        }
        // The cursor also reads as blank after markup that takes the whole line,
        // such as a setext underline or a table row. Those lines are not blank.
        const blank = line_blank and switch (self.node(container).data) {
            .block_quote, .heading, .thematic_break, .table, .table_body => false,
            .code_block => |code| code.kind != .fenced,
            .item => self.node(container).first_child != .none,
            else => true,
        };
        self.setLastLineBlank(container, blank);
        var index = container;
        while (self.node(index).parent != .none) {
            index = self.node(index).parent;
            self.setLastLineBlank(index, false);
        }
    }

    fn setLastLineBlank(self: *Parser, index: Index, blank: bool) void {
        self.node(index).last_line_blank = blank;
        self.node(index).last_line_checked = false;
    }

    fn contentForBlock(self: *Parser, value: BlockContent) Allocator.Error!Content {
        var buffer: ArrayList(u8) = .empty;
        defer buffer.deinit(self.gpa);
        var offsets: ArrayList(u32) = .empty;
        defer offsets.deinit(self.gpa);
        const lines = self.lines.items[value.first .. value.first + value.count];
        if (lines.len == 1 and lines[0].tab_spaces == 0 and
            directSourceLine(self.source, lines[0]))
        {
            return .{
                .bytes = sourceLineBytes(self.source, lines[0]),
                .lines = lines,
                .start = 0,
                .end = lines[0].end - lines[0].start + lines[0].ending,
            };
        }
        try offsets.append(self.gpa, 0);
        for (lines) |line| {
            try buffer.appendSlice(self.gpa, "   "[0..line.tab_spaces]);
            try buffer.appendSlice(self.gpa, self.source[line.start..line.end]);
            if (line.newline) try buffer.append(self.gpa, '\n');
            try offsets.append(self.gpa, @intCast(buffer.items.len));
        }
        return .{
            .bytes = try self.arena.dupe(u8, buffer.items),
            .lines = lines,
            .start = 0,
            .end = @intCast(buffer.items.len),
            .offsets = try self.arena.dupe(u32, offsets.items),
        };
    }

    fn addChild(self: *Parser, parent: Index, data: Data, start: u32) Allocator.Error!Index {
        try self.closeTo(parent);
        while (!canContain(self.node(self.current()).data, data)) {
            try self.closeToParent(self.current());
        }
        const container = self.current();
        const index: Index = @fromBackingInt(@intCast(self.nodes.items.len));
        try self.nodes.append(self.gpa, .{
            .span = .init(start, self.line_end),
            .parent = container,
            .first_child = .none,
            .last_child = .none,
            .next_sibling = .none,
            .data = data,
            .open = true,
            .last_line_blank = false,
            .last_line_checked = false,
        });
        if (self.node(container).last_child != .none) {
            self.node(self.node(container).last_child).next_sibling = index;
        } else {
            self.node(container).first_child = index;
        }
        self.node(container).last_child = index;
        try self.stack.append(self.gpa, index);
        return index;
    }

    fn closeTo(self: *Parser, index: Index) Allocator.Error!void {
        while (self.current() != index) try self.closeToParent(self.current());
    }

    fn closeToParent(self: *Parser, index: Index) Allocator.Error!void {
        assert(self.current() == index);
        const parent = self.node(index).parent;
        _ = self.stack.pop();
        self.node(index).open = false;
        if (self.node(index).last_child != .none and
            self.node(index).data != .table_head and self.node(index).data != .table_row)
        {
            self.node(index).span.end = self.node(self.node(index).last_child).span.end;
        }
        switch (self.node(index).data) {
            .paragraph => try self.finalizeParagraph(index),
            .list => self.finalizeList(index),
            .code_block => |code| if (code.kind != .fenced) {
                const content = &self.node(index).data.code_block.content;
                trimTrailingBlankLines(content, self.source, self.lines.items);
                if (content.count != 0) {
                    const last = self.lines.items[content.first + content.count - 1];
                    self.node(index).span.end = last.end + last.ending;
                }
            },
            .footnote_definition => |note| if (note.duplicate) {
                self.node(index).data = .removed;
            },
            else => {},
        }
        assert(self.current() == parent);
    }

    fn finalizeParagraph(self: *Parser, index: Index) Allocator.Error!void {
        const content = self.node(index).data.paragraph;
        const position = try self.parseReferenceDefinitions(content);
        const remainder = self.advanceContent(content, position);
        self.node(index).data.paragraph = remainder;
        if (remainder.count == 0) {
            self.node(index).data = .removed;
        } else {
            self.node(index).span.start = self.lines.items[remainder.first].start;
        }
    }

    fn parseReferenceDefinitions(self: *Parser, content: BlockContent) Allocator.Error!u32 {
        if (content.count == 0) return 0;
        const first = self.lines.items[content.first];
        if (first.tab_spaces != 0 or first.start >= first.end or
            self.source[first.start] != '[') return 0;
        const bytes = try self.contentForBlock(content);
        var position: u32 = 0;
        while (position < bytes.bytes.len and bytes.bytes[position] == '[') {
            const parsed = link_scan.reference(bytes.bytes, position) orelse break;
            const normalized = try link_scan.normalizeLabel(self.arena, parsed.label);
            if (normalized.len != 0 and !self.references.contains(normalized)) {
                const destination = try link_scan.decode(self.arena, parsed.destination);
                const title = if (parsed.title) |raw|
                    try link_scan.decode(self.arena, raw)
                else
                    null;
                try self.references.put(self.arena, normalized, .{
                    .destination = destination,
                    .title = title,
                });
            } else {
                self.arena.free(normalized);
            }
            position = @intCast(parsed.end);
        }
        return position;
    }

    fn advanceContent(self: *Parser, value: BlockContent, position: u32) BlockContent {
        var first = value.first;
        var remaining = position;
        while (first < value.first + value.count) {
            const line = self.lines.items[first];
            const length = line.tab_spaces + line.end - line.start +
                @as(u32, if (line.newline) 1 else 0);
            if (remaining < length) break;
            remaining -= length;
            first += 1;
        }
        if (first == value.first + value.count) return .{ .first = first, .count = 0 };
        var line = self.lines.items[first];
        if (remaining <= line.tab_spaces) {
            line.tab_spaces -= @intCast(remaining);
        } else {
            line.start += remaining - line.tab_spaces;
            line.tab_spaces = 0;
        }
        self.lines.items[first] = line;
        return .{ .first = first, .count = value.first + value.count - first };
    }

    fn finalizeList(self: *Parser, index: Index) void {
        var spacing: Event.Spacing = .tight;
        var item = self.node(index).first_child;
        while (item != .none) : (item = self.node(item).next_sibling) {
            if (self.node(item).last_line_blank and self.node(item).next_sibling != .none) {
                spacing = .loose;
                break;
            }
            var child = self.node(item).first_child;
            while (child != .none) : (child = self.node(child).next_sibling) {
                if ((self.node(item).next_sibling != .none or
                    self.node(child).next_sibling != .none) and
                    self.endsWithBlankLine(child))
                {
                    spacing = .loose;
                    break;
                }
            }
            if (spacing == .loose) break;
        }
        if (self.node(index).last_child != .none) {
            self.node(index).last_line_blank = self.endsWithBlankLine(self.node(index).last_child);
        }
        self.node(index).last_line_checked = true;
        self.node(index).data.list.spacing = spacing;
    }

    fn endsWithBlankLine(self: *Parser, start: Index) bool {
        if (self.node(start).last_line_checked) return self.node(start).last_line_blank;
        var index = start;
        while ((self.node(index).data == .list or self.node(index).data == .item) and
            self.node(index).last_child != .none)
        {
            index = self.node(index).last_child;
            if (self.node(index).last_line_checked) {
                const blank = self.node(index).last_line_blank;
                self.node(start).last_line_blank = blank;
                self.node(start).last_line_checked = true;
                return blank;
            }
        }
        const blank = self.node(index).last_line_blank;
        self.node(start).last_line_blank = blank;
        self.node(start).last_line_checked = true;
        return blank;
    }

    fn deinit(self: *Parser) void {
        self.nodes.deinit(self.gpa);
        self.lines.deinit(self.gpa);
        self.stack.deinit(self.gpa);
        self.cells.deinit(self.gpa);
        self.cell_lines.deinit(self.gpa);
        self.* = undefined;
    }
};

pub fn parse(
    arena: Allocator,
    gpa: Allocator,
    source: []const u8,
    extensions: Extensions,
) (Allocator.Error || error{SourceTooLong})!Tree {
    if (source.len > math.maxInt(u32)) return error.SourceTooLong;
    var parser: Parser = .{
        .arena = arena,
        .gpa = gpa,
        .source = source,
        .extensions = extensions,
    };
    errdefer parser.deinit();
    try parser.nodes.append(gpa, .{
        .span = .init(0, 0),
        .parent = .none,
        .first_child = .none,
        .last_child = .none,
        .next_sibling = .none,
        .data = .document,
        .open = true,
        .last_line_blank = false,
        .last_line_checked = false,
    });
    try parser.stack.append(gpa, .root);
    while (parser.nextLine()) |line| try parser.processLine(line);
    while (parser.current() != .root) try parser.closeToParent(parser.current());
    parser.node(.root).open = false;
    parser.nodes.shrinkAndFree(gpa, parser.nodes.items.len);
    parser.lines.shrinkAndFree(gpa, parser.lines.items.len);
    const nodes = parser.nodes.items;
    const lines = parser.lines.items;
    const nodes_allocation = parser.nodes.allocatedSlice();
    const lines_allocation = parser.lines.allocatedSlice();
    parser.nodes = .empty;
    parser.lines = .empty;
    const references = parser.references;
    const footnotes = parser.footnotes;
    parser.deinit();
    return .{
        .source = source,
        .nodes = nodes,
        .lines = lines,
        .nodes_allocation = nodes_allocation,
        .lines_allocation = lines_allocation,
        .references = references,
        .footnotes = footnotes,
    };
}

fn directSourceLine(source: []const u8, line: Line) bool {
    if (!line.newline) return true;
    if (line.ending == 0) return false;
    return source[line.end] == '\n';
}

fn sourceLineBytes(source: []const u8, line: Line) []const u8 {
    return source[line.start..][0 .. line.end - line.start + line.ending];
}

fn acceptsLines(data: Data) bool {
    return switch (data) {
        .paragraph, .heading, .code_block, .html_block => true,
        else => false,
    };
}

fn canContain(parent: Data, child: Data) bool {
    return switch (parent) {
        .document, .block_quote, .item, .footnote_definition => switch (child) {
            .block_quote,
            .list,
            .paragraph,
            .heading,
            .thematic_break,
            .code_block,
            .html_block,
            .table,
            .footnote_definition,
            => true,
            else => false,
        },
        .list => child == .item,
        .table => child == .table_head or child == .table_body,
        .table_head, .table_body => child == .table_row,
        .table_row => child == .table_cell,
        else => false,
    };
}

fn consumeBlockQuote(cursor: *Cursor) bool {
    if (cursor.indent > 3 or cursor.peek(cursor.first_nonspace) != '>') return false;
    cursor.advance(cursor.indent + 1, .columns);
    if (cursor.peek(cursor.offset) == ' ' or cursor.peek(cursor.offset) == '\t') {
        cursor.advance(1, .columns);
    }
    return true;
}

/// The end of a content line includes its source line ending, so a newline
/// event has the bytes that produced it.
fn contentLineEnd(cursor: *const Cursor) u32 {
    return cursor.line.end + cursor.line.endingLength();
}

fn fenceRun(line: []const u8, character: u8) u32 {
    var count: u32 = 0;
    while (count < line.len and line[count] == character) count += 1;
    return count;
}

fn onlySpacesTabs(line: []const u8) bool {
    for (line) |c| if (c != ' ' and c != '\t') return false;
    return true;
}

fn setextLevel(line: []const u8) ?u3 {
    if (line.len == 0 or (line[0] != '=' and line[0] != '-')) return null;
    const character = line[0];
    const run = fenceRun(line, character);
    for (line[run..]) |c| if (c != ' ' and c != '\t') return null;
    return if (character == '=') 1 else 2;
}

fn thematicBreak(cursor: *Cursor) bool {
    const start = cursor.first_nonspace;
    if (start < cursor.thematic_start_min) return false;
    const character = cursor.peek(start);
    if (character != '*' and character != '_' and character != '-') return false;
    var count: u32 = 0;
    for (cursor.source[start..cursor.line.end], start..) |c, at| {
        if (c == character) {
            count += 1;
        } else if (c != ' ' and c != '\t') {
            // Every earlier marker in this run fails here too. The foreign
            // byte itself can start a break, as in "- - * * *" (CommonMark §4.1).
            cursor.thematic_start_min = @intCast(at);
            return false;
        }
    }
    return count >= 3;
}

fn atxContent(line: []const u8) []const u8 {
    var content = mem.trim(u8, line, " \t");
    var end = content.len;
    while (end != 0 and content[end - 1] == '#') end -= 1;
    if (end != content.len and (end == 0 or content[end - 1] == ' ' or content[end - 1] == '\t')) {
        content = if (end == 0) content[0..0] else mem.trimEnd(u8, content[0 .. end - 1], " \t");
    }
    return content;
}

const ListMarker = struct {
    end: u32,
    length: u32,
    offset: u32,
    list: List,
};

fn listMarker(cursor: *Cursor, interrupts_paragraph: bool) ?ListMarker {
    const start = cursor.first_nonspace;
    const line = cursor.source[start..cursor.line.end];
    if (line.len == 0) return null;
    var length: u32 = 1;
    var kind: Event.List.Kind = .bullet;
    var bullet = line[0];
    var delimiter: u8 = 0;
    if (bullet == '*' or bullet == '-' or bullet == '+') {
        // A bullet is one byte.
    } else if (ascii.isDigit(bullet)) {
        var value: u32 = 0;
        var digits: u32 = 0;
        while (digits < line.len and digits < 9 and
            ascii.isDigit(line[digits])) : (digits += 1)
        {
            value = value * 10 + (line[digits] - '0');
        }
        if (digits == 0 or digits >= line.len or
            (line[digits] != '.' and line[digits] != ')'))
        {
            return null;
        }
        if (interrupts_paragraph and value != 1) return null;
        delimiter = line[digits];
        bullet = 0;
        length = digits + 1;
        kind = .{ .ordered = value };
    } else {
        return null;
    }
    if (length < line.len and line[length] != ' ' and line[length] != '\t') return null;
    if (interrupts_paragraph and onlySpacesTabs(line[length..])) return null;
    return .{
        .end = start + length,
        .length = length,
        .offset = cursor.indent,
        .list = .{
            .kind = kind,
            .bullet = bullet,
            .delimiter = delimiter,
            .spacing = .tight,
        },
    };
}

fn listsMatch(a: List, b: List) bool {
    return std.meta.activeTag(a.kind) == std.meta.activeTag(b.kind) and
        a.bullet == b.bullet and a.delimiter == b.delimiter;
}

fn taskMarker(cursor: *Cursor) ?Event.Task {
    const start = cursor.first_nonspace;
    const line = cursor.source[start..cursor.line.end];
    if (line.len < 4 or line[0] != '[' or line[2] != ']') return null;
    if (line[1] != ' ' and line[1] != '\t' and line[1] != 'x' and line[1] != 'X') return null;
    if (line[3] != ' ' and line[3] != '\t') return null;
    return .{
        .state = if (line[1] == 'x' or line[1] == 'X') .done else .open,
        .marker = .init(start, start + 3),
    };
}

fn trimTrailingBlankLines(content: *BlockContent, source: []const u8, lines: []Line) void {
    while (content.count != 0) {
        const line = lines[content.first + content.count - 1];
        if (!onlySpacesTabs(source[line.start..line.end])) break;
        content.count -= 1;
    }
}

const CellRange = struct {
    start: u32,
    end: u32,
};

fn splitRow(
    arena: Allocator,
    cells: *ArrayList(CellRange),
    bytes: []const u8,
) Allocator.Error!?[]const CellRange {
    cells.clearRetainingCapacity();
    if (bytes.len == 0) return null;
    const trimmed = mem.trim(u8, bytes, " \t");
    if (trimmed.len == 1 and trimmed[0] == '|') return null;
    var i: u32 = if (bytes[0] == '|') 1 else 0;
    var start = i;
    while (i < bytes.len) {
        if (bytes[i] == '\\' and i + 1 < bytes.len and bytes[i + 1] == '|') {
            i += 2;
            continue;
        }
        if (bytes[i] == '|') {
            try appendCellRange(arena, cells, bytes, start, i);
            i += 1;
            start = i;
            continue;
        }
        i += 1;
    }
    const content_end = mem.trimEnd(u8, bytes, " \t").len;
    const trailing_pipe = content_end != 0 and bytes[content_end - 1] == '|';
    if (start < content_end or !trailing_pipe) {
        try appendCellRange(arena, cells, bytes, start, @intCast(content_end));
    }
    if (cells.items.len == 0) return null;
    return cells.items;
}

fn appendCellRange(
    arena: Allocator,
    cells: *ArrayList(CellRange),
    bytes: []const u8,
    start: u32,
    end: u32,
) Allocator.Error!void {
    const raw = mem.trim(u8, bytes[start..end], " \t");
    const offset: u32 = @intCast(raw.ptr - bytes.ptr);
    try cells.append(arena, .{
        .start = offset,
        .end = offset + @as(u32, @intCast(raw.len)),
    });
}

fn delimiterAlignments(
    arena: Allocator,
    line: []const u8,
    ranges: *ArrayList(CellRange),
) Allocator.Error!?[]Event.Alignment {
    for (line) |c| {
        if (c != '|' and c != '-' and c != ':' and c != ' ' and c != '\t') return null;
    }
    const cells = try splitRow(arena, ranges, line) orelse return null;
    const alignments = try arena.alloc(Event.Alignment, cells.len);
    var succeeded = false;
    defer if (!succeeded) arena.free(alignments);
    for (cells, alignments) |range, *alignment| {
        const cell = line[range.start..range.end];
        if (cell.len == 0) return null;
        const left = cell[0] == ':';
        const right = cell.len > 1 and cell[cell.len - 1] == ':';
        const start: usize = if (left) 1 else 0;
        const end = cell.len - @as(usize, if (right) 1 else 0);
        if (start >= end) return null;
        for (cell[start..end]) |c| if (c != '-') return null;
        alignment.* = if (left and right)
            .center
        else if (left)
            .left
        else if (right)
            .right
        else
            .none;
    }
    succeeded = true;
    return alignments;
}

test "block structure follows the appendix" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source =
        "> Lorem ipsum dolor\nsit amet.\n" ++
        "> - Qui *quodsi iracundia*\n> - aliquando id\n";
    var tree = try parse(arena.allocator(), testing.allocator, source, .full);
    defer tree.deinit(testing.allocator);
    const quote = tree.node(.root).first_child;
    try testing.expect(quote != .none);
    try testing.expect(tree.node(quote).data == .block_quote);
    const paragraph = tree.node(quote).first_child;
    var buffer: ArrayList(u8) = .empty;
    defer buffer.deinit(testing.allocator);
    var offsets: ArrayList(u32) = .empty;
    defer offsets.deinit(testing.allocator);
    const content = try tree.content(
        tree.node(paragraph).data.paragraph,
        testing.allocator,
        &buffer,
        &offsets,
    );
    try testing.expectEqualStrings("Lorem ipsum dolor\nsit amet.\n", content.slice());
    const list = tree.node(paragraph).next_sibling;
    try testing.expect(tree.node(list).data == .list);
    try testing.expectEqual(Event.Spacing.tight, tree.node(list).data.list.spacing);
}

test "forward references are global and first wins" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "[foo]\n\n> [foo]: first\n[foo]: second\n";
    var tree = try parse(arena.allocator(), testing.allocator, source, .full);
    defer tree.deinit(testing.allocator);
    const reference = tree.references.get("foo").?;
    try testing.expectEqualStrings("first", reference.destination);
}

test "fences and indented code preserve normalized lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "```zig\r\nfoo\r\n```\n\tbar\n";
    var tree = try parse(arena.allocator(), testing.allocator, source, .full);
    defer tree.deinit(testing.allocator);
    const fenced = tree.node(.root).first_child;
    const info = tree.node(fenced).data.code_block.info;
    try testing.expectEqualStrings("zig", tree.source[info.start..info.end]);
    var buffer: ArrayList(u8) = .empty;
    defer buffer.deinit(testing.allocator);
    var offsets: ArrayList(u32) = .empty;
    defer offsets.deinit(testing.allocator);
    const content = try tree.content(
        tree.node(fenced).data.code_block.content,
        testing.allocator,
        &buffer,
        &offsets,
    );
    try testing.expectEqualStrings("foo\n", content.slice());
    const indented = tree.node(fenced).next_sibling;
    const indented_content = try tree.content(
        tree.node(indented).data.code_block.content,
        testing.allocator,
        &buffer,
        &offsets,
    );
    try testing.expectEqualStrings("bar\n", indented_content.slice());
}

test "blank continuation uses the item being matched" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tree = try parse(arena.allocator(), testing.allocator, "- a\n\n  b\n", .full);
    defer tree.deinit(testing.allocator);
    const list = tree.node(.root).first_child;
    const item = tree.node(list).first_child;
    try testing.expectEqual(Event.Spacing.loose, tree.node(list).data.list.spacing);
    try testing.expect(tree.node(item).first_child != .none);
    const paragraph = tree.node(item).first_child;
    try testing.expect(tree.node(paragraph).next_sibling != .none);
}

test "empty items long thematic breaks and empty ATX content" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stars: [256]u8 = @splat('*');
    const source = try arena.allocator().print("- foo\n-\n- bar\n{s}\n### ###\n", .{stars});
    var tree = try parse(arena.allocator(), testing.allocator, source, .full);
    defer tree.deinit(testing.allocator);
    const list = tree.node(.root).first_child;
    const first = tree.node(list).first_child;
    const empty = tree.node(first).next_sibling;
    try testing.expect(empty != .none);
    try testing.expectEqual(@as(usize, 3), blk: {
        var count: usize = 0;
        var item = first;
        while (item != .none) : (item = tree.node(item).next_sibling) count += 1;
        break :blk count;
    });
    const rule = tree.node(list).next_sibling;
    try testing.expect(tree.node(rule).data == .thematic_break);
    const heading = tree.node(rule).next_sibling;
    try testing.expectEqual(@as(u32, 1), tree.node(heading).data.heading.content.count);
}

test "tables split cells and fill missing columns" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source =
        "| abc | defghi |\n" ++
        ":-: | -----------:\n" ++
        "bar\n" ++
        "one | two | ignored\n";
    var tree = try parse(arena.allocator(), testing.allocator, source, .full);
    defer tree.deinit(testing.allocator);
    const paragraph = tree.node(.root).first_child;
    try testing.expect(tree.node(paragraph).data == .removed);
    const table = tree.node(paragraph).next_sibling;
    try testing.expect(tree.node(table).data == .table);
    try testing.expectEqual(Event.Alignment.center, tree.node(table).data.table.alignments[0]);
    try testing.expectEqual(Event.Alignment.right, tree.node(table).data.table.alignments[1]);
    const head = tree.node(table).first_child;
    const header_row = tree.node(head).first_child;
    const first_header = tree.node(header_row).first_child;
    const header_content = tree.node(first_header).data.table_cell.content;
    try testing.expectEqualStrings("abc", tree.source[header_content.start..header_content.end]);
    const body = tree.node(head).next_sibling;
    try testing.expect(body != .none);
    const first_row = tree.node(body).first_child;
    const first_cell = tree.node(first_row).first_child;
    const missing = tree.node(first_cell).next_sibling;
    const first_content = tree.node(first_cell).data.table_cell.content;
    const missing_content = tree.node(missing).data.table_cell.content;
    try testing.expectEqualStrings("bar", tree.source[first_content.start..first_content.end]);
    try testing.expectEqualStrings("", tree.source[missing_content.start..missing_content.end]);
    const second_row = tree.node(first_row).next_sibling;
    try testing.expect(second_row != .none);
    try testing.expectEqual(@as(u32, 2), tree.node(table).data.table.rows);
}

test "a table uses only the paragraph's last line as its header" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "before\na | b\n--- | ---\nc | d\n";
    var tree = try parse(arena.allocator(), testing.allocator, source, .full);
    defer tree.deinit(testing.allocator);
    const paragraph = tree.node(.root).first_child;
    try testing.expect(paragraph != .none);
    try testing.expect(tree.node(paragraph).data == .paragraph);
    try testing.expectEqual(@as(u32, 1), tree.node(paragraph).data.paragraph.count);
    const table = tree.node(paragraph).next_sibling;
    try testing.expect(tree.node(table).data == .table);
}

test "escaped pipes stay in table cells" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "| f\\|oo |\n| --- |\nb `\\|` az\n";
    var tree = try parse(arena.allocator(), testing.allocator, source, .full);
    defer tree.deinit(testing.allocator);
    const table = tree.node(tree.node(.root).first_child).next_sibling;
    const head = tree.node(table).first_child;
    const row = tree.node(head).first_child;
    const cell = tree.node(row).first_child;
    const cell_content = tree.node(cell).data.table_cell.content;
    try testing.expectEqualStrings("f\\|oo", tree.source[cell_content.start..cell_content.end]);
}

test "advanceContent handles remaining bytes inside split-tab spaces" {
    const source = "x";
    var parser: Parser = .{
        .arena = testing.allocator,
        .gpa = testing.allocator,
        .source = source,
        .extensions = .full,
    };
    defer parser.lines.deinit(testing.allocator);
    const value: BlockContent = .{ .first = 0, .count = 1 };
    const base_line: Line = .{
        .start = 0,
        .end = 1,
        .ending = 1,
        .tab_spaces = 2,
        .newline = true,
    };
    try parser.lines.append(testing.allocator, base_line);
    const cases = [_]struct { remaining: u32, tab_spaces: u8, start: u32 }{
        .{ .remaining = 0, .tab_spaces = 2, .start = 0 },
        .{ .remaining = 1, .tab_spaces = 1, .start = 0 },
        .{ .remaining = 2, .tab_spaces = 0, .start = 0 },
        .{ .remaining = 3, .tab_spaces = 0, .start = 1 },
    };
    for (cases) |case| {
        parser.lines.items[0] = base_line;
        const result = parser.advanceContent(value, case.remaining);
        try testing.expectEqual(@as(u32, 1), result.count);
        const line = parser.lines.items[0];
        try testing.expectEqual(case.tab_spaces, line.tab_spaces);
        try testing.expectEqual(case.start, line.start);
    }
}
