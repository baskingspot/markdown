//! The whole parse, source to last event, and the same through `HtmlWriter`.

const std = @import("std");
const Io = std.Io;

const testingx = @import("testingx");

const input = @import("bench_input.zig");
const HtmlWriter = @import("HtmlWriter.zig");
const options = @import("options.zig");
const Parser = @import("Parser.zig");

const gfm_math: std.EnumSet(options.Extension) = .initMany(&[_]options.Extension{
    .tables,
    .strikethrough,
    .autolinks,
    .task_items,
    .math,
});
const gfm_footnotes: std.EnumSet(options.Extension) = .initMany(&[_]options.Extension{
    .tables,
    .strikethrough,
    .autolinks,
    .task_items,
    .footnotes,
});

pub fn benchmarkParseSpec(b: *testingx.B) !void {
    try parse(b, input.spec, .{ .extensions = .empty });
}

pub fn benchmarkParseSpecGfm(b: *testingx.B) !void {
    try parse(b, input.spec, .{});
}

/// Setup and teardown weigh most on a short source, such as a comment.
pub fn benchmarkParseShort(b: *testingx.B) !void {
    try parse(b, "One *short* comment with a [link](/a).\n", .{});
}

pub fn benchmarkParseTable(b: *testingx.B) !void {
    try parse(b, input.table, .{});
}

/// README-shaped prose, tables, lists, quotes, and fences parsed with the
/// default GFM set. The real 2 MB skink corpus is measured externally.
pub fn benchmarkParseCorpus(b: *testingx.B) !void {
    try parse(b, input.corpus, .{});
}

/// Inline and display math over prose, with the math extension enabled.
pub fn benchmarkParseMath(b: *testingx.B) !void {
    try parse(b, input.math, .{ .extensions = gfm_math });
}

/// The same extension on prose without dollar signs: the scanner must be
/// nearly free.
pub fn benchmarkParseMathProse(b: *testingx.B) !void {
    try parse(b, input.math_prose, .{ .extensions = gfm_math });
}

/// Footnote definitions, duplicate labels, and references with the footnotes
/// extension enabled.
pub fn benchmarkParseFootnotes(b: *testingx.B) !void {
    try parse(b, input.footnotes, .{ .extensions = gfm_footnotes });
}

pub fn benchmarkRenderSpec(b: *testingx.B) !void {
    b.setBytes(input.spec.len);
    b.reportAllocs();
    while (try b.loop()) {
        var sink: Io.Writer.Discarding = .init(&.{});
        var parser: Parser = try .init(b.allocator, b.blackBox(input.spec), .{});
        defer parser.deinit();
        var html: HtmlWriter = .init(&sink.writer, .trusted);
        while (try parser.next()) |event| try html.write(event);
        b.keepAlive(sink.fullCount());
    }
}

fn parse(b: *testingx.B, source: []const u8, parser_options: Parser.Options) !void {
    b.setBytes(@intCast(source.len));
    b.reportAllocs();
    var events: u64 = 0;
    defer b.keepAlive(events);
    while (try b.loop()) {
        var parser: Parser = try .init(b.allocator, b.blackBox(source), parser_options);
        defer parser.deinit();
        while (try parser.next()) |_| events +%= 1;
    }
}
