//! The raw HTML scanners: the seven block starts, and one inline tag.

const testingx = @import("testingx");

const html_scan = @import("html_scan.zig");

pub fn benchmarkHtmlBlockStart(b: *testingx.B) !void {
    const lines = [_][]const u8{
        "<pre>", "<!-- a -->",      "<?php",                    "<!DOCTYPE html>",
        "<div>", "<x-tag a='b' c>", "<https://example.com> is", "<3 is not a tag",
        "</ul>", "<summary>",       "<blockquote>",             "<span>text",
    };
    var found: u64 = 0;
    defer b.keepAlive(found);
    while (try b.loop()) {
        for (lines) |line| found +%= @intFromBool(html_scan.blockStart(b.blackBox(line)) != null);
    }
}

pub fn benchmarkHtmlInlineTag(b: *testingx.B) !void {
    const tag = "<img src=\"/a.png\" alt='an image' width=20 hidden/>";
    b.setBytes(tag.len);
    var end: usize = 0;
    defer b.keepAlive(end);
    while (try b.loop()) end +%= html_scan.inlineTag(b.blackBox(tag), 0).?;
}
