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

// Matches cmark-gfm's amplification bound for cells absent from short rows.
const max_autocompleted_cells: u32 = 0x80000;
pub const Index = enum(u32) {
    root = 0,
    none = math.maxInt(u32),
    _,
};

pub const Tree = struct {
    source: []const u8,
    nodes: []const Node,
    references: std.StringHashMapUnmanaged(Reference),

    pub fn node(self: *const Tree, index: Index) *const Node {
        return &self.nodes[@backingInt(index)];
    }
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
    previous_sibling: Index,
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
    paragraph: Content,
    heading: Heading,
    thematic_break,
    code_block: Code,
    html_block: Html,
    table: Table,
    table_head,
    table_body,
    table_row,
    table_cell: Cell,
    removed,
};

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
    content: Content,
};

pub const Code = struct {
    kind: Kind,
    info: Content,
    content: Content,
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
    content: Content,
};

pub const Table = struct {
    alignments: []const Event.Alignment,
    rows: u32 = 0,
    nonempty_cells: u32 = 0,
};

pub const Cell = struct {
    column: u16,
    content: Content,
};

/// Normalized leaf bytes and a segment map back to the original source. A
/// segment can have different lengths on each side for a tab expansion or a
/// CRLF normalized to LF.
pub const Content = struct {
    bytes: ArrayList(u8) = .empty,
    segments: ArrayList(Segment) = .empty,
    start: u32 = 0,
    end: u32 = 0,

    pub const Segment = struct {
        buffer_offset: u32,
        source_offset: u32,
        source_length: u32,
    };

    pub fn slice(self: *const Content) []const u8 {
        return self.bytes.items[self.start..self.end];
    }

    fn appendLine(
        self: *Content,
        arena: Allocator,
        cursor: *Cursor,
    ) Allocator.Error!void {
        const rest = cursor.takeRemaining();
        if (rest.prefix_spaces != 0) {
            try self.appendMapped(arena, "   ", rest.source_start - 1, 1, rest.prefix_spaces);
        }
        try self.appendMapped(
            arena,
            rest.text,
            rest.source_start,
            @intCast(rest.text.len),
            null,
        );
        try self.appendMapped(
            arena,
            "\n",
            cursor.line.end,
            cursor.line.endingLength(),
            null,
        );
    }

    pub fn appendRaw(
        self: *Content,
        arena: Allocator,
        text: []const u8,
        source_start: u32,
    ) Allocator.Error!void {
        try self.appendMapped(arena, text, source_start, @intCast(text.len), null);
    }

    fn appendMapped(
        self: *Content,
        arena: Allocator,
        text: []const u8,
        source_start: u32,
        source_length: u32,
        buffer_length: ?u8,
    ) Allocator.Error!void {
        const len = buffer_length orelse text.len;
        const buffer_offset: u32 = @intCast(self.bytes.items.len);
        if (self.coalesce(buffer_offset, text, source_start, source_length)) {
            try self.bytes.appendSlice(arena, text[0..len]);
        } else {
            try self.segments.append(arena, .{
                .buffer_offset = buffer_offset,
                .source_offset = source_start,
                .source_length = source_length,
            });
            try self.bytes.appendSlice(arena, text[0..len]);
        }
        self.end = @intCast(self.bytes.items.len);
    }

    fn coalesce(
        self: *Content,
        buffer_offset: u32,
        text: []const u8,
        source_start: u32,
        source_length: u32,
    ) bool {
        if (self.segments.items.len == 0 or source_length != text.len) return false;
        const last = &self.segments.items[self.segments.items.len - 1];
        const buffer_length = buffer_offset - last.buffer_offset;
        if (last.source_length != buffer_length) return false;
        if (last.source_offset + last.source_length != source_start) return false;
        last.source_length += source_length;
        return true;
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
        var index = self.segments.items.len;
        while (index != 0) {
            index -= 1;
            const segment = self.segments.items[index];
            if (segment.buffer_offset > offset) continue;
            if (end and segment.buffer_offset == offset and index > 0) continue;
            const next_offset = if (index + 1 < self.segments.items.len)
                self.segments.items[index + 1].buffer_offset
            else
                @as(u32, @intCast(self.bytes.items.len));
            const buffer_length = next_offset - segment.buffer_offset;
            const relative = offset - segment.buffer_offset;
            if (end and relative == buffer_length) {
                return segment.source_offset + segment.source_length;
            }
            if (segment.source_length == buffer_length) return segment.source_offset + relative;
            return if (end)
                segment.source_offset + segment.source_length
            else
                segment.source_offset;
        }
        return 0;
    }
};

const SourceLine = struct {
    start: u32,
    end: u32,
    end_with_ending: u32,

    fn text(self: SourceLine, source: []const u8) []const u8 {
        return source[self.start..self.end];
    }

    fn endingLength(self: SourceLine) u32 {
        return self.end_with_ending - self.end;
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
    source: []const u8,
    extensions: Extensions,
    nodes: ArrayList(Node) = .empty,
    stack: ArrayList(Index) = .empty,
    references: std.StringHashMapUnmanaged(Reference) = .empty,
    position: u32 = 0,
    line_number: u32 = 0,
    line_end: u32 = 0,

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
        if (matched.stop) return;
        const old_current = self.current();
        var container = matched.index;
        try self.openNewBlocks(&container, &cursor, matched.all);
        try self.addText(container, matched.index, old_current, &cursor);
    }

    const Matched = struct { index: Index, all: bool, stop: bool };

    fn checkOpenBlocks(self: *Parser, cursor: *Cursor) Allocator.Error!Matched {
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
        }
        return .{ .index = self.current(), .all = true, .stop = false };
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
        };
    }

    fn continueItem(self: *Parser, index: Index, item: Item, cursor: *Cursor) Continuation {
        const required = item.marker_offset + item.padding;
        if (cursor.indent >= required) {
            cursor.advance(required, .columns);
            return .yes;
        }
        const item_node = self.node(index);
        if (cursor.blank and item_node.first_child != .none) {
            cursor.advance(cursor.first_nonspace - cursor.offset, .bytes);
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
            } else if (!indented and first == '#') {
                if (!try self.startAtxHeading(container, cursor)) break;
            } else if (!indented and (first == '`' or first == '~')) {
                if (!try self.startFencedCode(container, cursor)) break;
            } else if (!indented and first == '<') {
                if (!try self.startHtml(container, cursor)) break;
            } else if (!indented and self.node(container.*).data == .paragraph) {
                if (!try self.startSetext(container, cursor, all_matched)) {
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

    fn startBlockQuote(
        self: *Parser,
        container: *Index,
        cursor: *Cursor,
    ) Allocator.Error!void {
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
            .content = .{},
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
        const info = try self.contentFromRemaining(cursor);
        container.* = try self.addChild(container.*, .{ .code_block = .{
            .kind = .{ .fenced = .{
                .character = character,
                .length = run,
                .offset = fence_offset,
            } },
            .info = info,
            .content = .{},
            .opening_line = cursor.line.start,
        } }, start);
        return true;
    }

    fn startHtml(self: *Parser, container: *Index, cursor: *Cursor) Allocator.Error!bool {
        const line = cursor.source[cursor.first_nonspace..cursor.line.end];
        const kind = html_scan.blockStart(line) orelse return false;
        if (kind == .complete_tag and self.node(container.*).data == .paragraph) return false;
        container.* = try self.addChild(container.*, .{ .html_block = .{
            .kind = kind,
            .content = .{},
        } }, cursor.first_nonspace);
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
            thematicBreak(cursor.source[cursor.first_nonspace..cursor.line.end]))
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
        if (content.end == content.start) return false;
        const header_end = content.end - 1;
        const header_start = lastLineStart(content, header_end);
        var delimiter: Content = .{};
        try delimiter.appendRaw(
            self.arena,
            cursor.source[cursor.first_nonspace..cursor.line.end],
            cursor.first_nonspace,
        );
        const alignments = try delimiterAlignments(self.arena, delimiter) orelse return false;
        const header_cells = try splitRow(
            self.arena,
            content.bytes.items[header_start..header_end],
        ) orelse return false;
        for (header_cells) |*range| {
            range.start += header_start;
            range.end += header_start;
        }
        if (header_cells.len != alignments.len) return false;
        const table_span = content.span(header_start, header_end);

        self.node(paragraph_index).data.paragraph.end = header_start;
        try self.closeToParent(paragraph_index);
        container.* = self.current();
        const table = try self.addChild(container.*, .{ .table = .{
            .alignments = alignments,
        } }, table_span.start);
        const head = try self.addChild(table, .table_head, table_span.start);
        const row = try self.addChild(head, .table_row, table_span.start);
        for (header_cells, 0..) |range, column| {
            const cell_content = try self.tableCellContent(content, range);
            const cell_span = content.span(range.start, range.end);
            const cell = try self.addChild(row, .{ .table_cell = .{
                .column = @intCast(column),
                .content = cell_content,
            } }, cell_span.start);
            self.node(cell).span = cell_span;
        }
        self.node(row).span = table_span;
        self.node(head).span = table_span;
        try self.closeTo(table);
        container.* = table;
        cursor.offset = cursor.line.end;
        return true;
    }

    fn startTableRow(self: *Parser, container: *Index, cursor: *Cursor) Allocator.Error!bool {
        const table = if (self.node(container.*).data == .table_body)
            self.node(container.*).parent
        else
            container.*;
        var input: Content = .{};
        try input.appendRaw(
            self.arena,
            cursor.source[cursor.first_nonspace..cursor.line.end],
            cursor.first_nonspace,
        );
        const ranges = try splitRow(self.arena, input.bytes.items) orelse return false;
        const columns = self.node(table).data.table.alignments.len;
        const actual = @min(ranges.len, columns);
        const old_data = self.node(table).data.table;
        const completed = old_data.rows * @as(u32, @intCast(columns)) - old_data.nonempty_cells;
        if (completed > max_autocompleted_cells) return false;
        const body = if (self.node(container.*).data == .table_body)
            container.*
        else
            try self.addChild(table, .table_body, cursor.first_nonspace);
        const row = try self.addChild(body, .table_row, cursor.first_nonspace);
        for (0..columns) |column| {
            var cell_content: Content = .{};
            var cell_span: Span = .init(cursor.line.end, cursor.line.end);
            if (column < actual) {
                cell_content = try self.tableCellContent(input, ranges[column]);
                cell_span = input.span(ranges[column].start, ranges[column].end);
            }
            const cell = try self.addChild(row, .{ .table_cell = .{
                .column = @intCast(column),
                .content = cell_content,
            } }, cell_span.start);
            self.node(cell).span = cell_span;
        }
        self.node(table).data.table.rows += 1;
        self.node(table).data.table.nonempty_cells += @intCast(actual);
        self.node(row).span = .init(cursor.first_nonspace, cursor.line.end);
        try self.closeTo(body);
        container.* = body;
        cursor.offset = cursor.line.end;
        return true;
    }

    fn tableCellContent(
        self: *Parser,
        parent: Content,
        range: CellRange,
    ) Allocator.Error!Content {
        var content: Content = .{};
        var i = range.start;
        while (i < range.end) {
            if (parent.bytes.items[i] == '\\' and i + 1 < range.end and
                parent.bytes.items[i + 1] == '|')
            {
                const source_start = parent.sourceAt(i, false);
                try content.appendMapped(self.arena, "|", source_start, 2, null);
                i += 2;
                continue;
            }
            var end = i + 1;
            while (end < range.end and
                !(parent.bytes.items[end] == '\\' and end + 1 < range.end and
                    parent.bytes.items[end + 1] == '|')) : (end += 1)
            {}
            const source_start = parent.sourceAt(i, false);
            const source_end = parent.sourceAt(end, true);
            try content.appendMapped(
                self.arena,
                parent.bytes.items[i..end],
                source_start,
                source_end - source_start,
                null,
            );
            i = end;
        }
        return content;
    }

    fn startIndentedCode(
        self: *Parser,
        container: *Index,
        cursor: *Cursor,
    ) Allocator.Error!void {
        cursor.advance(4, .columns);
        container.* = try self.addChild(container.*, .{ .code_block = .{
            .kind = .indented,
            .info = .{},
            .content = .{},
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
        if (task != null) cursor.advance(3, .bytes);
    }

    fn addText(
        self: *Parser,
        container: Index,
        last_matched: Index,
        old_current: Index,
        cursor: *Cursor,
    ) Allocator.Error!void {
        cursor.findFirstNonspace();
        self.markBlankLines(container, cursor);
        const lazy = old_current != last_matched and container == last_matched and
            !cursor.blank and self.node(old_current).data == .paragraph;
        if (lazy) {
            try self.node(old_current).data.paragraph.appendLine(self.arena, cursor);
            self.node(old_current).span.end = cursor.line.end;
            return;
        }
        if (old_current != last_matched and self.node(old_current).open) {
            try self.closeTo(last_matched);
        }
        switch (self.node(container).data) {
            .code_block => |code| {
                if (code.kind != .fenced or code.opening_line != cursor.line.start) {
                    try self.node(container).data.code_block.content.appendLine(
                        self.arena,
                        cursor,
                    );
                    self.node(container).span.end = cursor.line.end;
                }
            },
            .html_block => |html| {
                try self.node(container).data.html_block.content.appendLine(self.arena, cursor);
                self.node(container).span.end = cursor.line.end;
                if (html_scan.blockEnd(
                    html.kind,
                    cursor.source[cursor.first_nonspace..cursor.line.end],
                )) {
                    self.node(container).span.end = cursor.line.end;
                    try self.closeToParent(container);
                }
            },
            .heading => {
                if (cursor.offset != cursor.line.end) {
                    const content = atxContent(
                        cursor.source[cursor.first_nonspace..cursor.line.end],
                    );
                    var copy: Cursor = .init(self.source, .{
                        .start = cursor.first_nonspace,
                        .end = cursor.first_nonspace + @as(u32, @intCast(content.len)),
                        .end_with_ending = cursor.line.end_with_ending,
                    });
                    try self.node(container).data.heading.content.appendLine(self.arena, &copy);
                }
            },
            .paragraph => {
                cursor.advance(cursor.first_nonspace - cursor.offset, .bytes);
                try self.node(container).data.paragraph.appendLine(self.arena, cursor);
                self.node(container).span.end = cursor.line.end;
            },
            .thematic_break, .table, .table_head, .table_body, .table_row, .table_cell => {},
            else => if (!cursor.blank) {
                const paragraph = try self.addChild(
                    container,
                    .{ .paragraph = .{} },
                    cursor.first_nonspace,
                );
                cursor.advance(cursor.first_nonspace - cursor.offset, .bytes);
                try self.node(paragraph).data.paragraph.appendLine(self.arena, cursor);
            },
        }
    }

    fn markBlankLines(self: *Parser, container: Index, cursor: *Cursor) void {
        if (cursor.blank and self.node(container).last_child != .none) {
            self.setLastLineBlank(self.node(container).last_child, true);
        }
        const blank = cursor.blank and self.node(container).data != .block_quote and
            self.node(container).data != .heading and
            self.node(container).data != .thematic_break and
            !(self.node(container).data == .code_block and
                self.node(container).data.code_block.kind == .fenced) and
            !(self.node(container).data == .item and self.node(container).first_child == .none);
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

    fn contentFromRemaining(self: *Parser, cursor: *Cursor) Allocator.Error!Content {
        var content: Content = .{};
        try content.appendLine(self.arena, cursor);
        return content;
    }

    fn addChild(self: *Parser, parent: Index, data: Data, start: u32) Allocator.Error!Index {
        try self.closeTo(parent);
        while (!canContain(self.node(self.current()).data, data)) {
            try self.closeToParent(self.current());
        }
        const container = self.current();
        const index: Index = @fromBackingInt(@intCast(self.nodes.items.len));
        try self.nodes.append(self.arena, .{
            .span = .init(start, self.line_end),
            .parent = container,
            .first_child = .none,
            .last_child = .none,
            .previous_sibling = self.node(container).last_child,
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
        try self.stack.append(self.arena, index);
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
        if (self.node(index).last_child != .none) {
            self.node(index).span.end = self.node(self.node(index).last_child).span.end;
        }
        switch (self.node(index).data) {
            .paragraph => try self.finalizeParagraph(index),
            .list => self.finalizeList(index),
            .code_block => |*code| if (code.kind != .fenced) trimTrailingBlankLines(&code.content),
            else => {},
        }
        assert(self.current() == parent);
    }

    fn finalizeParagraph(self: *Parser, index: Index) Allocator.Error!void {
        var content = &self.node(index).data.paragraph;
        var position = content.start;
        while (position < content.end and content.bytes.items[position] == '[') {
            const parsed = link_scan.reference(content.bytes.items, position) orelse break;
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
            }
            position = @intCast(parsed.end);
        }
        content.start = position;
        if (onlyBlank(content.slice())) {
            self.removeNode(index);
        } else {
            self.node(index).span.start = content.span(position, position).start;
        }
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
        self.node(index).data.list.spacing = spacing;
    }

    fn endsWithBlankLine(self: *Parser, start: Index) bool {
        if (self.node(start).last_line_checked) return self.node(start).last_line_blank;
        var index = start;
        while ((self.node(index).data == .list or self.node(index).data == .item) and
            self.node(index).last_child != .none)
        {
            index = self.node(index).last_child;
        }
        const blank = self.node(index).last_line_blank;
        self.node(start).last_line_blank = blank;
        self.node(start).last_line_checked = true;
        return blank;
    }

    fn removeNode(self: *Parser, index: Index) void {
        const removed_node = self.node(index);
        if (removed_node.previous_sibling != .none) {
            self.node(removed_node.previous_sibling).next_sibling = removed_node.next_sibling;
        } else if (removed_node.parent != .none) {
            self.node(removed_node.parent).first_child = removed_node.next_sibling;
        }
        if (removed_node.next_sibling != .none) {
            self.node(removed_node.next_sibling).previous_sibling = removed_node.previous_sibling;
        } else if (removed_node.parent != .none) {
            self.node(removed_node.parent).last_child = removed_node.previous_sibling;
        }
        removed_node.data = .removed;
    }
};

pub fn parse(
    arena: Allocator,
    source: []const u8,
    extensions: Extensions,
) (Allocator.Error || error{SourceTooLong})!Tree {
    if (source.len > math.maxInt(u32)) return error.SourceTooLong;
    var parser: Parser = .{
        .arena = arena,
        .source = source,
        .extensions = extensions,
    };
    try parser.nodes.append(arena, .{
        .span = .init(0, 0),
        .parent = .none,
        .first_child = .none,
        .last_child = .none,
        .previous_sibling = .none,
        .next_sibling = .none,
        .data = .document,
        .open = true,
        .last_line_blank = false,
        .last_line_checked = false,
    });
    try parser.stack.append(arena, .root);
    while (parser.nextLine()) |line| try parser.processLine(line);
    while (parser.current() != .root) try parser.closeToParent(parser.current());
    parser.node(.root).open = false;
    return .{
        .source = source,
        .nodes = parser.nodes.items,
        .references = parser.references,
    };
}

const CellRange = struct {
    start: u32,
    end: u32,
};

fn lastLineStart(content: Content, header_end: u32) u32 {
    const before = content.bytes.items[content.start..header_end];
    if (mem.findScalarLast(u8, before, '\n')) |at| {
        return content.start + @as(u32, @intCast(at)) + 1;
    }
    return content.start;
}

fn splitRow(arena: Allocator, bytes: []const u8) Allocator.Error!?[]CellRange {
    if (bytes.len == 0) return null;
    var cells: ArrayList(CellRange) = .empty;
    var i: u32 = if (bytes[0] == '|') 1 else 0;
    var start = i;
    while (i < bytes.len) {
        if (bytes[i] == '\\' and i + 1 < bytes.len and bytes[i + 1] == '|') {
            i += 2;
            continue;
        }
        if (bytes[i] == '|') {
            try appendCellRange(arena, &cells, bytes, start, i);
            i += 1;
            start = i;
            continue;
        }
        i += 1;
    }
    if (start < bytes.len or bytes[bytes.len - 1] != '|') {
        try appendCellRange(arena, &cells, bytes, start, @intCast(bytes.len));
    }
    if (cells.items.len == 0) return null;
    return @as(?[]CellRange, try cells.toOwnedSlice(arena));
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

fn delimiterAlignments(arena: Allocator, content: Content) Allocator.Error!?[]Event.Alignment {
    const ranges = try splitRow(arena, content.bytes.items) orelse return null;
    const alignments = try arena.alloc(Event.Alignment, ranges.len);
    for (ranges, alignments) |range, *alignment| {
        const cell = content.bytes.items[range.start..range.end];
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
    return alignments;
}

fn acceptsLines(data: Data) bool {
    return switch (data) {
        .paragraph, .heading, .code_block, .html_block => true,
        else => false,
    };
}

fn canContain(parent: Data, child: Data) bool {
    return switch (parent) {
        .document, .block_quote, .item => switch (child) {
            .block_quote,
            .list,
            .paragraph,
            .heading,
            .thematic_break,
            .code_block,
            .html_block,
            .table,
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

fn fenceRun(line: []const u8, character: u8) u32 {
    var count: u32 = 0;
    while (count < line.len and line[count] == character) count += 1;
    return count;
}

fn onlySpacesTabs(line: []const u8) bool {
    for (line) |c| if (c != ' ' and c != '\t') return false;
    return true;
}

fn onlyBlank(line: []const u8) bool {
    for (line) |c| if (c != ' ' and c != '\t' and c != '\n' and c != '\r') return false;
    return true;
}

fn setextLevel(line: []const u8) ?u3 {
    if (line.len == 0 or (line[0] != '=' and line[0] != '-')) return null;
    const character = line[0];
    const run = fenceRun(line, character);
    if (!onlySpacesTabs(line[run..])) return null;
    return if (character == '=') 1 else 2;
}

fn thematicBreak(line: []const u8) bool {
    if (line.len == 0 or (line[0] != '*' and line[0] != '_' and line[0] != '-')) return false;
    const character = line[0];
    var count: u32 = 0;
    for (line) |c| {
        if (c == character) {
            count += 1;
        } else if (c != ' ' and c != '\t') {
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
    if (onlySpacesTabs(line[3..])) return null;
    return .{
        .state = if (line[1] == 'x' or line[1] == 'X') .done else .open,
        .marker = .init(start, start + 3),
    };
}

fn trimTrailingBlankLines(content: *Content) void {
    var end = content.end;
    while (end != content.start) {
        const line_end = end - 1;
        const line_start = if (mem.findScalarLast(
            u8,
            content.bytes.items[content.start..line_end],
            '\n',
        )) |at|
            content.start + @as(u32, @intCast(at)) + 1
        else
            content.start;
        if (!onlySpacesTabs(content.bytes.items[line_start..line_end])) break;
        end = line_start;
    }
    content.end = end;
}

test "block structure follows the appendix" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source =
        "> Lorem ipsum dolor\nsit amet.\n" ++
        "> - Qui *quodsi iracundia*\n> - aliquando id\n";
    const tree = try parse(arena.allocator(), source, .full);
    const quote = tree.node(.root).first_child;
    try testing.expect(quote != .none);
    try testing.expect(tree.node(quote).data == .block_quote);
    const paragraph = tree.node(quote).first_child;
    try testing.expectEqualStrings(
        "Lorem ipsum dolor\nsit amet.\n",
        tree.node(paragraph).data.paragraph.slice(),
    );
    const list = tree.node(paragraph).next_sibling;
    try testing.expect(tree.node(list).data == .list);
    try testing.expectEqual(Event.Spacing.tight, tree.node(list).data.list.spacing);
}

test "forward references are global and first wins" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "[foo]\n\n> [foo]: first\n[foo]: second\n";
    const tree = try parse(arena.allocator(), source, .full);
    const reference = tree.references.get("foo").?;
    try testing.expectEqualStrings("first", reference.destination);
}

test "fences and indented code preserve normalized lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "```zig\r\nfoo\r\n```\n\tbar\n";
    const tree = try parse(arena.allocator(), source, .full);
    const fenced = tree.node(.root).first_child;
    try testing.expectEqualStrings("zig\n", tree.node(fenced).data.code_block.info.slice());
    try testing.expectEqualStrings("foo\n", tree.node(fenced).data.code_block.content.slice());
    const indented = tree.node(fenced).next_sibling;
    try testing.expectEqualStrings("bar\n", tree.node(indented).data.code_block.content.slice());
}

test "blank continuation uses the item being matched" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const tree = try parse(arena.allocator(), "- a\n\n  b\n", .full);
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
    const tree = try parse(arena.allocator(), source, .full);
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
    try testing.expectEqualStrings("\n", tree.node(heading).data.heading.content.slice());
}

test "tables split cells and fill missing columns" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source =
        "| abc | defghi |\n" ++
        ":-: | -----------:\n" ++
        "bar\n" ++
        "one | two | ignored\n";
    const tree = try parse(arena.allocator(), source, .full);
    const table = tree.node(.root).first_child;
    try testing.expect(tree.node(table).data == .table);
    try testing.expectEqual(Event.Alignment.center, tree.node(table).data.table.alignments[0]);
    try testing.expectEqual(Event.Alignment.right, tree.node(table).data.table.alignments[1]);
    const head = tree.node(table).first_child;
    const header_row = tree.node(head).first_child;
    const first_header = tree.node(header_row).first_child;
    try testing.expectEqualStrings("abc", tree.node(first_header).data.table_cell.content.slice());
    const body = tree.node(head).next_sibling;
    try testing.expect(body != .none);
    const first_row = tree.node(body).first_child;
    const first_cell = tree.node(first_row).first_child;
    const missing = tree.node(first_cell).next_sibling;
    try testing.expectEqualStrings("bar", tree.node(first_cell).data.table_cell.content.slice());
    try testing.expectEqualStrings("", tree.node(missing).data.table_cell.content.slice());
    const second_row = tree.node(first_row).next_sibling;
    try testing.expect(second_row != .none);
    try testing.expectEqual(@as(u32, 2), tree.node(table).data.table.rows);
}

test "a table uses only the paragraph's last line as its header" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "before\na | b\n--- | ---\nc | d\n";
    const tree = try parse(arena.allocator(), source, .full);
    const paragraph = tree.node(.root).first_child;
    try testing.expect(paragraph != .none);
    try testing.expect(tree.node(paragraph).data == .paragraph);
    try testing.expectEqualStrings("before\n", tree.node(paragraph).data.paragraph.slice());
    const table = tree.node(paragraph).next_sibling;
    try testing.expect(tree.node(table).data == .table);
}

test "escaped pipes stay in table cells" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "| f\\|oo |\n| --- |\nb `\\|` az\n";
    const tree = try parse(arena.allocator(), source, .full);
    const table = tree.node(.root).first_child;
    const head = tree.node(table).first_child;
    const row = tree.node(head).first_child;
    const cell = tree.node(row).first_child;
    try testing.expectEqualStrings("f|oo", tree.node(cell).data.table_cell.content.slice());
}
