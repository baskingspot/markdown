//! The document tree: building it, and reading it back.

const testingx = @import("testingx");

const input = @import("bench_input.zig");
const Document = @import("Document.zig");

pub fn benchmarkDocumentInitSpec(b: *testingx.B) !void {
    b.setBytes(input.spec.len);
    b.reportAllocs();
    while (try b.loop()) {
        var document: Document = try .init(b.allocator, b.blackBox(input.spec), .{});
        defer document.deinit();
        b.keepAlive(document.nodes.items.len);
    }
}

pub fn benchmarkDocumentEventsSpec(b: *testingx.B) !void {
    var document: Document = try .init(b.allocator, input.spec, .{});
    defer document.deinit();
    b.setBytes(input.spec.len);
    b.resetTimer();
    var count: u64 = 0;
    defer b.keepAlive(count);
    while (try b.loop()) {
        var events = document.events(.root);
        while (events.next()) |event| count +%= event.span.start;
    }
}

/// Stepping from one top-level block to the next skips each subtree, so this
/// does not depend on how much is inside them.
pub fn benchmarkDocumentChildrenSpec(b: *testingx.B) !void {
    var document: Document = try .init(b.allocator, input.spec, .{});
    defer document.deinit();
    b.resetTimer();
    var count: u64 = 0;
    defer b.keepAlive(count);
    while (try b.loop()) {
        var children = document.children(.root);
        while (children.next()) |index| count +%= document.node(index).span.start;
    }
}
