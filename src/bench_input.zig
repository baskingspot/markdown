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
        @setEvalBranchQuota(100_000 + times * 8);
        var buffer: [unit.len * times]u8 = undefined;
        for (0..times) |i| buffer[i * unit.len ..][0..unit.len].* = unit[0..unit.len].*;
        break :blk buffer;
    };
    return &filled;
}

/// A README-shaped document: prose, inline markup, lists, a table, a quote,
/// and a fenced code block. Repeated to about 128 KB so a bench build stays
/// fast. The 2 MB skink corpus from issue #5 is measured with an external
/// timer over its real bytes; this row tracks the same document shape.
const corpus_unit =
    \\# Project name
    \\
    \\A terminal document viewer that keeps one file in view and renders the whole
    \\document: headings, paragraphs, emphasis, code spans, tables, lists, links,
    \\images, and block quotes. The parser reads *every* line once and gives back
    \\events with byte spans for an editor or a formatter that needs them.
    \\
    \\## Usage
    \\
    \\Run `doc file.md` to open a document. Use `--plain --width 100` to print the
    \\laid-out text without the viewer. A [link](https://example.com/a "title") can
    \\hold **strong text** and `inline code`, and so can a [reference][ref].
    \\Set `LINES=120` to change the terminal height, or pass `--theme dark` to pick
    \\colors from the terminal palette. The viewer remembers nothing between runs.
    \\A short paragraph lists every inline form the parser handles: emphasis,
    \\strong text, strikethrough, code spans, links, images, HTML entities, and
    \\escapes; all of them arrive as events with byte spans that slice the source.
    \\
    \\- First item in a tight list with `code` and *emphasis* and a [link](/a)
    \\- Second item with www.example.com and first.last+tag@mail.example.com
    \\- Third item with ~~strikethrough~~ and an escaped \* and an entity &amp;
    \\
    \\| Name | Kind | Count |
    \\| :--- | :---: | ---: |
    \\| alpha | text | 12 |
    \\| beta | code | 7 |
    \\
    \\> A block quote with a nested paragraph and a [link](/path/to/thing) inside.
    \\>
    \\> Second paragraph of the quote with **strong** words and `inline code`.
    \\
    \\```sh
    \\doc --plain --width 100 README.md
    \\```
    \\
    \\## Details
    \\
    \\A paragraph with an entity &amp; and an escaped \* and a [reference][ref].
    \\Another paragraph with a long URL https://example.org/x?y=1&z=2 and email
    \\first.last+tag@mail.example.com. Headings, setext underlines, and fences all
    \\arrive as blocks; inline events carry the source span that produced them.
    \\The viewer loads images after the first frame and keeps the terminal colors
    \\from its own palette, blending a surface for code blocks, tables, and quotes.
    \\
    \\[ref]: https://example.com/reference "Reference title"
    \\
;

pub const corpus = repeat(corpus_unit, 64);

/// Inline and display math over ordinary prose, with escaped dollars and a
/// non-math `$ 4 $` that fails the whitespace rule.
pub const math = repeat(
    "Let $x_i^2 + y_i^2 = z_i^2$ and $$\\sum_{i=1}^n a_i = b$$ over prose " ++
        "words with no dollars at all, plus \\$ escaped and $ 4 $ not math.\n\n",
    200,
);

/// Prose with no dollar signs: the math extension must add no work here.
pub const math_prose = repeat(prose, 50);

/// Footnote definitions and references, with repeated labels so the duplicate
/// path is exercised alongside the normal one.
pub const footnotes = repeat(
    "See [^note] and [^other].\n\n" ++
        "[^note]: A footnote definition with *emphasis* and `code`.\n\n" ++
        "[^other]: Another definition with [link](/path) and **strong** text.\n\n",
    100,
);
