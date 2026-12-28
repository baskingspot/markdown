//! The link scanners: destinations, titles, labels, and definitions, and the
//! label folding and reference decoding behind them.

const std = @import("std");
const ArenaAllocator = std.heap.ArenaAllocator;
const Allocator = std.mem.Allocator;

const testingx = @import("testingx");

const link_scan = @import("link_scan.zig");

pub fn benchmarkLinkDestination(b: *testingx.B) !void {
    try scan(b, link_scan.destination, "https://example.com/a/b_(c)?d=e&f=g \"title\")");
}

pub fn benchmarkLinkTitle(b: *testingx.B) !void {
    try scan(b, link_scan.title, "\"a title of ordinary length, with an \\\" escape\")");
}

pub fn benchmarkLinkLabel(b: *testingx.B) !void {
    try scan(b, link_scan.label, "[a label of ordinary length]");
}

pub fn benchmarkLinkDefinition(b: *testingx.B) !void {
    try scan(b, link_scan.reference, "[label]: <https://example.com/a>\n  'the title'\n");
}

pub fn benchmarkLinkNormalizeAscii(b: *testingx.B) !void {
    try convert(b, link_scan.normalizeLabel, "A Label of  Ordinary\nLength");
}

pub fn benchmarkLinkNormalizeUnicode(b: *testingx.B) !void {
    try convert(b, link_scan.normalizeLabel, "Толпой Straẞe ΑΓΩ");
}

pub fn benchmarkLinkDecodePlain(b: *testingx.B) !void {
    try convert(b, link_scan.decode, "https://example.com/nothing/to/decode");
}

pub fn benchmarkLinkDecodeReferences(b: *testingx.B) !void {
    try convert(b, link_scan.decode, "/a?b=1&amp;c=2&copy;\\(\\)&#x1F600;&nothing;");
}

fn scan(b: *testingx.B, comptime scanner: anytype, bytes: []const u8) !void {
    b.setBytes(@intCast(bytes.len));
    var end: usize = 0;
    defer b.keepAlive(end);
    while (try b.loop()) end +%= scanner(b.blackBox(bytes), 0).?.end;
}

fn convert(
    b: *testingx.B,
    comptime convertBytes: fn (Allocator, []const u8) Allocator.Error![]const u8,
    bytes: []const u8,
) !void {
    b.setBytes(@intCast(bytes.len));
    var arena: ArenaAllocator = .init(b.allocator);
    defer arena.deinit();
    while (try b.loop()) {
        _ = arena.reset(.retain_capacity);
        const converted = try convertBytes(arena.allocator(), b.blackBox(bytes));
        b.keepAlive(converted.ptr);
    }
}
