//! Tests the generated data tables: HTML5 entities and Unicode categories.

const std = @import("std");
const testing = std.testing;

const entities = @import("entities");
const unicode = @import("unicode");

test "entities lookup resolves a name without its markers" {
    try testing.expectEqualStrings("\xc2\xa9", entities.lookup("copy").?);
    try testing.expectEqualStrings("\xc3\x86", entities.lookup("AElig").?);
    try testing.expectEqualStrings("\xe2\x88\xb2", entities.lookup("ClockwiseContourIntegral").?);
    // ngE is two code points: U+2267 U+0338.
    try testing.expectEqualStrings("\xe2\x89\xa7\xcc\xb8", entities.lookup("ngE").?);
    // fjlig stands for the two letters fj.
    try testing.expectEqualStrings("fj", entities.lookup("fjlig").?);
    try testing.expect(entities.lookup("MadeUpEntity") == null);
    try testing.expect(entities.lookup("copy;") == null);
    try testing.expect(entities.lookup("&copy") == null);
    try testing.expectEqual(@as(u16, 2125), entities.count);
    try testing.expectEqual(@as(u16, 31), entities.max_name_len);
}

test "unicode whitespace includes Zs and the four ASCII controls" {
    const whitespace = [_]u21{
        0x09, 0x0A, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2000, 0x200A, 0x202F, 0x205F, 0x3000,
    };
    for (whitespace) |cp| try testing.expect(unicode.isWhitespace(cp));
    const not_whitespace = [_]u21{ 0x00, 0x0B, 0x1F, 0x21, 'a', 0x200B, 0x2028, 0x2029, 0xFEFF };
    for (not_whitespace) |cp| try testing.expect(!unicode.isWhitespace(cp));
}

test "unicode punctuation covers P and S general categories" {
    const punctuation = [_]u21{
        '!',    '$',    '+',    '<',     '=', '>', '^', '`', '|', '~', '@', 0xA1, 0x2014,
        0x20AC, 0x00A9, 0x2190, 0x1F600,
    };
    for (punctuation) |cp| try testing.expect(unicode.isPunctuation(cp));
    const letters = [_]u21{ 'a', 'Z', '0', 0x00E9, 0x03B1, 0x4E2D };
    for (letters) |cp| try testing.expect(!unicode.isPunctuation(cp));
    // ASCII controls and space are not punctuation.
    for ([_]u21{ 0x00, 0x09, 0x0A, 0x20, 0x7F }) |cp| {
        try testing.expect(!unicode.isPunctuation(cp));
    }
}

test "caseFold applies full Unicode case folding" {
    var buffer: [unicode.max_case_fold_bytes]u8 = undefined;
    try testing.expectEqualStrings("a", unicode.caseFold('A', &buffer));
    try testing.expectEqualStrings("z", unicode.caseFold('z', &buffer));
    try testing.expectEqualStrings("1", unicode.caseFold('1', &buffer));
    // U+1E9E LATIN CAPITAL LETTER SHARP S folds to "ss".
    try testing.expectEqualStrings("ss", unicode.caseFold(0x1E9E, &buffer));
    // U+00DF folds to "ss" as well.
    try testing.expectEqualStrings("ss", unicode.caseFold(0x00DF, &buffer));
    // U+0130 folds to "i" plus U+0307 COMBINING DOT ABOVE.
    try testing.expectEqualStrings("i\xcc\x87", unicode.caseFold(0x0130, &buffer));
    // U+212A KELVIN SIGN folds to ASCII k.
    try testing.expectEqualStrings("k", unicode.caseFold(0x212A, &buffer));
    // U+03A0 GREEK CAPITAL LETTER PI folds to lowercase pi.
    try testing.expectEqualStrings("\xcf\x80", unicode.caseFold(0x03A0, &buffer));
    // A code point with no mapping is returned as its own UTF-8 bytes.
    try testing.expectEqualStrings("\xce\xb1", unicode.caseFold(0x03B1, &buffer));
    // The longest fold in the table is three code points, six bytes.
    try testing.expectEqualStrings("\xce\xb9\xcc\x88\xcc\x81", unicode.caseFold(0x0390, &buffer));
}
