//! Link and reference scanners shared by the block and inline passes.

const std = @import("std");
const ArrayList = std.ArrayList;
const ascii = std.ascii;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const unicode = std.unicode;

const entities = @import("entities.zig");
const unicode_data = @import("unicode.zig");

pub const max_label_characters: u16 = 999;
pub const max_destination_parentheses: u8 = 32;

pub const Label = struct {
    raw: []const u8,
    end: usize,
};

pub const Destination = struct {
    raw: []const u8,
    end: usize,
};

pub const Title = struct {
    raw: []const u8,
    end: usize,
};

pub const Reference = struct {
    label: []const u8,
    destination: []const u8,
    title: ?[]const u8,
    end: usize,
};

/// Scan a bracketed link label. Unescaped square brackets are forbidden.
pub fn label(input: []const u8, start: usize) ?Label {
    if (start >= input.len or input[start] != '[') return null;
    var i = start + 1;
    var characters: u16 = 0;
    var non_whitespace = false;
    while (i < input.len) {
        const c = input[i];
        if (c == ']') {
            if (!non_whitespace) return null;
            return .{ .raw = input[start + 1 .. i], .end = i + 1 };
        }
        if (c == '[') return null;
        if (c != ' ' and c != '\t' and c != '\n' and c != '\r') non_whitespace = true;
        if (c == '\\' and i + 1 < input.len and isEscapable(input[i + 1])) {
            characters += 2;
            i += 2;
        } else {
            const len = characterLength(input[i..]);
            characters += 1;
            i += len;
        }
        if (characters > max_label_characters) return null;
    }
    return null;
}

/// Scan a link destination. The bare form must be nonempty. The angle form
/// may be empty. The return excludes angle brackets from `raw`.
pub fn destination(input: []const u8, start: usize) ?Destination {
    if (start >= input.len) return null;
    if (input[start] == '<') return angleDestination(input, start);
    return bareDestination(input, start);
}

fn angleDestination(input: []const u8, start: usize) ?Destination {
    var i = start + 1;
    while (i < input.len) {
        switch (input[i]) {
            '>' => return .{ .raw = input[start + 1 .. i], .end = i + 1 },
            '<', '\n', '\r' => return null,
            '\\' => {
                if (i + 1 < input.len and isEscapable(input[i + 1])) {
                    i += 2;
                } else {
                    i += 1;
                }
            },
            else => i += 1,
        }
    }
    return null;
}

fn bareDestination(input: []const u8, start: usize) ?Destination {
    var i = start;
    var depth: u8 = 0;
    while (i < input.len) {
        const c = input[i];
        if ((c != 0 and c <= 0x20) or c == 0x7f) break;
        if (c == '\\' and i + 1 < input.len and isEscapable(input[i + 1])) {
            i += 2;
            continue;
        }
        if (c == '(') {
            depth += 1;
            if (depth > max_destination_parentheses) return null;
        } else if (c == ')') {
            if (depth == 0) break;
            depth -= 1;
        }
        i += 1;
    }
    if (i == start or depth != 0) return null;
    return .{ .raw = input[start..i], .end = i };
}

/// Scan a quoted or parenthesized link title. `raw` excludes the delimiters.
pub fn title(input: []const u8, start: usize) ?Title {
    if (start >= input.len) return null;
    const opener = input[start];
    const closer: u8 = switch (opener) {
        '"', '\'' => opener,
        '(' => ')',
        else => return null,
    };
    var i = start + 1;
    var previous_line_end = false;
    while (i < input.len) {
        const c = input[i];
        if (c == closer) return .{ .raw = input[start + 1 .. i], .end = i + 1 };
        if (opener == '(' and c == '(') return null;
        if (c == '\\' and i + 1 < input.len and isEscapable(input[i + 1])) {
            previous_line_end = false;
            i += 2;
            continue;
        }
        if (c == '\n' or c == '\r') {
            if (previous_line_end) return null;
            previous_line_end = true;
            i += 1;
            if (c == '\r' and i < input.len and input[i] == '\n') i += 1;
            continue;
        }
        if (previous_line_end and c != ' ' and c != '\t') previous_line_end = false;
        i += 1;
    }
    return null;
}

/// Parse one link reference definition at the start of a paragraph. The
/// returned end is the first byte after its final line ending.
pub fn reference(input: []const u8, start: usize) ?Reference {
    const lab = label(input, start) orelse return null;
    var i = lab.end;
    if (i >= input.len or input[i] != ':') return null;
    i += 1;
    i = spacesAndOneLineEnding(input, i);
    const dest = destination(input, i) orelse return null;
    i = dest.end;

    const before_title = i;
    const after_space = spacesAndOneLineEnding(input, i);
    var parsed_title: ?Title = null;
    if (after_space != i) {
        parsed_title = title(input, after_space);
        if (parsed_title) |t| i = t.end;
    }
    if (parsed_title == null) i = before_title;

    const after_title_space = skipSpacesTabs(input, i);
    if (lineEndingEnd(input, after_title_space)) |end| {
        return .{
            .label = lab.raw,
            .destination = dest.raw,
            .title = if (parsed_title) |t| t.raw else null,
            .end = end,
        };
    }
    if (parsed_title != null) {
        const retry = skipSpacesTabs(input, before_title);
        if (lineEndingEnd(input, retry)) |end| {
            return .{
                .label = lab.raw,
                .destination = dest.raw,
                .title = null,
                .end = end,
            };
        }
    }
    return null;
}

/// Skip spaces and tabs, then permit at most one line ending and another run
/// of spaces and tabs. This is the reference definition's `spnl` rule.
pub fn spacesAndOneLineEnding(input: []const u8, start: usize) usize {
    var i = skipSpacesTabs(input, start);
    if (lineEndingEnd(input, i)) |end| i = skipSpacesTabs(input, end);
    return i;
}

pub fn skipSpacesTabs(input: []const u8, start: usize) usize {
    var i = start;
    while (i < input.len and (input[i] == ' ' or input[i] == '\t')) i += 1;
    return i;
}

pub fn lineEndingEnd(input: []const u8, start: usize) ?usize {
    if (start >= input.len) return start;
    return switch (input[start]) {
        '\n' => start + 1,
        '\r' => if (start + 1 < input.len and input[start + 1] == '\n')
            start + 2
        else
            start + 1,
        else => null,
    };
}

/// A footnote label is nonempty, with no `[`, `]`, or ASCII whitespace.
pub fn footnoteLabelValid(raw: []const u8) bool {
    if (raw.len == 0) return false;
    for (raw) |c| {
        if (c == '[' or c == ']') return false;
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c) {
            return false;
        }
    }
    return true;
}

/// Fold a label for lookup: Unicode case fold, trim, and collapse whitespace.
/// Backslashes stay in the label, as CommonMark's matching rule requires.
pub fn normalizeLabel(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out: ArrayList(u8) = .empty;
    var pending_space = false;
    var i: usize = 0;
    while (i < raw.len) {
        const len = characterLength(raw[i..]);
        const cp = decodeCharacter(raw[i..][0..len]);
        if (cp) |codepoint| {
            if (codepoint == ' ' or codepoint == '\t' or codepoint == '\n' or codepoint == '\r') {
                pending_space = out.items.len != 0;
                i += len;
                continue;
            }
            if (pending_space) try out.append(arena, ' ');
            pending_space = false;
            var fold_buffer: [unicode_data.max_case_fold_bytes]u8 = undefined;
            const folded = unicode_data.caseFold(codepoint, &fold_buffer);
            try out.appendSlice(arena, folded);
        } else {
            if (pending_space) try out.append(arena, ' ');
            pending_space = false;
            try out.append(arena, raw[i]);
        }
        i += len;
    }
    return out.toOwnedSlice(arena);
}

/// Resolve backslash escapes, character references, and NUL in one allocated
/// byte string. The input can be a destination, title, info string, or text.
pub fn decode(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    return decodeWithEscapes(arena, raw, true);
}

/// Resolve character references and NUL without treating backslashes specially.
pub fn decodeEntities(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    return decodeWithEscapes(arena, raw, false);
}

/// Replace NUL without changing any other byte, including entity spelling.
/// A slice with no NUL returns where it is, so the common case allocates
/// nothing.
pub fn replaceNul(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (mem.findScalar(u8, raw, 0) == null) return raw;
    var out: ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, raw.len);
    for (raw) |c| {
        if (c == 0) {
            try out.appendSlice(arena, unicode.replacement_character_utf8[0..]);
        } else {
            try out.append(arena, c);
        }
    }
    return out.toOwnedSlice(arena);
}

fn decodeWithEscapes(
    arena: Allocator,
    raw: []const u8,
    escapes: bool,
) Allocator.Error![]const u8 {
    var out: ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == 0) {
            try out.appendSlice(arena, unicode.replacement_character_utf8[0..]);
            i += 1;
            continue;
        }
        if (escapes and raw[i] == '\\' and i + 1 < raw.len and isEscapable(raw[i + 1])) {
            try out.append(arena, raw[i + 1]);
            i += 2;
            continue;
        }
        if (raw[i] == '&') {
            const used = try appendEntity(arena, &out, raw[i..]);
            if (used != 0) {
                i += used;
                continue;
            }
        }
        try out.append(arena, raw[i]);
        i += 1;
    }
    return out.toOwnedSlice(arena);
}

fn appendEntity(arena: Allocator, out: *ArrayList(u8), input: []const u8) Allocator.Error!usize {
    if (input.len < 3 or input[0] != '&') return 0;
    if (input[1] == '#') return appendNumericEntity(arena, out, input);
    const search_end = @min(input.len, entities.max_name_len + 2);
    const semicolon = mem.findScalar(u8, input[1..search_end], ';') orelse return 0;
    const name_end = semicolon + 1;
    if (name_end - 1 > entities.max_name_len) return 0;
    const replacement = entities.lookup(input[1..name_end]) orelse return 0;
    try out.appendSlice(arena, replacement);
    return name_end + 1;
}

fn appendNumericEntity(
    arena: Allocator,
    out: *ArrayList(u8),
    input: []const u8,
) Allocator.Error!usize {
    var base: u8 = 10;
    var i: usize = 2;
    if (i < input.len and (input[i] == 'x' or input[i] == 'X')) {
        base = 16;
        i += 1;
    }
    const digit_start = i;
    var value: u32 = 0;
    const max_digits: usize = if (base == 16) 6 else 7;
    while (i < input.len and i - digit_start < max_digits) : (i += 1) {
        const digit = std.fmt.charToDigit(input[i], base) catch break;
        value = value * base + digit;
    }
    if (i == digit_start or i >= input.len or input[i] != ';') return 0;
    const cp: u21 = if (value == 0 or value > 0x10ffff or
        (value >= 0xd800 and value <= 0xdfff)) 0xfffd else @intCast(value);
    var buffer: [4]u8 = undefined;
    const len = unicode.utf8Encode(cp, &buffer) catch unreachable;
    try out.appendSlice(arena, buffer[0..len]);
    return i + 1;
}

pub fn isEscapable(c: u8) bool {
    return ascii.isPunctuation(c);
}

fn characterLength(input: []const u8) usize {
    const len = unicode.utf8ByteSequenceLength(input[0]) catch return 1;
    return if (len <= input.len) len else 1;
}

fn decodeCharacter(input: []const u8) ?u21 {
    return switch (input.len) {
        1 => input[0],
        2 => unicode.utf8Decode2(input[0..2].*) catch null,
        3 => unicode.utf8Decode3(input[0..3].*) catch null,
        4 => unicode.utf8Decode4(input[0..4].*) catch null,
        else => null,
    };
}

test "reference definitions can rewind a title" {
    const input = "[foo]: /url\n\"title\" ok\nbar\n";
    const first = reference(input, 0).?;
    try testing.expectEqualStrings("foo", first.label);
    try testing.expectEqualStrings("/url", first.destination);
    try testing.expectEqual(null, first.title);
    try testing.expectEqualStrings("\"title\" ok\nbar\n", input[first.end..]);
}

test "labels fold Unicode and collapse whitespace" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const folded = try normalizeLabel(arena.allocator(), "  ẞ\t ΑΓΩ  ");
    try testing.expectEqualStrings("ss αγω", folded);
}

test "destinations balance parentheses" {
    const parsed = destination("foo(and(bar)) rest", 0).?;
    try testing.expectEqualStrings("foo(and(bar))", parsed.raw);
    try testing.expectEqual(@as(?Destination, null), destination("foo(and(bar) rest", 0));
    try testing.expectEqualStrings("", destination("<>", 0).?.raw);
}

test "decode entities escapes and NUL" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const decoded = try decode(
        arena.allocator(),
        "&copy; &ClockwiseContourIntegral; &#x1f600; \\* \x00",
    );
    try testing.expectEqualStrings("© ∲ 😀 * \u{fffd}", decoded);
}

test "link labels need non-whitespace" {
    try testing.expectEqual(@as(?Label, null), label("[ ]", 0));
    try testing.expectEqual(@as(?Label, null), label("[\t\n]", 0));
    try testing.expect(label("[x]", 0) != null);
}

test "parenthesized titles reject an unescaped opener" {
    try testing.expectEqual(@as(?Title, null), title("(a(b)", 0));
    try testing.expect(title("(a\\(b)", 0) != null);
}

test "hex character references allow at most six digits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const decoded = try decode(arena.allocator(), "&#x1234567; &#12345678;");
    try testing.expectEqualStrings("&#x1234567; &#12345678;", decoded);
}

test "label whitespace is ASCII only" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const folded = try normalizeLabel(arena.allocator(), "a\u{a0}b");
    try testing.expectEqualStrings("a\u{a0}b", folded);
}

test "NUL is a destination character" {
    const parsed = destination("a\x00b)", 0).?;
    try testing.expectEqualStrings("a\x00b", parsed.raw);
}
