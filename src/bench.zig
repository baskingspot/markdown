//! The bench suite: registers each area's bench file. `addMod` discovers the
//! top-level `pub fn benchmark*` declarations, and the printed rows carry the
//! area through their names (`BenchmarkBlockSpec`, `BenchmarkInlineProse`).
//!
//! The files import each other by path, not through the `markdown` module, so
//! a row can time one pass or one table lookup without a public API for it.

const testingx = @import("testingx");

const block = @import("block_bench.zig");
const document = @import("Document_bench.zig");
const html_scan = @import("html_scan_bench.zig");
const html_writer = @import("HtmlWriter_bench.zig");
const inline_pass = @import("inline_bench.zig");
const link_scan = @import("link_scan_bench.zig");
const parser = @import("Parser_bench.zig");
const tables = @import("tables_bench.zig");

pub fn benchmarkMain(b: *testingx.B) !void {
    try b.addMod(parser);
    try b.addMod(block);
    try b.addMod(inline_pass);
    try b.addMod(html_writer);
    try b.addMod(document);
    try b.addMod(link_scan);
    try b.addMod(html_scan);
    try b.addMod(tables);
}
