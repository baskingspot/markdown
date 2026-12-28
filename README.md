# markdown

Markdown in Zig: CommonMark and GitHub Flavored Markdown, parsed from the specs.

This project is incubating. It is unstable, its API will change, and it is not ready to depend on.

The parser follows CommonMark 0.31.2 and the GFM 0.29 extensions: tables, strikethrough, autolinks, and task list items. `just test` runs every example in both specs.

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

A link can use a definition from the last line of the file, so `Parser` takes the whole source at once. Every event has the byte range it came from, and its strings stay valid until `deinit`.

## What is in it

- `Parser` turns source into events: an element opens, an element closes, or text arrives. Every input is valid Markdown, so there is no syntax error to handle.
- `Document` keeps the events as a tree, for code that looks at parents and siblings.
- `HtmlWriter` writes events as the HTML the specs print. `renderHtml` runs the parser into it.

`renderHtml` makes you choose who wrote the source. `.trusted` prints what the specs print, scripts included. `.untrusted` drops raw HTML, and empties a link whose scheme is not `http`, `https`, `ftp`, `mailto`, or `xmpp`.

```zig
try markdown.renderHtml(gpa, source, &out.writer, .{}, .untrusted);
```

Cap the size of a source you did not write. Parse time grows linearly with it, but input built to be hostile can hold about 150 bytes of memory for each byte of source, and a very wide table about 600.

For plain CommonMark, pass `.{ .extensions = .empty }` as the parser options.

Two more extensions are off by default: `math` and `footnotes`. Add them to the default `markdown.gfm` set:

```zig
var extensions = markdown.gfm;
extensions.insert(.math);
extensions.insert(.footnotes);
var parser: markdown.Parser = try .init(gpa, source, .{ .extensions = extensions });
```

`math` parses `$...$` and `$$...$$` as `.inline_math` and `.display_math` elements whose contents arrive as one `.math` event, with no inline parsing inside. `footnotes` parses `[^label]:` definitions and `[^label]` references as `.footnote_definition` and `.footnote_reference` elements whose labels are normalized like link labels. Definitions take precedence over link reference definitions. `HtmlWriter` writes math as `<span class="math inline">` or `<span class="math display">`; it leaves footnote definitions in place and writes references as literal `[^label]`, because numbering and backrefs need the whole document.

Not implemented:

- Front matter and GFM alerts. Neither is in either spec.
- Collecting footnotes into an end section. The events carry definitions and references; the consumer numbers and lays them out.
- Parsing the HTML inside Markdown. It arrives as `.html` events, uninterpreted. [`html`](https://github.com/baskingspot/html) parses it.
- Editing a `Document`, or writing Markdown back out.

## Install

```sh
zig fetch --save git+https://github.com/baskingspot/markdown
```

Add the module in `build.zig`:

```zig
const markdown = b.dependency("markdown", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("markdown", markdown.module("markdown"));
```

`markdown` builds with Zig 0.17.1 or later in the 0.17 series.

## Work on it

Direnv loads the dev shell, and `just ci` runs what CI runs.

## License

MIT. See [`LICENSE`](LICENSE). The spec examples under `test/` and the generated entity and Unicode tables come from elsewhere; [`THIRD_PARTY.md`](THIRD_PARTY.md) lists their terms.
