//! A parsed document as a tree, for code that has to look around: up at a
//! parent, ahead at a sibling, or at one subtree twice.
//!
//! The nodes sit in one array in document order. A node's subtree is the
//! range that starts at the node, so skipping or walking one needs no
//! pointers. `events` gives back the events the tree was built from.

const std = @import("std");
const ArrayList = std.ArrayList;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Event = @import("Event.zig");
const Parser = @import("Parser.zig");

const Document = @This();

gpa: Allocator,
/// Owns the strings that are not in the source.
parser: Parser,
nodes: ArrayList(Node),

pub const Node = struct {
    span: Event.Span,
    /// The root is its own parent.
    parent: Index,
    /// The index after the node's last descendant.
    end: Index,
    data: Data,

    pub const Index = enum(u32) {
        /// The document itself.
        root = 0,
        _,

        fn after(self: Index) Index {
            return @fromBackingInt(@backingInt(self) + 1);
        }
    };

    pub const Data = union(enum) {
        document,
        element: Event.Element,
        text: []const u8,
        html: []const u8,
        math: []const u8,
        soft_break,
        hard_break,
        thematic_break,
    };
};

/// Parses `source` into a tree. The tree borrows from `source`, which must
/// outlive it.
pub fn init(gpa: Allocator, source: []const u8, options: Parser.Options) Parser.InitError!Document {
    var self: Document = .{
        .gpa = gpa,
        .parser = try .init(gpa, source, options),
        .nodes = .empty,
    };
    errdefer self.deinit();

    try self.nodes.append(gpa, .{
        .span = .init(0, @intCast(source.len)),
        .parent = .root,
        .end = .root,
        .data = .document,
    });
    var open: Node.Index = .root;
    while (try self.parser.next()) |event| {
        const data: Node.Data = switch (event.data) {
            .enter => |element| .{ .element = element },
            .exit => {
                const closed = &self.nodes.items[@backingInt(open)];
                closed.end = self.end();
                open = closed.parent;
                continue;
            },
            inline .text, .html, .math => |bytes, tag| @unionInit(Node.Data, @tagName(tag), bytes),
            inline else => |_, tag| @field(Node.Data, @tagName(tag)),
        };
        // More nodes than an index can name takes a source of over a gigabyte.
        if (self.nodes.items.len == math.maxInt(u32)) return error.SourceTooLong;
        const index = self.end();
        try self.nodes.append(gpa, .{
            .span = event.span,
            .parent = open,
            .end = index.after(),
            .data = data,
        });
        if (event.data == .enter) open = index;
    }
    self.nodes.items[0].end = self.end();
    return self;
}

pub fn deinit(self: *Document) void {
    self.nodes.deinit(self.gpa);
    self.parser.deinit();
    self.* = undefined;
}

pub fn node(self: *const Document, index: Node.Index) *const Node {
    return &self.nodes.items[@backingInt(index)];
}

/// The nodes directly inside `index`, in order.
pub fn children(self: *const Document, index: Node.Index) Children {
    return .{ .document = self, .index = index.after(), .end = self.node(index).end };
}

pub const Children = struct {
    document: *const Document,
    index: Node.Index,
    end: Node.Index,

    pub fn next(self: *Children) ?Node.Index {
        if (self.index == self.end) return null;
        const index = self.index;
        self.index = self.document.node(index).end;
        return index;
    }
};

/// The events of the subtree at `index`, which are the parser's events for
/// that part of the source. `.root` gives the whole document's.
pub fn events(self: *const Document, index: Node.Index) Events {
    return .{
        .document = self,
        .index = if (index == .root) index.after() else index,
        .end = self.node(index).end,
        .top = index,
        .open = if (index == .root) .root else self.node(index).parent,
    };
}

pub const Events = struct {
    document: *const Document,
    index: Node.Index,
    end: Node.Index,
    top: Node.Index,
    /// The innermost element whose `.exit` is still to come.
    open: Node.Index,

    pub fn next(self: *Events) ?Event {
        const inside = @backingInt(self.open) >= @backingInt(self.top) and self.open != .root;
        if (inside) {
            const parent = self.document.node(self.open);
            if (parent.end == self.index) {
                self.open = parent.parent;
                return .{ .span = parent.span, .data = .{ .exit = parent.data.element } };
            }
        }
        if (self.index == self.end) return null;

        const index = self.index;
        const current = self.document.node(index);
        self.index = index.after();
        return .{ .span = current.span, .data = switch (current.data) {
            .document => unreachable,
            .element => |element| enter: {
                self.open = index;
                break :enter .{ .enter = element };
            },
            inline .text, .html, .math => |bytes, tag| @unionInit(Event.Data, @tagName(tag), bytes),
            inline else => |_, tag| @field(Event.Data, @tagName(tag)),
        } };
    }
};

fn end(self: *const Document) Node.Index {
    return @fromBackingInt(@as(u32, @intCast(self.nodes.items.len)));
}

const sample =
    \\# A *b*
    \\
    \\> - one
    \\> - two `c`
    \\
    \\***
    \\
;

test "the tree gives back the parser's events" {
    const gpa = testing.allocator;
    var document: Document = try .init(gpa, sample, .{});
    defer document.deinit();
    var parser: Parser = try .init(gpa, sample, .{});
    defer parser.deinit();

    var from_tree = document.events(.root);
    while (try parser.next()) |want| {
        try testing.expect(want.eql(from_tree.next().?));
    }
    try testing.expectEqual(null, from_tree.next());
}

test "a paragraph of several lines keeps its own text" {
    const gpa = testing.allocator;
    var document: Document = try .init(gpa, "a\nb\n\nc\nd\n", .{});
    defer document.deinit();
    var text: ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var all = document.events(.root);
    while (all.next()) |event| {
        if (event.data == .text) try text.appendSlice(gpa, event.data.text);
    }
    try testing.expectEqualStrings("abcd", text.items);
}

test "children skips over descendants, and a subtree's events stop at its end" {
    const gpa = testing.allocator;
    var document: Document = try .init(gpa, sample, .{});
    defer document.deinit();

    var top = document.children(.root);
    const heading = top.next().?;
    const quote = top.next().?;
    const rule = top.next().?;
    try testing.expectEqual(null, top.next());
    try testing.expectEqual(1, document.node(heading).data.element.heading.level);
    try testing.expectEqual(.thematic_break, std.meta.activeTag(document.node(rule).data));

    var depth: i32 = 0;
    var text_len: usize = 0;
    var subtree = document.events(quote);
    while (subtree.next()) |event| switch (event.data) {
        .enter => depth += 1,
        .exit => depth -= 1,
        .text => |bytes| text_len += bytes.len,
        else => {},
    };
    try testing.expectEqual(0, depth);
    try testing.expectEqual("onetwo c".len, text_len);

    var leaf = document.events(rule);
    try testing.expectEqual(.thematic_break, std.meta.activeTag(leaf.next().?.data));
    try testing.expectEqual(null, leaf.next());
}

test "allocation failures release every document allocation" {
    const source =
        "# heading\n\n" ++
        "> quote\n>\n" ++
        "> - [x] task **strong** *em* ~~del~~ `code` [link](url \"title\") ![img](src)\n\n" ++
        "- item\n\n" ++
        "```zig\nfn f() {}\n```\n\n" ++
        "    indented\n\n" ++
        "<div>\nraw\n</div>\n\n" ++
        "| a | b |\n| - | :-: |\n| x | y |\n\n" ++
        "[a]: /u \"t\"\n\n" ++
        "[a] www.example.com a@b.c &amp; <span>x</span>\n";
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, input: []const u8) !void {
            var document: Document = try .init(gpa, input, .{});
            defer document.deinit();
        }
    }.run, .{source});
}
