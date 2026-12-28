//! CommonMark's raw-HTML scanners. These recognize byte spans only; they do
//! not tokenize or validate HTML as baskingspot/html does.

const std = @import("std");
const ascii = std.ascii;
const mem = std.mem;
const testing = std.testing;

pub const OpenTag = struct {
    end: usize,
    name: []const u8,
};

/// The seven HTML block start conditions in CommonMark 0.31.2, section 4.6.
pub const BlockKind = enum(u8) {
    /// `<pre`, `<script`, `<style`, or `<textarea`; ends at its closing tag.
    raw_text = 1,
    /// `<!--`; ends at `-->`.
    comment = 2,
    /// `<?`; ends at `?>`.
    processing_instruction = 3,
    /// `<!` and an ASCII letter; ends at `>`.
    declaration = 4,
    /// `<![CDATA[`; ends at `]]>`.
    cdata = 5,
    /// A block-level tag name; ends at a blank line.
    block_name = 6,
    /// One complete open or closing tag; ends at a blank line.
    complete_tag = 7,
};

/// Return the HTML block type that starts at the first non-space of a line.
/// Type 7 is returned too; the block parser decides whether it may interrupt
/// the current paragraph.
pub fn blockStart(line: []const u8) ?BlockKind {
    if (line.len == 0 or line[0] != '<') return null;
    if (startsSpecial(line)) return .raw_text;
    if (mem.startsWith(u8, line, "<!--")) return .comment;
    if (mem.startsWith(u8, line, "<?")) return .processing_instruction;
    if (line.len >= 3 and line[1] == '!' and ascii.isAlphabetic(line[2])) return .declaration;
    if (mem.startsWith(u8, line, "<![CDATA[")) return .cdata;
    if (startsBlockName(line)) return .block_name;
    if (completeTagLine(line)) return .complete_tag;
    return null;
}

/// Whether a line meets the immediate end condition for types 1 through 5.
/// Types 6 and 7 end at a blank line, which the block parser handles.
pub fn blockEnd(kind: BlockKind, line: []const u8) bool {
    return switch (kind) {
        .raw_text => containsIgnoreCase(line, "</pre>") or
            containsIgnoreCase(line, "</script>") or
            containsIgnoreCase(line, "</style>") or
            containsIgnoreCase(line, "</textarea>"),
        .comment => mem.find(u8, line, "-->") != null,
        .processing_instruction => mem.find(u8, line, "?>") != null,
        .declaration => mem.findScalar(u8, line, '>') != null,
        .cdata => mem.find(u8, line, "]]>") != null,
        else => false,
    };
}

/// Return the byte after one complete raw HTML tag, or null when the bytes at
/// `start` do not match CommonMark's raw-HTML grammar.
pub fn inlineTag(input: []const u8, start: usize) ?usize {
    if (start >= input.len or input[start] != '<') return null;
    const rest = input[start..];
    if (mem.startsWith(u8, rest, "<!-->")) return start + 5;
    if (mem.startsWith(u8, rest, "<!--->")) return start + 6;
    if (mem.startsWith(u8, rest, "<!--")) {
        const end = mem.find(u8, rest[4..], "-->") orelse return null;
        return start + 4 + end + 3;
    }
    if (mem.startsWith(u8, rest, "<?")) {
        const end = mem.find(u8, rest[2..], "?>") orelse return null;
        return start + 2 + end + 2;
    }
    if (mem.startsWith(u8, rest, "<![CDATA[")) {
        const end = mem.find(u8, rest[9..], "]]>") orelse return null;
        return start + 9 + end + 3;
    }
    if (rest.len >= 3 and rest[1] == '!' and ascii.isAlphabetic(rest[2])) {
        const end = mem.findScalar(u8, rest[3..], '>') orelse return null;
        return start + 3 + end + 1;
    }
    if (rest.len >= 2 and rest[1] == '/') return scanClosingTag(input, start);
    const tag = scanOpenTag(input, start) orelse return null;
    return tag.end;
}

fn startsSpecial(line: []const u8) bool {
    const names = [_][]const u8{ "<pre", "<script", "<style", "<textarea" };
    for (names) |name| {
        if (line.len < name.len or !ascii.eqlIgnoreCase(line[0..name.len], name)) continue;
        if (line.len == name.len) return true;
        return switch (line[name.len]) {
            ' ', '\t', '>' => true,
            else => false,
        };
    }
    return false;
}

fn startsBlockName(line: []const u8) bool {
    var i: usize = 1;
    if (i < line.len and line[i] == '/') i += 1;
    const name_start = i;
    while (i < line.len and (ascii.isAlphanumeric(line[i]) or line[i] == '-')) i += 1;
    if (i == name_start) return false;
    const name = line[name_start..i];
    for (block_names) |candidate| {
        if (!ascii.eqlIgnoreCase(name, candidate)) continue;
        if (i == line.len) return true;
        return switch (line[i]) {
            ' ', '\t', '>' => true,
            '/' => i + 1 < line.len and line[i + 1] == '>',
            else => false,
        };
    }
    return false;
}

fn completeTagLine(line: []const u8) bool {
    const end = if (line.len >= 2 and line[1] == '/')
        scanClosingTag(line, 0)
    else blk: {
        const tag = scanOpenTag(line, 0) orelse return false;
        const excluded = [_][]const u8{ "pre", "script", "style", "textarea" };
        for (excluded) |name| {
            if (ascii.eqlIgnoreCase(tag.name, name)) return false;
        }
        break :blk tag.end;
    };
    const tag_end = end orelse return false;
    for (line[tag_end..]) |c| {
        if (c != ' ' and c != '\t') return false;
    }
    return true;
}

fn scanOpenTag(input: []const u8, start: usize) ?OpenTag {
    var i = start + 1;
    if (i >= input.len or !ascii.isAlphabetic(input[i])) return null;
    const name_start = i;
    i += 1;
    while (i < input.len and (ascii.isAlphanumeric(input[i]) or input[i] == '-')) i += 1;
    const name = input[name_start..i];

    while (true) {
        const before_space = i;
        i = skipTagWhitespace(input, i) orelse return null;
        if (i >= input.len) return null;
        if (input[i] == '>') return .{ .end = i + 1, .name = name };
        if (input[i] == '/' and i + 1 < input.len and input[i + 1] == '>') {
            return .{ .end = i + 2, .name = name };
        }
        if (i == before_space) return null;
        i = scanAttribute(input, i) orelse return null;
    }
}

fn scanClosingTag(input: []const u8, start: usize) ?usize {
    var i = start + 2;
    if (i >= input.len or !ascii.isAlphabetic(input[i])) return null;
    i += 1;
    while (i < input.len and (ascii.isAlphanumeric(input[i]) or input[i] == '-')) i += 1;
    i = skipTagWhitespace(input, i) orelse return null;
    if (i < input.len and input[i] == '>') return i + 1;
    return null;
}

fn scanAttribute(input: []const u8, start: usize) ?usize {
    var i = start;
    if (i >= input.len or !isAttributeStart(input[i])) return null;
    i += 1;
    while (i < input.len and isAttributeContinue(input[i])) i += 1;
    const before_space = i;
    i = skipTagWhitespace(input, i) orelse return null;
    if (i >= input.len or input[i] != '=') return before_space;
    i += 1;
    i = skipTagWhitespace(input, i) orelse return null;
    if (i >= input.len) return null;
    if (input[i] == '\'' or input[i] == '"') {
        const quote = input[i];
        i += 1;
        const end = mem.findScalar(u8, input[i..], quote) orelse return null;
        return i + end + 1;
    }
    const value_start = i;
    while (i < input.len and isUnquotedValue(input[i])) i += 1;
    return if (i == value_start) null else i;
}

fn skipTagWhitespace(input: []const u8, start: usize) ?usize {
    var i = start;
    var line_endings: u8 = 0;
    while (i < input.len) {
        switch (input[i]) {
            ' ', '\t' => i += 1,
            '\n' => {
                line_endings += 1;
                if (line_endings > 1) return null;
                i += 1;
            },
            '\r' => {
                line_endings += 1;
                if (line_endings > 1) return null;
                i += 1;
                if (i < input.len and input[i] == '\n') i += 1;
            },
            else => return i,
        }
    }
    return i;
}

fn isAttributeStart(c: u8) bool {
    return ascii.isAlphabetic(c) or c == '_' or c == ':';
}

fn isAttributeContinue(c: u8) bool {
    return ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == ':' or c == '-';
}

fn isUnquotedValue(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', '"', '\'', '=', '<', '>', '`' => false,
        else => true,
    };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

const block_names = [_][]const u8{
    "address", "article",  "aside",   "base",     "basefont", "blockquote", "body",
    "caption", "center",   "col",     "colgroup", "dd",       "details",    "dialog",
    "dir",     "div",      "dl",      "dt",       "fieldset", "figcaption", "figure",
    "footer",  "form",     "frame",   "frameset", "h1",       "h2",         "h3",
    "h4",      "h5",       "h6",      "head",     "header",   "hr",         "html",
    "iframe",  "legend",   "li",      "link",     "main",     "menu",       "menuitem",
    "nav",     "noframes", "ol",      "optgroup", "option",   "p",          "param",
    "search",  "section",  "summary", "table",    "tbody",    "td",         "tfoot",
    "th",      "thead",    "title",   "tr",       "track",    "ul",
};

test "HTML block starts follow CommonMark 0.31.2" {
    try testing.expectEqual(@as(?BlockKind, .raw_text), blockStart("<TEXTAREA>"));
    try testing.expectEqual(@as(?BlockKind, .declaration), blockStart("<!doctype html>"));
    try testing.expectEqual(@as(?BlockKind, .block_name), blockStart("<search>"));
    try testing.expectEqual(@as(?BlockKind, .complete_tag), blockStart("<source>"));
    try testing.expectEqual(@as(?BlockKind, .complete_tag), blockStart("<x-tag a='b'>  "));
    try testing.expectEqual(@as(?BlockKind, .raw_text), blockStart("<pre>"));
    try testing.expectEqual(@as(?BlockKind, .complete_tag), blockStart("<prex>"));
}

test "raw HTML tags stay opaque spans" {
    const input = "<a  x = \"one\ntwo\" y=three/>";
    try testing.expectEqual(input.len, inlineTag(input, 0).?);
    try testing.expectEqual(@as(?usize, 13), inlineTag("<a x=one/two>", 0));
    try testing.expectEqual(@as(?usize, 5), inlineTag("<!--> foo -->", 0));
    try testing.expectEqual(@as(?usize, 12), inlineTag("<!doctype x> rest", 0));
}

test "tag whitespace permits at most one line ending per gap" {
    const good = "<a\nx\n=\ny>";
    try testing.expectEqual(good.len, inlineTag(good, 0).?);
    try testing.expectEqual(@as(?usize, null), inlineTag("<a\n\nx>", 0));
}

test "attributes without values leave their following whitespace" {
    const input = "<input disabled checked>";
    try testing.expectEqual(input.len, inlineTag(input, 0).?);
    try testing.expectEqual(@as(?BlockKind, .complete_tag), blockStart(input));
}
