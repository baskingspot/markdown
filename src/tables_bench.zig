//! The generated tables: entity lookup, and the character classes that the
//! emphasis rules ask about on both sides of every delimiter run.

const testingx = @import("testingx");

const entities = @import("entities.zig");
const unicode = @import("unicode.zig");

pub fn benchmarkEntityHit(b: *testingx.B) !void {
    const names = [_][]const u8{
        "amp", "lt", "copy", "nbsp", "mdash", "ouml", "ngE", "CounterClockwiseContourIntegral",
    };
    try lookup(b, &names);
}

pub fn benchmarkEntityMiss(b: *testingx.B) !void {
    const names = [_][]const u8{
        "a", "nothing", "MadeUpEntity", "ThisIsNotDefined", "zzz", "AM", "x", "hl",
    };
    try lookup(b, &names);
}

pub fn benchmarkUnicodeClassAscii(b: *testingx.B) !void {
    try classify(b, &.{ 'a', ' ', '.', '(', 'Z', '0', '"', '\n' });
}

pub fn benchmarkUnicodeClassWide(b: *testingx.B) !void {
    try classify(b, &.{ 0xe9, 0xa0, 0x2014, 0x4e16, 0x3002, 0x1f600, 0x20ac, 0x3000 });
}

pub fn benchmarkUnicodeCaseFold(b: *testingx.B) !void {
    const points = [_]u21{ 'A', 'z', 0xc9, 0x1e9e, 0x3a9, 0x416, 0x4e16, 0x1f600 };
    var length: usize = 0;
    defer b.keepAlive(length);
    var buffer: [unicode.max_case_fold_bytes]u8 = undefined;
    while (try b.loop()) {
        for (points) |point| length +%= unicode.caseFold(b.blackBox(point), &buffer).len;
    }
}

/// One op is all eight names.
fn lookup(b: *testingx.B, names: *const [8][]const u8) !void {
    var found: u64 = 0;
    defer b.keepAlive(found);
    while (try b.loop()) {
        for (names) |name| found +%= @intFromBool(entities.lookup(b.blackBox(name)) != null);
    }
}

/// One op is all eight code points, each asked both questions.
fn classify(b: *testingx.B, points: *const [8]u21) !void {
    var found: u64 = 0;
    defer b.keepAlive(found);
    while (try b.loop()) {
        for (points) |point| {
            const given = b.blackBox(point);
            found +%= @intFromBool(unicode.isWhitespace(given));
            found +%= @intFromBool(unicode.isPunctuation(given));
        }
    }
}
