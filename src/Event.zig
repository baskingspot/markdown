//! One step of a parsed document: an element opens, an element closes, or a
//! piece of content arrives. `Parser` produces events, and everything above it
//! consumes them.
//!
//! Every slice in an event borrows from the source or from the parser, and
//! stays valid until either goes away.

const std = @import("std");
const ascii = std.ascii;
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;

const Event = @This();

/// The source the event came from. For `.enter` and `.exit` it is the whole
/// element, markers included. For content it is the bytes that produced the
/// content, so `&amp;` has a five-byte span and the text `&`.
span: Span,
data: Data,

pub const Data = union(enum) {
    enter: Element,
    /// Carries the same element as the matching `.enter`, so a consumer that
    /// writes closing markup needs no stack.
    exit: Element,
    /// Literal text, with escapes and character references resolved. One run
    /// of text can arrive as several events. Only a code block's text holds
    /// line endings, each as `\n`: a code span has a space there, and other
    /// text a break event.
    text: []const u8,
    /// Raw HTML, uninterpreted, inside `.html_block` or `.html_inline`. It can
    /// arrive in pieces, as text does, but a piece never ends inside a tag's
    /// name.
    html: []const u8,
    /// Opaque math source inside `.inline_math` or `.display_math`. Backslashes,
    /// braces, and character references stay as written. Each line ending is
    /// `\n`.
    math: []const u8,
    soft_break,
    hard_break,
    thematic_break,
};

comptime {
    assert(@sizeOf(Event) == 56);
}

/// A range of byte offsets into the source: `start` is in, `end` is out.
pub const Span = struct {
    start: u32,
    end: u32,

    pub fn init(start: u32, end: u32) Span {
        assert(start <= end);
        return .{ .start = start, .end = end };
    }

    pub fn len(self: Span) u32 {
        return self.end - self.start;
    }

    /// The bytes of `source` the span covers.
    pub fn slice(self: Span, source: []const u8) []const u8 {
        return source[self.start..self.end];
    }
};

/// An element that holds others. CommonMark's names, with the table and
/// strikethrough elements of GFM.
pub const Element = union(enum) {
    block_quote,
    list: List,
    list_item: ListItem,
    paragraph: Spacing,
    heading: Heading,
    code_block: CodeBlock,
    html_block,
    table: Table,
    /// Holds the one header row.
    table_head,
    /// Holds the data rows. A table with no data rows has no body.
    table_body,
    table_row,
    table_cell: TableCell,
    emphasis,
    strong,
    strikethrough,
    code_span,
    html_inline,
    /// Inline math, `$...$`. Its content is one `.math` event.
    inline_math,
    /// Display math, `$$...$$`. Its content is one `.math` event.
    display_math,
    link: Link,
    /// The content is the image description, which can hold any inline.
    image: Link,
    /// A `[^label]:` definition. Its children are the definition's blocks.
    footnote_definition: Footnote,
    /// A `[^label]` reference that has a definition. It has no children.
    footnote_reference: Footnote,
};

pub const Footnote = struct {
    /// The label, normalized like a CommonMark link label: Unicode case fold,
    /// whitespace trimmed and collapsed. Definitions and references match by
    /// byte equality on this value.
    label: []const u8,
};

/// Whether paragraphs stand apart. The spec renders a paragraph directly
/// inside an item of a tight list without its `<p>`.
pub const Spacing = enum { tight, loose };

pub const List = struct {
    kind: Kind,
    /// `.loose` when a blank line separates any two of the list's items, or
    /// two blocks directly inside one of them.
    spacing: Spacing,

    pub const Kind = union(enum) {
        bullet,
        /// The number of the first item. Later numbers do not count.
        ordered: u32,
    };
};

pub const ListItem = struct {
    /// Set when the item starts with a GFM task marker.
    task: ?Task,
};

pub const Task = struct {
    state: State,
    /// The three bytes `[ ]` or `[x]`.
    marker: Span,

    pub const State = enum { open, done };
};

pub const Heading = struct {
    /// 1 to 6.
    level: u3,
};

pub const CodeBlock = union(enum) {
    indented,
    /// The info string, with escapes and character references resolved.
    /// Empty when the fence has none.
    fenced: []const u8,

    /// The first word of the info string, which names the language by
    /// convention. Null when there is no such word.
    pub fn language(self: CodeBlock) ?[]const u8 {
        const info = switch (self) {
            .indented => return null,
            .fenced => |info| info,
        };
        var words = mem.tokenizeAny(u8, info, &ascii.whitespace);
        return words.next();
    }
};

pub const Table = struct {
    /// One entry per column.
    alignments: []const Alignment,
};

pub const Alignment = enum { none, left, center, right };

pub const TableCell = struct {
    kind: Kind,
    alignment: Alignment,

    pub const Kind = enum { header, data };
};

pub const Link = struct {
    /// With escapes and character references resolved, and `mailto:` or
    /// `http://` added where an autolink implies it. It is not
    /// percent-encoded.
    destination: []const u8,
    /// Null when the link has no title, which is distinct from an empty one.
    title: ?[]const u8,
};

/// Whether `self` and `other` carry equal spans and equal bytes, wherever the
/// bytes live.
pub fn eql(self: Event, other: Event) bool {
    if (!std.meta.eql(self.span, other.span)) return false;
    return deepEql(self.data, other.data);
}

/// `std.meta.eql` compares slices by address, and two parses decode the same
/// reference to different addresses.
fn deepEql(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    switch (@typeInfo(T)) {
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                inline else => |payload, tag| deepEql(payload, @field(b, @tagName(tag))),
            };
        },
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (!deepEql(@field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        .optional => {
            const x = a orelse return b == null;
            return deepEql(x, b orelse return false);
        },
        .pointer => |pointer| return mem.eql(pointer.child, a, b),
        else => return a == b,
    }
}

comptime {
    // Events are returned by value from `next` and stored by the document.
    assert(@sizeOf(Event) <= 64);
}

test "eql compares bytes, not addresses" {
    var other = "href".*;
    const a: Event = .{ .span = .init(0, 4), .data = .{ .enter = .{
        .link = .{ .destination = "href", .title = null },
    } } };
    var b = a;
    b.data.enter.link.destination = &other;
    try testing.expect(a.eql(b));

    b.data.enter.link.title = "";
    try testing.expect(!a.eql(b));
    b.data = .soft_break;
    try testing.expect(!a.eql(b));
    b = a;
    b.span.end = 5;
    try testing.expect(!a.eql(b));
}

test "language is the first word of the info string" {
    const cases = [_]struct { CodeBlock, ?[]const u8 }{
        .{ .indented, null },
        .{ .{ .fenced = "" }, null },
        .{ .{ .fenced = "zig" }, "zig" },
        .{ .{ .fenced = "zig title=x" }, "zig" },
    };
    for (cases) |case| {
        const block, const want = case;
        const got = block.language();
        if (want) |w| {
            try testing.expectEqualStrings(w, got.?);
        } else {
            try testing.expectEqual(null, got);
        }
    }
}
