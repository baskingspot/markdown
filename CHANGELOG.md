# Changelog

All notable changes to markdown are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `Parser` reads CommonMark 0.31.2 and the GFM tables, strikethrough, autolinks, and task list items into events with byte offsets. Turn the extensions off with `.{ .extensions = .empty }`.
- `Document` holds the same events as a tree.
- `HtmlWriter` and `renderHtml` write the HTML the specs print. Choose `.trusted` or `.untrusted`; there is no default.
