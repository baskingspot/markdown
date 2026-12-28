//! The block pass alone: lines in, block tree and link definitions out.

const std = @import("std");
const ArenaAllocator = std.heap.ArenaAllocator;

const testingx = @import("testingx");

const input = @import("bench_input.zig");
const block = @import("block.zig");

pub fn benchmarkBlockSpec(b: *testingx.B) !void {
    try parse(b, input.spec);
}

pub fn benchmarkBlockTable(b: *testingx.B) !void {
    try parse(b, input.table);
}

pub fn benchmarkBlockDefinitions(b: *testingx.B) !void {
    try parse(b, comptime input.repeat("[a]: /url 'title'\n", 500));
}

pub fn benchmarkBlockShortLines(b: *testingx.B) !void {
    try parse(b, comptime input.repeat("a\n", 4000));
}

/// Every lazy line is checked against 2,000 open quotes, and must fail at the
/// first one.
pub fn benchmarkBlockLazyQuotes(b: *testingx.B) !void {
    const source = comptime input.repeat(">", 2000) ++ "a\n" ++ input.repeat("b\n", 2000);
    try parse(b, source);
}

/// One line continues 2,000 nested list items, so it must not rescan its
/// indentation for each.
pub fn benchmarkBlockNestedItems(b: *testingx.B) !void {
    const source = comptime input.repeat("- ", 2000) ++ "a\n" ++ input.repeat("  ", 2000) ++ "b\n";
    try parse(b, source);
}

fn parse(b: *testingx.B, source: []const u8) !void {
    b.setBytes(@intCast(source.len));
    b.reportAllocs();
    var arena: ArenaAllocator = .init(b.allocator);
    defer arena.deinit();
    while (try b.loop()) {
        _ = arena.reset(.retain_capacity);
        var tree = try block.parse(arena.allocator(), b.allocator, b.blackBox(source), .full);
        defer tree.deinit(b.allocator);
        b.keepAlive(tree.nodes.len);
    }
}
