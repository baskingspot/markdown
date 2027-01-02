+++
title = "markdown"
+++

Markdown in Zig: CommonMark and GitHub Flavored Markdown, parsed from the specs.

std has no Markdown parser. This package parses CommonMark 0.31.2 and the GFM 0.29 extensions itself, in Zig with no C, and checks every example in both specs.

A link reference definition on the last line can decide whether `[a]` on the first is a link, a list's last item decides whether earlier paragraphs get `<p>`, and the next line decides whether a paragraph is a table header. So `Parser` takes the whole source at once. Every event carries the byte range it came from, and its slices stay valid until `deinit`.

- [The parser](#the-parser): `Parser` turns source into events. Every input is valid Markdown, so there is no syntax error to handle.
- [The document tree](#the-document-tree): `Document` keeps the events as a tree of nodes indexed in document order.
- [HTML output](#html-output): `HtmlWriter` writes the HTML the specs print, and `renderHtml` runs the parser into it. Choose `.trusted` or `.untrusted`.
- [Extensions](#extensions): the four GFM extensions are on by default; `math` and `footnotes` opt in.
- [Conformance](#conformance): the specs, extension vectors, differential runs, and property checks that `just test` covers.
- [Limits](#limits): memory growth, amplification caps, and what the parser does not do.

The [API reference](api/) documents every public symbol.

# Getting started

## Install

Add the package to `build.zig.zon`:

```sh
zig fetch --save https://baskingspot.dev/markdown/v0.1.0.tar.gz
```

Then wire the module in `build.zig`:

```zig
const markdown = b.dependency("markdown", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("markdown", markdown.module("markdown"));
```

markdown builds with Zig 0.17.1 or later in the 0.17 series.

## Import it

```zig
const markdown = @import("markdown");
```

`std` has no `markdown` namespace, so the import name does not collide.

## Parse a document

```zig
var parser: markdown.Parser = try .init(gpa, source, .{});
defer parser.deinit();
while (try parser.next()) |event| switch (event.data) {
    .enter => |element| if (element == .link) {
        std.debug.print("{d}: {s}\n", .{ event.span.start, element.link.destination });
    },
    else => {},
};
```

`Parser` returns events until `next` returns null. An element opens with `.enter`, closes with `.exit`, and carries content events in between. Every input is valid Markdown, so the only errors are `error.OutOfMemory` and, from `init`, `error.SourceTooLong`.

The source must stay alive and unchanged until `deinit`. A slice in an event points into the source, into static data, or into the parser's arena.

## Render HTML

```zig
var buffer: [4096]u8 = undefined;
var out: std.Io.Writer = .fixed(&buffer);
try markdown.renderHtml(gpa, source, &out, .{}, .untrusted);
```

`HtmlWriter.Options` has no default. Pass `.trusted` or `.untrusted`. `.trusted` prints what the specs print, scripts included. `.untrusted` drops raw HTML and writes an empty destination for a URL whose scheme is not `http`, `https`, `ftp`, `mailto`, or `xmpp`.

## Read the examples

`docs/examples/root.zig` exercises every example in this guide. `just test` compiles and runs it with the module's own tests.

# The parser

`Parser` is the primitive. It runs the block pass over the whole source in `init`, then parses the inlines of each leaf on demand as `next` walks the blocks. A caller that stops early does not pay for the inlines it did not read.

## Events

`Event.data` is a union:

- `.enter` and `.exit` carry an `Event.Element`. `.exit` repeats the element from the matching `.enter`, so a consumer that writes closing markup needs no stack.
- `.text` carries literal text, with escapes and character references resolved. One run of text can arrive as several events. A code block's text holds line endings as `\n`.
- `.html` carries raw HTML, uninterpreted, inside `.html_block` or `.html_inline`. A piece never ends inside a tag's name.
- `.math` carries opaque math source inside `.inline_math` or `.display_math`.
- `.soft_break`, `.hard_break`, and `.thematic_break` stand alone.

`Event.span` is a byte range into the source. For `.enter` and `.exit` it covers the whole element, markers included. For content it covers the bytes that produced the content, so `&amp;` has a five-byte span and the text `&`. `span.slice(source)` returns those bytes.

`Event.Element` carries the details a writer needs: `heading.level`, `list.kind` and `list.spacing`, `list_item.task`, `code_block.language()`, `table.alignments`, `table_cell.kind` and `alignment`, `link.destination` and `title`, `footnote_definition` and `footnote_reference` labels. Span and source give the rest: the bullet character, the fence length, and whether a link was inline or a reference.

`Event.eql` compares two events by span and bytes, not by slice address.

## Text and encoding

Input is UTF-8 by convention. An invalid sequence passes through as ordinary characters. A leading byte order mark is skipped, as cmark does. U+0000 becomes U+FFFD, as the spec requires.

Text runs are not canonical: one run can arrive as several events. Coalesce them when you compare streams.

## Spans and ownership

Every slice in an event borrows from the source or from the parser. The source must outlive the parser and stay unchanged. Event slices stay valid until `deinit`. The arena holds only strings that differ from the source: decoded destinations, titles, info strings, and numeric character references.

## Front matter and GitHub alerts

`Parser` reads both as ordinary Markdown. Without a mask, the first `---` below forms a thematic break and the second turns `title: Build` into a heading.

The caller identifies the header lines from the first delimiter through the last. In a copy of the source, the example replaces each header byte except CR and LF with a space. Each event span still indexes the original source.

```zig
const header = "---\r\ntitle: Build\r\n---\r\n";
const source = header ++ "> [!NOTE]\r\n> Save the log.\r\n";
const input = try gpa.dupe(u8, source);
defer gpa.free(input);
for (input[0..header.len]) |*byte| switch (byte.*) {
    '\r', '\n' => {},
    else => byte.* = ' ',
};

var parser: markdown.Parser = try .init(gpa, input, .{});
defer parser.deinit();
while (try parser.next()) |event| {
    if (event.data != .enter or event.data.enter != .block_quote) continue;
    const quote = event.span.slice(source);
    const end = std.mem.findAny(u8, quote, "\r\n") orelse quote.len;
    if (std.mem.eql(u8, quote[0..end], "> [!NOTE]")) {
        std.debug.print("Note at byte {d}\n", .{event.span.start});
    }
}
```

The example checks only the exact first line `> [!NOTE]` of a [GitHub alert](https://docs.github.com/en/get-started/writing-on-github/getting-started-with-writing-and-formatting-on-github/basic-writing-and-formatting-syntax#alerts). The marker remains part of the quote.

# The document tree

`Document` keeps the events as a tree for code that looks at parents, siblings, or one subtree twice.

```zig
var doc: markdown.Document = try .init(gpa, source, .{});
defer doc.deinit();
var children = doc.children(.root);
while (children.next()) |child| {
    const node = doc.node(child);
    _ = node;
}
```

Nodes are one array in document order. A node has its `parent`, its `end` (the index after its last descendant), its `span`, and its `data`. The first child of a node is the next index, and its next sibling is the end of its subtree, so there are no sibling pointers. `doc.children(index)` walks the direct children and `doc.node(index)` returns the node.

- `.root` is the document itself. The root is its own parent.
- `node.data` is `.document`, `.element`, `.text`, `.html`, `.math`, `.soft_break`, `.hard_break`, or `.thematic_break`.
- `doc.events(index)` returns the events of one subtree, in the same order and with the same spans the parser produced. `doc.events(.root)` gives the whole document. A test compares both streams.

`Document` keeps the parser, because the parser's arena owns the strings that differ from the source, and it keeps the block tree in memory. Measure it before you hold many documents open.

`Document` is read-only. To change a document, rewrite the event stream. `Document.init` can return `Parser.InitError`, including `error.SourceTooLong`. `Document.deinit` frees the node array and the parser.

# HTML output

`HtmlWriter` writes events as the HTML the CommonMark and GFM specs print their examples in. It takes events from a `Parser`, a `Document`, or your own code that dropped or rewrote some on the way. It allocates nothing.

```zig
var html: markdown.HtmlWriter = .init(&out, .untrusted);
while (try parser.next()) |event| try html.write(event);
```

`HtmlWriter.Options` has no default, because only the caller knows who wrote the source. The two named values:

- `.trusted` prints what the specs print, raw HTML verbatim and any URL scheme.
- `.untrusted` omits raw HTML and writes an empty destination for a URL whose scheme is not `http`, `https`, `ftp`, `mailto`, or `xmpp`. A relative URL passes.

The fields are explicit for another combination:

- `raw_html = .verbatim` writes raw HTML as written, `.filter` applies GFM's tag filter, and `.omit` writes `<!-- raw HTML omitted -->` in place of each tag or block. The tag filter turns `<` into `&lt;` in front of nine tags such as `script` and `title`. Event handler attributes pass, so it is not a sanitizer.
- `urls = .any` writes every destination, and `.known_schemes` writes only relative URLs and the five schemes above. `writeUrl` percent-encodes control characters, so a browser cannot hide a scheme in them.

`writeText` escapes `&`, `<`, `>`, and `"` in character data and attribute values. `writeUrl` percent-encodes bytes a URL cannot hold, then escapes the attribute. Text inside an image becomes the `alt` attribute. Nested markup in the description becomes plain text, and raw HTML there is escaped.

`renderHtml` runs a `Parser` into an `HtmlWriter`:

```zig
try markdown.renderHtml(gpa, source, &out, .{}, .untrusted);
```

Its third argument is the parser options and its fourth is the HTML options. It propagates `Parser.InitError`, `error.OutOfMemory`, and writer errors.

# Extensions

`Extension` names six features. `Parser.Options.extensions` defaults to `markdown.gfm`, the four GFM extensions: `tables`, `strikethrough`, `autolinks`, and `task_items`. `math` and `footnotes` are opt-in. `.empty` is plain CommonMark. With an extension off, behavior is the baseline spec behavior.

## Math

`math` parses Pandoc's `tex_math_dollars` syntax as commonmark-hs implements it. `$...$` is `.inline_math` and `$$...$$` is `.display_math`. Both open an element whose only content is one `.math` event with the bytes between the delimiters; inline parsing does not run inside it. The element span covers both delimiters, and the `.math` span covers the content.

A run of three or more `$` is literal text. Inline math cannot open before ASCII whitespace, and its closer cannot follow ASCII whitespace or be followed by an ASCII digit. Display math can start and end with whitespace and contain a single `$`; only `$$` closes it. A backslash escapes the next byte when an odd number of backslashes precede it, and `%` starts a TeX comment through the next newline. Math is parsed inside one paragraph leaf. Line endings inside math are `\n`.

`HtmlWriter` writes `<span class="math inline">\(...\)</span>` and `<span class="math display">\[...\]</span>`, with the content escaped as text.

## Footnotes

`footnotes` parses `[^label]` references and `[^label]:` definitions, following cmark-gfm's footnotes extension.

- A label is nonempty and contains no `[`, `]`, or ASCII whitespace. Labels match like CommonMark link labels: Unicode case fold, whitespace trimmed and collapsed. Definitions and references carry the normalized label.
- A definition starts at 0 to 3 spaces indent at the start of a line and interrupts a paragraph. It is a container: later lines belong when indented at least 4 columns, and blank lines are allowed before an indented continuation. The first definition for a label wins; a later definition with the same label is consumed and emits nothing.
- A reference is recognized only where an inline link is not formed. `[^a](url)` is a link, and a reference to an undefined label stays literal text.
- `.footnote_definition` has the definition's blocks as children. `.footnote_reference` has none.

`HtmlWriter` does not collect footnotes into a section. A definition wrapper writes nothing and its blocks write in place; a reference writes the literal `[^label]` text. Numbering, backrefs, and the end section need the whole document and belong to the consumer.

# Conformance

`just test` runs the suites against the two specs:

- CommonMark 0.31.2: all 652 examples with no extensions, each with LF, CRLF, and CR line endings.
- GFM 0.29: all 677 examples from the published page, once with each section's extensions and once with all four GFM extensions.
- cmark-gfm's `test/extensions.txt`: 27 table, strikethrough, autolink, and task examples. The runner skips the three footnote sections because footnotes are opt-in, and the footnote events have their own tests.
- commonmark-hs's math vectors: every example in `commonmark-extensions/test/math.md`.
- 78 targeted differential cases in `test/extra.txt`.

`just diff` runs a seeded grammar of fragments through this parser, cmark 0.31.2, and cmark-gfm, with commonmark.js 0.31.2 as the core tiebreaker. Named divergences live in `tools/check_differential.py`; each one must still reproduce. `just pathological` runs cmark-gfm's pathological inputs with a per-case timeout. Neither oracle is linked into the library.

`test/fuzz.zig` checks the event stream's properties: nesting, span order and containment, complete table rows, equal streams for equal input, and `Document.events` equal to the parser's events. `just test` replays the seed corpus, and `just fuzz` mutates it with a bounded budget.

`test/limits.zig` checks that arena memory stays within 150 bytes per source byte, that parsing time grows linearly from n to 4n on the pathological shapes, and that the reference expansion and table caps hold.

# Limits

The parser is iterative. Input chooses nesting depth, so recursion does not let input choose the stack.

Cap the size of a source you did not write. Parse time grows linearly with it, but input built to be hostile can hold about 150 bytes of memory for each byte of source, and a very wide table about 600. Use a bounded allocator such as `std.heap.FixedBufferAllocator` when the caller needs a hard memory cap. Exhausting it returns `error.OutOfMemory`.

Two outputs are quadratic in the input if nothing stops them. The parser uses cmark-gfm's caps:

- Reference expansion. The total size of the destinations and titles that references expand to is limited to the larger of 100,000 bytes and the source length. After that, a reference counts as undefined.
- Completed table cells. A table stops autocompleting cells at 0x80000 cells.

Offsets and spans are `u32`, so `Parser.init` and `Document.init` return `error.SourceTooLong` for a source over 4 GiB minus one.

What a reader might expect and does not get:

- [Front matter and GitHub alerts](#front-matter-and-github-alerts). The caller handles both.
- Collecting footnotes into an end section. The events carry definitions and references; the consumer numbers and lays them out.
- Parsing the HTML inside Markdown. It arrives as `.html` events, uninterpreted. [`html`](https://github.com/baskingspot/html) parses it.
- Editing a `Document`, or writing Markdown back out. To change a document, rewrite the event stream.
- A streaming `Parser` with a `feed` method. Later lines decide earlier output, so `init` takes the whole source.
