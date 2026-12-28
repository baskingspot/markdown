# Design

Agent-facing notes: what the parser is, why it has this shape, and what was
checked. Dates are when a fact was tested.

## The specs

| Spec                     | Version               | Authority                                              |
| ------------------------ | --------------------- | ------------------------------------------------------ |
| CommonMark               | 0.31.2 (2024-01-28)   | `spec.txt` at tag 0.31.2 of commonmark/commonmark-spec |
| GitHub Flavored Markdown | 0.29-gfm (2019-04-06) | the page at github.github.com/gfm                      |

Both were the newest on 2026-12-27.

GFM is written against CommonMark 0.29. The published page and `test/spec.txt` in
github/cmark-gfm are different documents (compared 2026-12-27). The page has
single-tilde strikethrough, a `~~~` run that does not strike, and `mailto:` and
`xmpp:` autolinks. The file in the repo has none of these.

When sources disagree, the first one in this list wins:

1. CommonMark 0.31.2.
2. The examples on the published GFM page.
3. An explicit case in cmark-gfm's `test/extensions.txt`. It has the same authors
   as the page, and it is later and more specific than the page's prose.
4. The prose on the published GFM page.

What cmark-gfm does with an input that none of these covers is evidence, not
authority. Three results of the rule:

- `http://inlines` links, although the prose asks for a period in the domain,
  because `extensions.txt` expects the link. `www.` autolinks need the period.
- `o@.o` does not link, although cmark-gfm links it. The prose asks for one or
  more characters before the period.
- An extended URL needs no boundary before its scheme. `extensions.txt` expects
  links after `"` and `'`, which outranks the §6.9 boundary list; that list
  applies to `www.` autolinks only. A letter before the scheme joins the
  scheme, and `<` still blocks the link because the published
  `<http://foo.bar/baz bim>` example expects plain text.

GFM names five extensions. Four change the parse: tables, strikethrough,
autolinks, and task list items. The fifth, disallowed raw HTML, changes only the
HTML output, so it is `HtmlWriter.RawHtml.filter` and the parser does not know
about it.

## Layers

```
HtmlWriter   Document        consumers of events
     \        /   \
      Event  <---  Parser    the primitive
                   /    \
             block.zig  inline.zig
                   \    /
             link_scan, html_scan, entities, unicode
```

An import goes down the diagram, never up. `HtmlWriter.zig` imports `Event.zig`
and not the parser, so it writes events from any source. `block.zig` and
`inline.zig` do not import each other.

A convenience has no private path. `renderHtml` is a parser loop into
`HtmlWriter.write`. `Document.events` returns the events that the parser gave,
and a test compares the two streams.

## Why the parser takes the whole source

A pull parser over a stream is not possible for this grammar. Three facts are
known only later than the event that needs them:

- A link reference definition can follow its use, at any distance. `[a]` is text
  or a link, and the last line of the source decides.
- A list is tight or loose, and its last item decides. HTML needs the answer at
  the first paragraph.
- A paragraph becomes a setext heading or a table header at the next line.

So `Parser.init` runs the block pass over all of the source. `next` walks the
block tree and parses the inlines of one leaf at a time. The block pass is the
only work that is done before the first event. A caller that stops early does
not pay for the inlines it did not read.

A streaming `feed` interface, as in baskingspot/html, would buffer all input
until `finish`. It would promise something the grammar cannot give.

## Events

`src/Event.zig` is the contract. The decisions in it:

**Spans on everything.** `span` is the source range of the whole element, on
both `enter` and `exit`. The block pass and the leaf pass know the end before
the first event goes out, so the parser can give it at `enter`. An editor, a
linter, or a formatter works from spans.

**Slices live as long as the parser.** A slice points into the source, into
static data, or into the parser's arena. It never points into scratch that the
next call reuses. One rule with no per-field exceptions is worth the memory: the
arena holds only strings that differ from the source, which are decoded
destinations, titles, info strings, and numeric character references.

**`exit` repeats the element.** A consumer that writes closing markup then needs
no stack. `HtmlWriter` holds one counter, for nested images.

**`Spacing` is on the paragraph and on the list.** The spec drops `<p>` directly
inside an item of a tight list. A consumer would need the grandparent to know
that. pulldown-cmark leaves the paragraph out of the stream instead, and a
consumer then cannot tell where the paragraph was.

**Text runs are not canonical.** One run of text can arrive as several events.
To coalesce would mean a copy. Compare coalesced streams in tests.

**A line ending in code and in raw HTML is `\n`**, whatever the source used.

**Raw HTML has its own event.** The content of `html_block` and `html_inline` is
`.html`, not `.text`, so a consumer that ignores raw HTML ignores one tag, and
one that escapes text does not have to know where it is.

**Table rows are complete.** Every row has one cell per column. The parser adds
missing cells and drops the excess, as the GFM spec says, so a consumer does not
count.

**The task marker is on the item, with its span.** An editor toggles a task by
writing one byte at `marker.start + 1`.

Not in the events, because the span and the source give it: the bullet
character, the fence length, ATX or setext, and inline or reference link.

## Extensions

`Extension` names six features. The four GFM extensions (tables,
strikethrough, autolinks, task_items) are `options.gfm` and the default for
`Parser.Options`. `math` and `footnotes` are opt-in. `.empty` is CommonMark and
`.full` is all six. With an extension off, behavior is the baseline spec
behavior, byte for byte.

### Math

`math` parses Pandoc's `tex_math_dollars` syntax as commonmark-hs implements
it. Every example in commonmark-hs's `commonmark-extensions/test/math.md`
(fetched 2026-12-28) is a test vector.

- `$...$` is `.inline_math`; `$$...$$` is `.display_math`.
- A run of three or more `$` is literal text and starts no math.
- Inline math: the opening `$` must not be followed by ASCII whitespace. The
  closing `$` must not be preceded by ASCII whitespace and must not be followed
  by an ASCII digit. The opener may be followed by a digit.
- Display math: content may start and end with whitespace, and may contain a
  single `$`. Only `$$` closes it.
- An inline closer is the next unescaped `$` outside balanced `{}` and TeX
  comments. If that candidate fails the whitespace or digit rule, the opener
  is literal and scanning resumes after the opener, so `$a $b$` is literal
  `$a ` then math `b`.
- A display closer is the next unescaped `$$` outside balanced `{}` and TeX
  comments. If none exists, the `$$` is literal and no inner `$` starts inline
  math: `$$x$` stays literal.
- A backslash escapes the next byte when an odd number of backslashes precede
  it: `\$` does not delimit, `\\$` does. `%` with odd parity starts a TeX
  comment through the next newline. Braces and dollars in a comment do not
  count, the comment bytes stay in the content, and a backslash at the newline
  does not escape it.
- Math is parsed inside one paragraph leaf. A blank line or a block start ends
  it. Line endings inside math are `\n`.
- Events: enter `.inline_math` or `.display_math`, one `.math` event with the
  bytes between the delimiters, exit. No child elements. The element span
  covers both delimiters; the `.math` span covers the content.
- `HtmlWriter` writes `<span class="math inline">\(...\)</span>` and
  `<span class="math display">\[...\]</span>`, with the content escaped as
  text. Inside an image description, math bytes are text.

### Footnotes

`footnotes` parses `[^label]` references and `[^label]:` definitions,
following cmark-gfm's footnotes extension. `test/gfm/extensions.txt` has two
footnote examples the conformance suite skipped.

- A label is nonempty and contains no `[`, `]`, or ASCII whitespace. A line
  shaped like `[^a b]:` is a link reference definition, not a footnote.
- Labels match like CommonMark link labels: Unicode case fold, whitespace
  trimmed and collapsed. Events carry the normalized label, so a definition
  and its references compare equal with `mem.eql`.
- A definition starts at 0 to 3 spaces indent at the start of a line and
  interrupts a paragraph. It is a container like a list item: content after
  `:` on the first line has leading spaces stripped; later lines belong to the
  definition when indented at least 4 columns; blank lines are allowed when
  the next non-blank line is indented. A block start at lower indent ends it.
  Its children are ordinary blocks. The first definition for a label wins; a
  later definition with the same label is consumed and emits no event.
- A reference is recognized only where an inline link is not formed.
  `[^a](url)` is a link, `![^a]` with a definition is `!` followed by a
  reference, and `[a[^b]](url)` is a link holding a reference. A reference to
  an undefined label stays literal text. `\[^a]` stays literal.
- Events: `.footnote_definition: Footnote` with the definition's blocks as
  children, and `.footnote_reference: Footnote` with no children. The
  definition span starts at `[` and ends at the end of its last content line;
  the reference span covers `[^label]`.
- `HtmlWriter` does not collect footnotes into a section. A definition wrapper
  writes nothing and its blocks write in place. A reference writes the literal
  `[^label]` text. Numbering, backrefs, and the end section need the whole
  document and belong to the consumer.

## Errors

Every byte sequence is a valid document, so there is no syntax error and no
diagnostics type. `init` fails with `OutOfMemory` or `SourceTooLong`, because
offsets are `u32`. `next` fails with `OutOfMemory`.

Input is UTF-8 by convention. An invalid sequence passes through as ordinary
characters. A leading byte order mark is skipped, as cmark does. U+0000 becomes
U+FFFD, as the spec requires.

## Storage in the block pass

Only the deepest open block takes lines, so only one leaf grows at a time. All
leaves share one list of `Line` entries: a source range after the container
prefixes and before the line ending, plus the spaces that remain of a split tab.
A leaf is a first index and a count. A block node holds no bytes.

To cut link definitions off a paragraph moves its first index. A setext
underline changes the node's tag. A table takes the last line of the paragraph.

The bytes of a leaf are joined in a scratch buffer when its inlines are parsed.
A leaf of one line is sliced from the source. Code and HTML leaves are never
joined: `next` walks their lines.

An earlier version gave each leaf its own byte buffer and segment map, and a
second set of types to hold the trimmed copies. The line list replaced both on
2026-12-27.

## Bounds

The parser is iterative. Input chooses the nesting depth, so recursion would let
input choose the stack.

Two outputs are quadratic in the input if nothing stops them. The spec does not
mention either one, and cmark-gfm caps both. This parser uses the same caps:

- Reference expansion. One long destination and many uses of it. The total size
  of the destinations and titles that references expand to is limited to the
  larger of 100,000 bytes and the source length (cmark-gfm `src/blocks.c:655`).
  After that, a reference counts as undefined.
- Completed table cells. A wide header and many short rows. The limit is
  0x80000 cells for a table (cmark-gfm `extensions/table.c:15`).

## HTML output

`HtmlWriter` prints what the specs print. The specs' output is unsafe for a
source from a stranger, so `HtmlWriter.Options` has no default and two named
values. `.trusted` is the specs' output. `.untrusted` omits raw HTML and writes
an empty destination for a URL whose scheme is not one that GFM's autolinks
make. cmark uses a list of bad schemes. A list of good ones fails closed.

The control characters that a browser strips from a URL cannot hide a scheme,
because `writeUrl` percent-encodes them.

Text inside an image becomes the `alt` attribute. Raw HTML there is escaped into
it, as in cmark.

## Document

Nodes are one array in document order. A node has its parent and the end of its
subtree. The first child is the next index and the next sibling is the end, so
there are no sibling pointers. The tree does not support insertion. To change a
document, rewrite the event stream.

The document keeps the parser, because the parser's arena owns the decoded
strings. That also keeps the block tree in memory. Measure it before a release.

## Verification

- CommonMark 0.31.2 examples with no extensions, and the published GFM examples
  with the extensions of their section.
- cmark-gfm's `test/extensions.txt` for table, strikethrough, autolink, and task
  edge cases.
- A differential run against cmark 0.31.2 and cmark-gfm. Both are in the dev
  shell only. The examples do not cover much: the first review of the link and
  tag scanners found six wrong results that no example catches.
- Core cmark divergences where commonmark.js 0.31.2, pinned by version and
  SHA-256 and fetched into `.zig-cache/oracle`, gives the same output as ours
  are counted as cmark-only and not named. Examples include a comment ending in
  dashes before `-->` (CommonMark §4.6), a reference definition title followed
  by text (§4.7), and a loose list around a reference definition (§5.3). A core
  mismatch where commonmark.js does not match our output is a failure, except
  for one named core case: `nbsp-kept` (CommonMark 0.31.2 §5.1), where
  paragraph content trims spaces or tabs, not Unicode whitespace; cmark keeps
  the nonbreaking space and commonmark.js strips it.
- cmark-gfm named divergences, where the spec wins (`tools/check_differential.py`):
  - tasklist-any-x: GFM §5.3 uses the leading task marker; cmark-gfm checks any
    `[x]` on the item line.
  - www-empty-domain: GFM §6.9 needs a valid domain after `www.`; cmark-gfm
    links a truncated `www` before punctuation.
  - refdef-before-table: CommonMark §4.7 consumes a reference definition before
    a table; cmark-gfm leaves the line as a paragraph.
  - strikethrough-breaks-emphasis: CommonMark §6.2 and GFM §6.5; strikethrough
    is additive, and cmark-gfm changes emphasis around tildes, dropping `_`
    emphasis or adding emphasis where we keep literal text.
  - symbol-flanking: GFM §6.5 with CommonMark 0.31.2 §6.2;
    CommonMark 0.31.2 counts Unicode symbols as punctuation for flanking,
    where cmark-gfm's 0.29 base does not. This affects both strikethrough and
    underscore emphasis next to a symbol.
  - strikethrough-mismatched-run: GFM §6.5 needs a matching pair of `~~`;
    cmark-gfm lets a single `~` use up the opener.
  - autolink-domain-backslash: GFM §6.9 ends the domain at a backslash for
    both schemes and `www.`; cmark-gfm counts the following underscore as part
    of the domain.
  - domain-leading-hyphen: GFM §6.9 allows hyphens in a domain segment with no
    position rule; cmark-gfm rejects a leading hyphen.
  - loose-list-after-thematic-break: CommonMark §5.3 makes a list loose when a
    blank line separates two blocks of an item; cmark keeps it tight after a
    thematic break.
  - table-after-failed-delimiter: GFM §4.10 accepts a valid table after a failed
    delimiter-looking row; cmark-gfm refuses it.
  - autolink-raw-entity: CommonMark §2.5 with GFM §6.9; entities decode before
    the autolink, where cmark-gfm keeps the raw entity.
  - autolink-angle-bracket-boundary: GFM §6.9 starts extended autolinks only
    after line start, whitespace, `*`, `_`, `~`, or `(`; cmark-gfm also links
    after `<`.
  - xmpp-resource: GFM §6.9 limits an xmpp resource to one `/` and allows `@`
    and `.`; cmark-gfm differs on both.
  - protocol-autolink: GFM §6.9 adds the scheme after a valid email; cmark-gfm
    swallows preceding punctuation and links an empty local part.
  - email-multiple-at: GFM §6.9 rejects `.@.z` because its domain starts with a
    period, and `o@r.` has no valid domain; cmark-gfm links `.@.z`.
  - email-last-digit: GFM §6.9 allows any alphanumeric last character and
    forbids only - and _; cmark-gfm also requires a final letter or period.
  - email-domain-leading-period: GFM §6.9 requires one or more characters before
    a period in the domain; cmark-gfm links a leading period.
  - vtab-table-delimiter: GFM §4.10 trims spaces in a delimiter row; cmark-gfm
    also treats vertical tab as space.
  - table-prefix-unescaped-pipe: GFM §4.10 escapes pipes inside table cells;
    cmark-gfm also strips the backslash from `\|` in the paragraph before a
    table header, even in code spans and autolinks.
  - header-only-table-loose-list: CommonMark 0.31.2 §5.3 with GFM §4.10; a
    table delimiter row is not a blank line, but cmark-gfm counts it as one and
    makes a list around a header-only table loose.
- Fuzzing over the stream's properties: nesting, span order and containment,
  complete table rows, equal streams for equal input, and `Document.events`
  equal to the parser's events.
- Linearity over cmark's pathological inputs and the two capped outputs: the
  time for 4n may be at most 8 times the time for n. The conformance suites pass
  on a parser that is quadratic on six different inputs, so they say nothing
  about this.

## Out of v0.1

Front matter and GFM alerts. Neither is in either spec. Each can become an
`Extension` later. HTML inside Markdown stays opaque, and baskingspot/html
parses it.
