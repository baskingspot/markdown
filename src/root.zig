//! Markdown in Zig: CommonMark and GitHub Flavored Markdown, parsed from the
//! specs.
//!
//! `Parser` turns source bytes into a stream of `Event`s that carry byte
//! offsets. `Document` keeps the events as a tree. `HtmlWriter` writes them as
//! the HTML the specs print, and `renderHtml` runs the parser into it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// The parsed source as a tree.
pub const Document = @import("Document.zig");
/// One step of a parsed document, and the elements it opens and closes.
pub const Event = @import("Event.zig");
/// Writes events as HTML.
pub const HtmlWriter = @import("HtmlWriter.zig");
/// The Markdown parser.
pub const Parser = @import("Parser.zig");
pub const Extension = Parser.Extension;
/// The four GFM extensions: the default set for `Parser.Options.extensions`.
pub const gfm = Parser.gfm;

/// Parses `source` and writes it to `out` as HTML. `HtmlWriter.Options` says
/// what happens to raw HTML and to links, and `.untrusted` is the one for
/// source you did not write.
pub fn renderHtml(
    gpa: Allocator,
    source: []const u8,
    out: *Io.Writer,
    parser_options: Parser.Options,
    html_options: HtmlWriter.Options,
) (Parser.InitError || Io.Writer.Error)!void {
    var parser: Parser = try .init(gpa, source, parser_options);
    defer parser.deinit();
    var html: HtmlWriter = .init(out, html_options);
    while (try parser.next()) |event| try html.write(event);
}

test {
    testing.refAllDecls(@This());
}
