//! The inline pass alone, over one paragraph whose block pass is already done.

const std = @import("std");
const ArrayList = std.ArrayList;
const assert = std.debug.assert;
const ArenaAllocator = std.heap.ArenaAllocator;
const math = std.math;

const testingx = @import("testingx");

const input = @import("bench_input.zig");
const block = @import("block.zig");
const inline_pass = @import("inline.zig");

pub fn benchmarkInlineProse(b: *testingx.B) !void {
    try parse(b, input.prose ++ "\n\n[ref]: /r\n");
}

/// No byte here starts anything, so this is the cost of finding that out.
pub fn benchmarkInlinePlain(b: *testingx.B) !void {
    try parse(b, comptime input.repeat("plain text of ordinary size and shape. ", 100));
}

pub fn benchmarkInlineAutolinks(b: *testingx.B) !void {
    try parse(b, input.autolinks);
}

pub fn benchmarkInlineEmails(b: *testingx.B) !void {
    try parse(b, comptime input.repeat("a@b.c ", 1000));
}

pub fn benchmarkInlineOpenBrackets(b: *testingx.B) !void {
    try parse(b, comptime input.repeat("[a", 2000));
}

pub fn benchmarkInlineImages(b: *testingx.B) !void {
    try parse(b, comptime input.repeat("![[]()", 1000));
}

pub fn benchmarkInlineDelimiters(b: *testingx.B) !void {
    try parse(b, comptime input.repeat("*a_ ", 1000));
}

pub fn benchmarkInlineNestedEmphasis(b: *testingx.B) !void {
    const source = comptime input.repeat("*a **a ", 500) ++ "b" ++ input.repeat(" a** a*", 500);
    try parse(b, source);
}

pub fn benchmarkInlineBackticks(b: *testingx.B) !void {
    try parse(b, comptime input.repeat("`a``b", 1000));
}

pub fn benchmarkInlineUnmatchedBackticks(b: *testingx.B) !void {
    // Each escape leaves a single opener. Every possible closer has two backticks.
    try parse(b, comptime input.repeat("\\``x", 20_000));
}

pub fn benchmarkInlineAngles(b: *testingx.B) !void {
    try parse(b, comptime input.repeat("<a b=<!--", 500));
}

pub fn benchmarkInlineReferences(b: *testingx.B) !void {
    try parse(b, comptime input.repeat("&amp;\\*", 1000));
}

pub fn benchmarkInlineMath(b: *testingx.B) !void {
    try parse(b, input.math);
}

fn parse(b: *testingx.B, source: []const u8) !void {
    const gpa = b.allocator;
    var setup: ArenaAllocator = .init(gpa);
    defer setup.deinit();
    var tree = try block.parse(setup.allocator(), gpa, source, .full);
    defer tree.deinit(gpa);
    const paragraph = tree.node(tree.node(.root).first_child);
    assert(paragraph.data == .paragraph);
    var bytes: ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    var offsets: ArrayList(u32) = .empty;
    defer offsets.deinit(gpa);
    const content = try tree.content(paragraph.data.paragraph, gpa, &bytes, &offsets);

    var scratch: ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var strings: ArenaAllocator = .init(gpa);
    defer strings.deinit();
    var lists: inline_pass.Scratch = .{};
    defer lists.deinit(gpa);
    b.setBytes(@intCast(content.slice().len));
    b.reportAllocs();
    b.resetTimer();
    while (try b.loop()) {
        _ = strings.reset(.retain_capacity);
        var expanded: u64 = 0;
        const events = try inline_pass.parse(
            &scratch,
            strings.allocator(),
            gpa,
            &lists,
            b.blackBox(content),
            &tree.references,
            &tree.footnotes,
            .full,
            &expanded,
            math.maxInt(u64),
        );
        defer gpa.free(events);
        b.keepAlive(events.len);
    }
}
