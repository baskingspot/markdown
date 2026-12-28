//! The HTML writer alone, over events that are already parsed, and its two
//! escaping loops.

const std = @import("std");
const Io = std.Io;

const testingx = @import("testingx");

const input = @import("bench_input.zig");
const Document = @import("Document.zig");
const HtmlWriter = @import("HtmlWriter.zig");

pub fn benchmarkHtmlSpecTrusted(b: *testingx.B) !void {
    try write(b, .trusted);
}

pub fn benchmarkHtmlSpecUntrusted(b: *testingx.B) !void {
    try write(b, .untrusted);
}

pub fn benchmarkHtmlSpecFilter(b: *testingx.B) !void {
    try write(b, .{ .raw_html = .filter, .urls = .any });
}

pub fn benchmarkHtmlWriteTextPlain(b: *testingx.B) !void {
    try escape(b, HtmlWriter.writeText, comptime input.repeat("nothing to escape here, ", 40));
}

pub fn benchmarkHtmlWriteTextEscaped(b: *testingx.B) !void {
    try escape(b, HtmlWriter.writeText, comptime input.repeat("<a href=\"b\">&", 80));
}

pub fn benchmarkHtmlWriteUrl(b: *testingx.B) !void {
    try escape(b, HtmlWriter.writeUrl, "https://example.com/a/b?c=d&e=f#caf\u{e9} au lait");
}

fn write(b: *testingx.B, options: HtmlWriter.Options) !void {
    var document: Document = try .init(b.allocator, input.spec, .{});
    defer document.deinit();
    b.setBytes(input.spec.len);
    b.resetTimer();
    while (try b.loop()) {
        var sink: Io.Writer.Discarding = .init(&.{});
        var html: HtmlWriter = .init(&sink.writer, options);
        var events = document.events(.root);
        while (events.next()) |event| try html.write(event);
        b.keepAlive(sink.fullCount());
    }
}

fn escape(
    b: *testingx.B,
    comptime write_bytes: fn (*Io.Writer, []const u8) Io.Writer.Error!void,
    bytes: []const u8,
) !void {
    b.setBytes(@intCast(bytes.len));
    var buffer: [8192]u8 = undefined;
    var written: usize = 0;
    defer b.keepAlive(written);
    while (try b.loop()) {
        var out: Io.Writer = .fixed(&buffer);
        try write_bytes(&out, b.blackBox(bytes));
        written +%= out.end;
    }
}
