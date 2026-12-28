//! The whole parse, source to last event, and the same through `HtmlWriter`.

const std = @import("std");
const Io = std.Io;

const testingx = @import("testingx");

const input = @import("bench_input.zig");
const HtmlWriter = @import("HtmlWriter.zig");
const Parser = @import("Parser.zig");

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

fn parse(b: *testingx.B, source: []const u8, options: Parser.Options) !void {
    b.setBytes(@intCast(source.len));
    b.reportAllocs();
    var events: u64 = 0;
    defer b.keepAlive(events);
    while (try b.loop()) {
        var parser: Parser = try .init(b.allocator, b.blackBox(source), options);
        defer parser.deinit();
        while (try parser.next()) |_| events +%= 1;
    }
}
