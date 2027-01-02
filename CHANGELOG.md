# Changelog

All notable changes to markdown are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Changed

- Skip joining paragraph content when the first line cannot start a link reference definition, avoiding temporary buffer and offset allocations on the common paragraph path.

### Fixed

- `Parser` recognizes code spans after unmatched backticks and no longer scans the rest of the paragraph for each unmatched opener.
- `Parser` now takes linear time for nested list markers on one line and for blank lines after a deep list, even inside block quotes.

## [0.1.0] - 2026-12-28

### Added

- `Parser` reads CommonMark 0.31.2 and the GFM tables, strikethrough, autolinks, and task list items into events with byte offsets. Turn the extensions off with `.{ .extensions = .empty }`.
- `Extension.math` parses `$...$` inline and `$$...$$` display math. Events open `.inline_math` or `.display_math` and carry the raw source as one `.math` event; inline parsing does not run inside it. `HtmlWriter` writes `<span class="math inline">` or `<span class="math display">`.
- `Extension.footnotes` parses `[^label]:` definitions and `[^label]` references as `.footnote_definition` and `.footnote_reference` events. Definitions take precedence over link reference definitions; labels are normalized like link labels.
- `markdown.gfm` names the four GFM extensions.
- `Document` holds the same events as a tree.
- `HtmlWriter` and `renderHtml` write the HTML the specs print. Choose `.trusted` or `.untrusted`; there is no default.

### Changed

- `Parser.Options.extensions` defaults to `markdown.gfm`. `.full` now names all six extensions, including `math` and `footnotes`; code that passed `.full` to mean GFM must pass `markdown.gfm`.
- `Parser` parses a 2.1 MB document in 11.5 ms instead of 15.4 ms, and the CommonMark spec in 1.07 ms instead of 1.31 ms. The CommonMark spec parse drops from 2,663 allocations to 1,039.

### Fixed

- Trailing newline events from `.html_block` and indented `.code_block` now carry spans that cover the source line ending, so `span.slice(source)` matches the event bytes.
