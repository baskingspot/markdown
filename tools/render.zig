//! Developer renderer for the differential and pathological drivers.
//!
//! Reads hex-encoded documents from stdin, one per line, and writes one line
//! of hex-encoded HTML for each. Pass `--plain` to disable the GFM
//! extensions, or `--interactive` to flush each answer before reading on. The
//! protocol is hex text so that any input, including NUL and invalid UTF-8,
//! crosses the process boundary intact.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const markdown = @import("markdown");

const hex = "0123456789abcdef";

fn renderHexLine(
    gpa: mem.Allocator,
    html: *Io.Writer.Allocating,
    out: *Io.Writer,
    line: []const u8,
    options: markdown.Parser.Options,
) !void {
    const bytes = try gpa.alloc(u8, line.len / 2);
    defer gpa.free(bytes);
    _ = std.fmt.hexToBytes(bytes, line) catch return error.BadHex;

    html.clearRetainingCapacity();
    try markdown.renderHtml(gpa, bytes, &html.writer, options, .trusted);
    const rendered = html.written();
    for (rendered) |byte| {
        try out.writeAll(&.{ hex[byte >> 4], hex[byte & 0x0f] });
    }
    try out.writeAll("\n");
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var options: markdown.Parser.Options = .{ .extensions = markdown.gfm };
    var interactive = false;
    for (args[1..]) |arg| {
        if (mem.eql(u8, arg, "--plain")) {
            options.extensions = .empty;
        } else if (mem.eql(u8, arg, "--interactive")) {
            interactive = true;
        }
    }

    var in_buf: [64 * 1024]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &in_buf);
    var out_buf: [64 * 1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &stdout.interface;

    var html: Io.Writer.Allocating = .init(gpa);
    defer html.deinit();

    if (interactive) {
        while (try reader.interface.takeDelimiter('\n')) |line| {
            try renderHexLine(gpa, &html, out, line, options);
            try out.flush();
        }
        return;
    }

    const input = try reader.interface.allocRemaining(
        init.arena.allocator(),
        .limited(256 * 1024 * 1024),
    );
    var start: usize = 0;
    while (start < input.len) {
        const end = mem.findScalarPos(u8, input, start, '\n') orelse input.len;
        const line = input[start..end];
        start = if (end < input.len) end + 1 else input.len;
        try renderHexLine(gpa, &html, out, line, options);
    }
    try out.flush();
}
