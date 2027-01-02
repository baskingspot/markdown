//! Resource bounds: arena bytes against a fixed multiple of the source, time
//! growth from n to 4n input, and the two amplification caps.

const std = @import("std");
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const markdown = @import("markdown");
const Event = markdown.Event;

// Peak live bytes through a wrapping allocator, including scratch. The target
// from the lead is under 150x for every shape; ratchet down when storage
// shrinks, never up without a measured reason.
const max_arena_multiple: u64 = 150;
const max_time_ratio: f64 = 8.0;
const max_autocompleted_cells: u64 = 0x80000;

const Counting = struct {
    child: Allocator,
    total: u64 = 0,
    live: i64 = 0,
    peak: u64 = 0,

    fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn grow(self: *Counting, delta: usize) void {
        self.total += delta;
        self.live += @intCast(delta);
        if (self.live > 0) self.peak = @max(self.peak, @as(u64, @intCast(self.live)));
    }

    fn shrink(self: *Counting, delta: usize) void {
        self.live -= @intCast(delta);
    }

    fn rawAlloc(ctx: *anyopaque, len: usize, alignment: mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grow(len);
        return ptr;
    }

    fn rawResize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) {
            self.grow(new_len - memory.len);
        } else {
            self.shrink(memory.len - new_len);
        }
        return true;
    }

    fn rawRemap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) {
            self.grow(new_len - memory.len);
        } else {
            self.shrink(memory.len - new_len);
        }
        return ptr;
    }

    fn rawFree(ctx: *anyopaque, memory: []u8, alignment: mem.Alignment, ret_addr: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.shrink(memory.len);
        self.child.rawFree(memory, alignment, ret_addr);
    }

    const vtable: Allocator.VTable = .{
        .alloc = rawAlloc,
        .resize = rawResize,
        .remap = rawRemap,
        .free = rawFree,
    };
};

fn parseOnly(gpa: Allocator, source: []const u8) !void {
    var parser: markdown.Parser = try .init(gpa, source, .{});
    defer parser.deinit();
    while (try parser.next()) |_| {}
}

fn repeat(gpa: Allocator, unit: []const u8, times: usize) ![]u8 {
    const out = try gpa.alloc(u8, unit.len * times);
    for (0..times) |i| @memcpy(out[i * unit.len ..][0..unit.len], unit);
    return out;
}

test "arena bytes stay within a fixed multiple of the source" {
    const gpa = testing.allocator;
    const memory_shapes = [_]Shape{
        .{ .name = "prose", .build = buildWordRepeat, .n = 4000 },
        .{ .name = "heading", .build = buildHeadingUnits, .n = 500 },
        .{ .name = "list", .build = buildListUnits, .n = 1000 },
        .{ .name = "quote", .build = buildQuoteUnits, .n = 1000 },
        .{ .name = "table", .build = buildTableUnits, .n = 500 },
        .{ .name = "links", .build = buildLinksUnits, .n = 500 },
        .{ .name = "code", .build = buildCodeUnits, .n = 500 },
        .{ .name = "emphasis", .build = buildEmphasisUnits, .n = 500 },
        .{ .name = "html", .build = buildHtmlUnits, .n = 500 },
        .{ .name = "delimiters-brackets", .build = buildLinkOpeners, .n = 10_000 },
        .{ .name = "delimiters-emphasis", .build = buildMismatched, .n = 5_000 },
        .{ .name = "delimiters-parens", .build = buildBracketParen, .n = 5_000 },
        .{ .name = "escape-merge", .build = buildEscapeRun, .n = 20_000 },
        .{ .name = "entity-merge", .build = buildEntityRun, .n = 10_000 },
    };
    var within = true;
    for (memory_shapes) |shape| {
        const source = try shape.build(gpa, shape.n);
        defer gpa.free(source);
        var counting: Counting = .{ .child = gpa };
        try parseOnly(counting.allocator(), source);
        const ratio = @as(f64, @floatFromInt(counting.peak)) /
            @as(f64, @floatFromInt(source.len));
        std.debug.print("memory {s}: {d} bytes for {d} source bytes ({d:.1}x)\n", .{
            shape.name, counting.peak, source.len, ratio,
        });
        if (counting.peak > max_arena_multiple * source.len) within = false;
    }
    try testing.expect(within);
}

const Shape = struct {
    name: []const u8,
    build: *const fn (Allocator, usize) Allocator.Error![]u8,
    n: usize,
};

fn buildRepeat(gpa: Allocator, unit: []const u8, n: usize) ![]u8 {
    return repeat(gpa, unit, n);
}

fn buildWordRepeat(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "word ", n);
}

fn buildHeadingUnits(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "# H *e* ~~s~~ `c` [l](/u \"t\")\n\n", n);
}

fn buildListUnits(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "- a\n- b\n\n", n);
}

fn buildQuoteUnits(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "> q\n\n", n);
}

fn buildTableUnits(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "| a | b |\n| - | - |\n| 1 | 2 |\n\n", n);
}

fn buildLinksUnits(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "[a]: /url \"title\"\n\n[a] [a] [a]\n\n", n);
}

fn buildCodeUnits(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "```zig\nfn f() void {}\n```\n\n", n);
}

fn buildEmphasisUnits(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "*e* **s** ~~d~~ `c`\n\n", n);
}

fn buildHtmlUnits(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "<div>\nraw\n</div>\n\n", n);
}

/// "\\*" then n 'w' bytes: merging into a decoded node copies the growing
/// string on every escape.
fn buildEscapeRun(gpa: Allocator, n: usize) ![]u8 {
    const out = try gpa.alloc(u8, 2 + n);
    out[0] = '\\';
    out[1] = '*';
    @memset(out[2..], 'w');
    return out;
}

/// "&amp;" then n copies of "a:": same decoded-node merge through entities.
fn buildEntityRun(gpa: Allocator, n: usize) ![]u8 {
    const out = try gpa.alloc(u8, 5 + 2 * n);
    @memcpy(out[0..5], "&amp;");
    var offset: usize = 5;
    for (0..n) |_| {
        out[offset] = 'a';
        out[offset + 1] = ':';
        offset += 2;
    }
    return out;
}

fn buildEmailSpaced(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "a@b.c ", n);
}

fn buildManyTables(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "a|b\n-|-\nc|d\n\n", n);
}

fn buildManyRefs(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "x\n\n[a]: /u\n\n", n);
}

fn buildEmailTight(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "a@b.c", n);
}

fn buildAngle(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "<", n);
}

fn buildEmphasis(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "a_ ", n);
}

fn buildLinkClosers(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "a]", n);
}

fn buildMismatched(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "*a_ ", n);
}

fn buildBrackets(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "[", n);
}

fn buildQuotes(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "> ", n);
}

fn buildUnclosedLinks(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "[a](b", n);
}

fn buildUnclosedComment(gpa: Allocator, n: usize) ![]u8 {
    const prefix = "</";
    const unit = "<!--";
    const out = try gpa.alloc(u8, prefix.len + unit.len * n);
    @memcpy(out[0..prefix.len], prefix);
    for (0..n) |i| @memcpy(out[prefix.len + i * unit.len ..][0..unit.len], unit);
    return out;
}

fn buildTable(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "aaa\rbbb\n-\x0b\n", n);
}

fn buildNestedEmphasis(gpa: Allocator, n: usize) ![]u8 {
    const open = "*a **a ";
    const close = " a** a*";
    const out = try gpa.alloc(u8, open.len * n + 1 + close.len * n);
    var offset: usize = 0;
    for (0..n) |_| {
        @memcpy(out[offset..][0..open.len], open);
        offset += open.len;
    }
    out[offset] = 'b';
    offset += 1;
    for (0..n) |_| {
        @memcpy(out[offset..][0..close.len], close);
        offset += close.len;
    }
    return out;
}

fn buildImages(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "![[]()", n);
}

fn buildNul(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "\x00", n);
}

fn buildEntitySpace(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "&#32;", n);
}

fn buildBackslash(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "\\", n);
}

fn buildListLeaves(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "1. a\n   > b\n", n);
}

fn buildLinkOpeners(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "[a", n);
}

fn buildLinkEmph(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "[ a_", n);
}

fn buildBracketParen(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "[ (](", n);
}

fn buildNestedBrackets(gpa: Allocator, n: usize) ![]u8 {
    const out = try gpa.alloc(u8, 2 * n + 1);
    @memset(out[0..n], '[');
    out[n] = 'a';
    @memset(out[n + 1 ..], ']');
    return out;
}

/// "- " * n, "a\n", then 2*n spaces and "b\n": nested list indentation that
/// must not rescan its whitespace per level.
fn buildBlockNested(gpa: Allocator, n: usize) ![]u8 {
    const out = try gpa.alloc(u8, 2 * n + 2 + 2 * n + 2);
    var offset: usize = 0;
    for (0..n) |_| {
        out[offset] = '-';
        out[offset + 1] = ' ';
        offset += 2;
    }
    out[offset] = 'a';
    out[offset + 1] = '\n';
    offset += 2;
    @memset(out[offset..][0 .. 2 * n], ' ');
    offset += 2 * n;
    out[offset] = 'b';
    out[offset + 1] = '\n';
    return out;
}

const NestedList = struct {
    name: []const u8,
    n: u32,
    prefix: []const u8 = "",
    text: []const u8,
    blanks: []const u8 = "",

    fn build(self: *const NestedList, gpa: Allocator, depth: u32) ![]u8 {
        const markers = try repeat(gpa, "- ", depth);
        defer gpa.free(markers);
        const tail = try repeat(gpa, self.blanks, depth);
        defer gpa.free(tail);
        return gpa.print("{s}{s}{s}\n{s}", .{ self.prefix, markers, self.text, tail });
    }
};

// The plain case isolates the cost of the lists themselves. In a quote
// the blank lines need their own markers (CommonMark §5.1).
const nested_lists = [_]NestedList{
    .{ .name = "nested-plain", .n = 2_000, .text = "a" },
    .{ .name = "nested-blanks", .n = 500, .text = "a", .blanks = "\n\n" },
    .{ .name = "quoted-blanks", .n = 500, .prefix = "> ", .text = "a", .blanks = ">\n" },
    .{ .name = "nested-markers", .n = 2_000, .text = "x -" },
    .{ .name = "quoted-markers", .n = 2_000, .prefix = "> ", .text = "x -" },
};

fn expectEvent(parser: *markdown.Parser, span: Event.Span, data: Event.Data) !void {
    const got = try parser.next() orelse return error.MissingEvent;
    try testing.expect(got.eql(.{ .span = span, .data = data }));
}

test "nested lists emit one tight item per marker and exclude trailing blanks from spans" {
    const list: Event.Element = .{ .list = .{ .kind = .bullet, .spacing = .tight } };
    const item: Event.Element = .{ .list_item = .{ .task = null } };
    const paragraph: Event.Element = .{ .paragraph = .tight };
    for (nested_lists) |case| {
        const source = try case.build(testing.allocator, case.n);
        defer testing.allocator.free(source);
        var parser: markdown.Parser = try .init(testing.allocator, source, .{});
        defer parser.deinit();

        // Each marker opens one list and one item. All spans end just after
        // the text. No blank separates siblings (CommonMark §5.3).
        const first: u32 = @intCast(case.prefix.len);
        const text = first + 2 * case.n;
        const end: u32 = @intCast(text + case.text.len);
        if (first != 0) try expectEvent(&parser, .init(0, end), .{ .enter = .block_quote });
        var at = first;
        while (at < text) : (at += 2) {
            try expectEvent(&parser, .init(at, end), .{ .enter = list });
            try expectEvent(&parser, .init(at, end), .{ .enter = item });
        }
        try expectEvent(&parser, .init(text, end), .{ .enter = paragraph });
        try expectEvent(&parser, .init(text, end), .{ .text = case.text });
        try expectEvent(&parser, .init(text, end), .{ .exit = paragraph });
        while (at > first) {
            at -= 2;
            try expectEvent(&parser, .init(at, end), .{ .exit = item });
            try expectEvent(&parser, .init(at, end), .{ .exit = list });
        }
        if (first != 0) try expectEvent(&parser, .init(0, end), .{ .exit = .block_quote });
        try testing.expect((try parser.next()) == null);
    }
}

fn buildBacktickRuns(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "e` ", n);
}

fn buildUnmatchedBackticks(gpa: Allocator, n: usize) ![]u8 {
    return buildRepeat(gpa, "\\``x", n);
}

const shapes = [_]Shape{
    .{ .name = "many-tables", .build = buildManyTables, .n = 2_000 },
    .{ .name = "many-refdefs", .build = buildManyRefs, .n = 2_000 },
    .{ .name = "escape-merge", .build = buildEscapeRun, .n = 5_000 },
    .{ .name = "entity-merge", .build = buildEntityRun, .n = 5_000 },
    .{ .name = "emails-spaced", .build = buildEmailSpaced, .n = 2_500 },
    .{ .name = "emails-tight", .build = buildEmailTight, .n = 2_500 },
    .{ .name = "nul", .build = buildNul, .n = 6_000 },
    .{ .name = "entity-space", .build = buildEntitySpace, .n = 6_000 },
    .{ .name = "backslash", .build = buildBackslash, .n = 10_000 },
    .{ .name = "lists", .build = buildListUnits, .n = 1_000 },
    .{ .name = "block-nested", .build = buildBlockNested, .n = 1_000 },
    .{ .name = "list-leaves", .build = buildListLeaves, .n = 500 },
    .{ .name = "link-openers", .build = buildLinkOpeners, .n = 20_000 },
    .{ .name = "link-emph", .build = buildLinkEmph, .n = 15_000 },
    .{ .name = "bracket-paren", .build = buildBracketParen, .n = 20_000 },
    .{ .name = "nested-brackets", .build = buildNestedBrackets, .n = 20_000 },
    .{ .name = "angle-brackets", .build = buildAngle, .n = 10_000 },
    .{ .name = "emphasis-closers", .build = buildEmphasis, .n = 20_000 },
    .{ .name = "link-closers", .build = buildLinkClosers, .n = 20_000 },
    .{ .name = "mismatched-delimiters", .build = buildMismatched, .n = 10_000 },
    .{ .name = "brackets", .build = buildBrackets, .n = 10_000 },
    .{ .name = "block-quotes", .build = buildQuotes, .n = 10_000 },
    .{ .name = "unclosed-links", .build = buildUnclosedLinks, .n = 5_000 },
    .{ .name = "unclosed-comment", .build = buildUnclosedComment, .n = 10_000 },
    .{ .name = "table-rows", .build = buildTable, .n = 1_000 },
    .{ .name = "nested-strong-emphasis", .build = buildNestedEmphasis, .n = 1_000 },
    .{ .name = "images", .build = buildImages, .n = 1_000 },
    .{ .name = "backtick-runs", .build = buildBacktickRuns, .n = 10_000 },
    .{ .name = "unmatched-backticks", .build = buildUnmatchedBackticks, .n = 5_000 },
};

fn parseTime(gpa: Allocator, source: []const u8) !u64 {
    const start = Io.Timestamp.now(testing.io, .awake);
    try parseOnly(gpa, source);
    const end = Io.Timestamp.now(testing.io, .awake);
    return @intCast(start.durationTo(end).nanoseconds);
}

fn bestTime(gpa: Allocator, source: []const u8) !u64 {
    var best: u64 = math.maxInt(u64);
    for (0..3) |_| best = @min(best, try parseTime(gpa, source));
    return best;
}

test "parsing time grows linearly from n to 4n" {
    try expectLinear(&shapes);
}

test "nested lists take linear time from n to 4n, inside and outside quotes" {
    try expectLinear(&nested_lists);
}

fn expectLinear(cases: anytype) !void {
    const gpa = testing.allocator;
    var linear = true;
    for (cases) |shape| {
        const small = try shape.build(gpa, shape.n);
        defer gpa.free(small);
        const big = try shape.build(gpa, shape.n * 4);
        defer gpa.free(big);
        // Warm both sizes before the timed runs.
        try parseOnly(gpa, small);
        try parseOnly(gpa, big);
        const small_ns = try bestTime(gpa, small);
        const big_ns = try bestTime(gpa, big);
        const ratio = @as(f64, @floatFromInt(big_ns)) /
            @as(f64, @floatFromInt(@max(small_ns, 1)));
        std.debug.print("linear {s}: n={d} ({d:.2}ms) 4n={d} ({d:.2}ms) ratio {d:.2}\n", .{
            shape.name,
            small.len,
            @as(f64, @floatFromInt(small_ns)) / 1e6,
            big.len,
            @as(f64, @floatFromInt(big_ns)) / 1e6,
            ratio,
        });
        // A linear parser stays near 4; a quadratic one grows near 16. On a
        // busy machine the minimum of three runs is the stable estimate.
        if (ratio > max_time_ratio) linear = false;
    }
    try testing.expect(linear);
}

test "reference expansion stops at the amplification cap" {
    const gpa = testing.allocator;
    const destination_len: usize = 1000;
    const uses: usize = 30_000;
    const source = try gpa.alloc(u8, 5 + destination_len + 2 + uses * 4);
    defer gpa.free(source);
    @memcpy(source[0..5], "[a]: ");
    @memset(source[5 .. 5 + destination_len], '/');
    source[5 + destination_len] = '\n';
    source[6 + destination_len] = '\n';
    var offset: usize = 7 + destination_len;
    for (0..uses) |_| {
        @memcpy(source[offset..][0..4], "[a] ");
        offset += 4;
    }
    const limit: u64 = @max(100_000, source.len);
    const expected_links: u64 = limit / destination_len;

    var parser: markdown.Parser = try .init(gpa, source, .{});
    defer parser.deinit();
    var links: u64 = 0;
    while (try parser.next()) |event| {
        switch (event.data) {
            .enter => |element| switch (element) {
                .link => links += 1,
                else => {},
            },
            else => {},
        }
    }
    std.debug.print("reference cap: {d} links of {d} uses (limit {d})\n", .{
        links, uses, limit,
    });
    try testing.expectEqual(expected_links, links);
    try testing.expect(links < uses);
}

test "table autocompletion stops at 0x80000 cells" {
    const gpa = testing.allocator;
    const columns: usize = 100;
    const rows: usize = 5_500;
    const header_len = columns * 2 - 1;
    const delimiter_len = columns * 4 - 1;
    const source = try gpa.alloc(u8, header_len + 1 + delimiter_len + 1 + rows * 2);
    defer gpa.free(source);
    var offset: usize = 0;
    for (0..columns) |i| {
        if (i != 0) {
            source[offset] = '|';
            offset += 1;
        }
        source[offset] = 'c';
        offset += 1;
    }
    source[offset] = '\n';
    offset += 1;
    for (0..columns) |i| {
        if (i != 0) {
            source[offset] = '|';
            offset += 1;
        }
        @memcpy(source[offset..][0..3], "---");
        offset += 3;
    }
    source[offset] = '\n';
    offset += 1;
    for (0..rows) |_| {
        source[offset] = 'x';
        source[offset + 1] = '\n';
        offset += 2;
    }

    // Before each body row: completed = rows_so_far * columns - nonempty.
    // A body row has one real cell, so it adds columns-1 completed cells.
    const accepted = (max_autocompleted_cells / (columns - 1)) + 1;
    var parser: markdown.Parser = try .init(gpa, source, .{});
    defer parser.deinit();
    var table_rows: u64 = 0;
    while (try parser.next()) |event| {
        switch (event.data) {
            .enter => |element| switch (element) {
                .table_row => table_rows += 1,
                else => {},
            },
            else => {},
        }
    }
    std.debug.print("table cap: {d} rows (accepted body {d} + header)\n", .{
        table_rows, accepted,
    });
    try testing.expectEqual(accepted + 1, table_rows);
    try testing.expect(table_rows < rows + 1);
}
