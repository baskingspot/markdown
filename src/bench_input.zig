//! Sources the bench files share.

/// The CommonMark 0.31.2 spec: 200 KB of prose, lists, links, and a fenced
/// block for each example. It is the nearest thing here to a real document.
pub const spec = @embedFile("spec.txt");

pub const prose =
    \\The parser reads *every* line of the source once, and `next` gives back
    \\one event at a time. A [link](https://example.com/a "title") can hold
    \\**strong text**, and so can a [reference][ref] &mdash; which may be
    \\defined at the end. Escapes such as \* stay literal,  
    \\and an ordinary sentence has none of these at all, only words and commas.
;

/// Every GFM autolink form, and the `w`, `:`, and `@` bytes that only look
/// like the start of one.
pub const autolinks =
    \\See www.example.com/a_(b), https://example.org/x?y=1&z=2, and write to
    \\first.last+tag@mail.example.com. The word "www" alone is nothing, 10:30
    \\is a time, we wowed two owls, and @someone has no local part.
;

pub const table = "| name | *kind* | count |\n|:-----|:------:|------:|\n" ++
    repeat("| `a\\|b` | [x](/y) | 12 |\n", 200);

pub fn repeat(comptime unit: []const u8, comptime times: u32) []const u8 {
    const filled = comptime blk: {
        @setEvalBranchQuota(times * 4 + 1000);
        var buffer: [unit.len * times]u8 = undefined;
        for (0..times) |i| buffer[i * unit.len ..][0..unit.len].* = unit[0..unit.len].*;
        break :blk buffer;
    };
    return &filled;
}
