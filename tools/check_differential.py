#!/usr/bin/env python3
"""Differential test against cmark 0.31.2 and cmark-gfm 0.29.0.gfm.13.

Inputs come from a grammar of Markdown fragments, seeded, not random bytes.
Each input is rendered by zig-out/bin/markdown-render and by the two oracles:

- core mode: our renderer with extensions off, against cmark --unsafe.
- gfm mode: our renderer with the four extensions, against cmark-gfm with
  table, strikethrough, autolink, and tasklist. Inputs on which the two
  oracles disagree without extensions are skipped, because cmark-gfm encodes
  CommonMark 0.29 where 0.31.2 wins.

A mismatch is shrunk line by line and then character by character, then
printed with both outputs. A renderer crash (nonzero exit) is reported with
the input that triggered it and shrunk the same way.

Core differences from cmark where commonmark.js 0.31.2 agrees with our output
are counted as cmark-only, with a few shrunk examples; a core mismatch that
commonmark.js does not match is a failure. GFM differences from cmark-gfm are
named cases in KNOWN_DIVERGENCES, with input, our output, the oracle's output,
and the spec section. Each named case is replayed at the start of every run.

Exit status is 1 on any unexpected mismatch, crash, or stale named case.
"""

import argparse
import atexit
import ctypes
import pathlib
import random
import re
import shutil
import subprocess
import sys
import time
import unicodedata

ROOT = pathlib.Path(__file__).resolve().parent.parent
RENDER = ROOT / "zig-out" / "bin" / "markdown-render"

GFM_EXTENSIONS = ["-e", "table", "-e", "strikethrough", "-e", "autolink", "-e", "tasklist"]

# Each named case is a real difference between this library and a reference
# binary. The published spec is authoritative.
KNOWN_DIVERGENCES = [
    {
        "name": "nbsp-kept",
        "mode": "core",
        "input": "\xa0\n",
        "ours": "<p>\xa0</p>\n",
        "oracle": "<p>\xa0</p>\n",
        "js": "<p></p>\n",
        "source": "CommonMark 0.31.2 §5.1 Paragraphs",
        "reason": "paragraph content trims spaces or tabs, not Unicode whitespace; cmark keeps the nonbreaking space and commonmark.js strips it",
    },
    {
        "name": "autolink-after-angle-bracket",
        "mode": "gfm",
        "input": "<http://foo.bar/baz bim>\n",
        "ours": "<p>&lt;http://foo.bar/baz bim&gt;</p>\n",
        "oracle": "<p>&lt;<a href=\"http://foo.bar/baz\">http://foo.bar/baz</a> bim&gt;</p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "cmark-gfm links after < where the published base example does not",
    },
    {
        "name": "autolink-email-after-angle-bracket",
        "mode": "gfm",
        "input": "<foo\\+@bar.example.com>\n",
        "ours": "<p>&lt;foo+@bar.example.com&gt;</p>\n",
        "oracle": "<p>&lt;<a href=\"mailto:foo+@bar.example.com\">foo+@bar.example.com</a>&gt;</p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "cmark-gfm links an email after <; the published base example does not",
    },
    {
        "name": "xmpp-resource-slash",
        "mode": "gfm",
        "input": "xmpp:foo@bar.baz/txt/bin\n",
        "ours": "<p><a href=\"xmpp:foo@bar.baz/txt\">xmpp:foo@bar.baz/txt</a>/bin</p>\n",
        "oracle": "<p><a href=\"xmpp:foo@bar.baz/txt/bin\">xmpp:foo@bar.baz/txt/bin</a></p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "an xmpp resource stops at a second /; cmark-gfm includes it",
    },
    {
        "name": "xmpp-resource-at",
        "mode": "gfm",
        "input": "xmpp:foo@bar.baz/txt@bin\n",
        "ours": "<p><a href=\"xmpp:foo@bar.baz/txt@bin\">xmpp:foo@bar.baz/txt@bin</a></p>\n",
        "oracle": "<p>xmpp:foo@bar.baz/<a href=\"txt@bin\">txt@bin</a></p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "an xmpp resource allows @; cmark-gfm ends the xmpp autolink before it",
    },
    {
        "name": "protocol-autolink-span",
        "mode": "gfm",
        "input": "_mailto:a@b.c\n",
        "ours": "<p>_<a href=\"mailto:a@b.c\">mailto:a@b.c</a></p>\n",
        "oracle": "<p><a href=\"_mailto:a@b.c\">_mailto:a@b.c</a></p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "the protocol autolink starts after `_`; cmark-gfm links the preceding `_` into the span and drops the scheme",
    },
    {
        "name": "strikethrough-breaks-emphasis",
        "mode": "gfm",
        "input": "d~_c_\n",
        "ours": "<p>d~<em>c</em></p>\n",
        "oracle": "<p>d~_c_</p>\n",
        "source": "CommonMark 0.31.2 §6.2 with GFM §6.5 Strikethrough (extension)",
        "reason": "strikethrough is additive; cmark-gfm's strikethrough scanner suppresses underscore emphasis that core CommonMark parses",
    },
    {
        "name": "domain-leading-hyphen",
        "mode": "gfm",
        "input": "http://-\n",
        "ours": "<p><a href=\"http://-\">http://-</a></p>\n",
        "oracle": "<p>http://-</p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "the prose allows hyphens in a domain segment with no position rule; cmark-gfm rejects a leading hyphen",
    },
    {
        "name": "domain-leading-underscore",
        "mode": "gfm",
        "input": "http://_..b\n",
        "ours": "<p><a href=\"http://_..b\">http://_..b</a></p>\n",
        "oracle": "<p>http://_..b</p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "the prose allows underscores outside the last two domain segments; cmark-gfm rejects a leading underscore",
    },
    {
        "name": "protocol-autolink-span-dot",
        "mode": "gfm",
        "input": ".mailto:a@b.c\n",
        "ours": "<p>.<a href=\"mailto:a@b.c\">mailto:a@b.c</a></p>\n",
        "oracle": "<p><a href=\".mailto:a@b.c\">.mailto:a@b.c</a></p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "the protocol autolink starts after `.`; cmark-gfm links the preceding `.` into the span and drops the scheme",
    },
    {
        "name": "table-after-failed-delimiter",
        "mode": "gfm",
        "input": "x\n-|-\n(\n|-\n",
        "ours": "<p>x\n-|-</p>\n<table>\n<thead>\n<tr>\n<th>(</th>\n</tr>\n</thead>\n</table>\n",
        "oracle": "<p>x\n-|-\n(\n|-</p>\n",
        "source": "GFM 0.29-gfm §4.10 Tables (extension)",
        "reason": "the first delimiter-looking row does not match its header; cmark-gfm then refuses the valid table starting at `(` even though the prose accepts it",
    },
    {
        "name": "loose-list-after-thematic-break",
        "mode": "gfm",
        "input": "- ***\n\n  foo\n",
        "ours": "<ul>\n<li>\n<hr />\n<p>foo</p>\n</li>\n</ul>\n",
        "oracle": "<ul>\n<li>\n<hr />\nfoo</li>\n</ul>\n",
        "source": "CommonMark 0.31.2 §5.3 Lists",
        "reason": "the item directly contains two blocks separated by a blank line, so the list is loose; cmark keeps it tight after a thematic break",
    },
    {
        "name": "protocol-empty-local",
        "mode": "gfm",
        "input": "-mailto:@b.c\n",
        "ours": "<p>-mailto:@b.c</p>\n",
        "oracle": "<p><a href=\"-mailto:@b.c\">-mailto:@b.c</a></p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "a protocol autolink needs an email address, whose local part is nonempty; cmark-gfm links an empty local part",
    },
    {
        "name": "www-empty-domain",
        "mode": "gfm",
        "input": "www.\"\n",
        "ours": "<p>www.&quot;</p>\n",
        "oracle": "<p><a href=\"http://www\">www</a>.&quot;</p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "www. must be followed by a valid domain; cmark-gfm links a truncated www when punctuation follows",
    },
    {
        "name": "tasklist-any-x",
        "mode": "gfm",
        "input": "+ [ ] [x]\n",
        "ours": "<ul>\n<li><input disabled=\"\" type=\"checkbox\"> [x]</li>\n</ul>\n",
        "oracle": "<ul>\n<li><input checked=\"\" disabled=\"\" type=\"checkbox\"> [x]</li>\n</ul>\n",
        "source": "GFM 0.29-gfm §5.3 Task list items (extension)",
        "reason": "the published rule uses the leading marker; cmark-gfm sets checked when [x] appears anywhere on the item line",
    },
    {
        "name": "comment-trailing-dash-gfm",
        "mode": "gfm",
        "input": "|<!----->\n",
        "ours": "<p>|<!-----></p>\n",
        "oracle": "<p>|&lt;!-----&gt;</p>\n",
        "source": "CommonMark 0.31.2 §4.6 Raw HTML",
        "reason": "the spec permits a comment ending with dash run before -->; cmark-gfm 0.29 rejects it",
    },
    {
        "name": "email-multiple-at",
        "mode": "gfm",
        "input": "b@c.d@\n",
        "ours": "<p><a href=\"mailto:b@c.d\">b@c.d</a>@</p>\n",
        "oracle": "<p>b@c.d@</p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "the prose does not order candidates when several @ appear; cmark-gfm drops it",
    },
    {
        "name": "email-multiple-at-entity",
        "mode": "gfm",
        "input": "b@&#x41;.b@\n",
        "ours": "<p><a href=\"mailto:b@A.b\">b@A.b</a>@</p>\n",
        "oracle": "<p>b@A.b@</p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "the prose does not order candidates when several @ appear, including one from a character reference; cmark-gfm drops it",
    },
    {
        "name": "autolink-raw-source-entity",
        "mode": "gfm",
        "input": "http://x&amp;2\n",
        "ours": "<p><a href=\"http://x&amp;2\">http://x&amp;2</a></p>\n",
        "oracle": "<p><a href=\"http://x&amp;amp;2\">http://x&amp;amp;2</a></p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "we decode escapes and entities before recognizing the autolink; cmark-gfm keeps the raw source in the label and destination",
    },
    {
        "name": "refdef-before-table",
        "mode": "gfm",
        "input": "[a]: /u\nx | y\n:- | -:\n",
        "ours": "<table>\n<thead>\n<tr>\n<th align=\"left\">x</th>\n<th align=\"right\">y</th>\n</tr>\n</thead>\n</table>\n",
        "oracle": "<p>[a]: /u</p>\n<table>\n<thead>\n<tr>\n<th align=\"left\">x</th>\n<th align=\"right\">y</th>\n</tr>\n</thead>\n</table>\n",
        "source": "CommonMark 0.31.2 §4.7 Link reference definitions",
        "reason": "a reference definition at paragraph start is consumed before the table starts; cmark-gfm leaves the line as a paragraph",
    },
    {
        "name": "table-prefix-unescaped-pipe",
        "mode": "gfm",
        "input": "x `\\|` y\nb|c\n-|-\n",
        "ours": "<p>x <code>\\|</code> y</p>\n<table>\n<thead>\n<tr>\n<th>b</th>\n<th>c</th>\n</tr>\n</thead>\n</table>\n",
        "oracle": "<p>x <code>|</code> y</p>\n<table>\n<thead>\n<tr>\n<th>b</th>\n<th>c</th>\n</tr>\n</thead>\n</table>\n",
        "source": "GFM 0.29-gfm §4.10 Tables (extension) with CommonMark 0.31.2 §6.8 Code spans",
        "reason": "cmark-gfm unescapes \\| in the paragraph prefix before a table header; §4.10 only defines escaped pipes inside table cells",
    },
    {
        "name": "symbol-flanking",
        "mode": "gfm",
        "input": "~~€~~d\n",
        "ours": "<p>~~€~~d</p>\n",
        "oracle": "<p><del>€</del>d</p>\n",
        "source": "GFM 0.29-gfm §6.5 Strikethrough (extension) with CommonMark 0.31.2 §6.2 Emphasis and strong emphasis",
        "reason": "CommonMark 0.31.2 counts Unicode symbols as punctuation for flanking; cmark-gfm's 0.29 base does not",
    },
    {
        "name": "strikethrough-mismatched-run",
        "mode": "gfm",
        "input": "~~|~d~~\n",
        "ours": "<p><del>|~d</del></p>\n",
        "oracle": "<p>~~|~d~~</p>\n",
        "source": "GFM 0.29-gfm §6.5 Strikethrough (extension)",
        "reason": "strikethrough requires a matching pair of tildes; cmark-gfm lets a single ~ use up the opener",
    },
    {
        "name": "strikethrough-mismatched-run",
        "mode": "gfm",
        "input": "~~\\~~d~~\n",
        "ours": "<p><del>~~d</del></p>\n",
        "oracle": "<p>~~~~d~~</p>\n",
        "source": "GFM 0.29-gfm §6.5 Strikethrough (extension)",
        "reason": "a matching ~~ pair wraps an escaped tilde, a single tilde, and text; cmark-gfm breaks on the escaped tilde",
    },
    {
        "name": "autolink-domain-backslash",
        "mode": "gfm",
        "input": "http://a\\_b\n",
        "ours": "<p><a href=\"http://a%5C_b\">http://a\\_b</a></p>\n",
        "oracle": "<p>http://a_b</p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension) with CommonMark 0.31.2 §6.8 Autolinks",
        "reason": "the domain ends at the backslash; cmark-gfm counts the following underscore as part of the domain",
    },
    {
        "name": "header-only-table-loose-list",
        "mode": "gfm",
        "input": "- a\n  x|y\n  -|-\n- b\n",
        "ours": "<ul>\n<li>a\n<table>\n<thead>\n<tr>\n<th>x</th>\n<th>y</th>\n</tr>\n</thead>\n</table>\n</li>\n<li>b</li>\n</ul>\n",
        "oracle": "<ul>\n<li>\n<p>a</p>\n<table>\n<thead>\n<tr>\n<th>x</th>\n<th>y</th>\n</tr>\n</thead>\n</table>\n</li>\n<li>\n<p>b</p>\n</li>\n</ul>\n",
        "source": "CommonMark 0.31.2 §5.3 Lists with GFM §4.10 Tables",
        "reason": "a table delimiter row is not a blank line; cmark-gfm counts it as one and makes a list around a header-only table loose",
    },
    {
        "name": "vtab-table-delimiter",
        "mode": "gfm",
        "input": "a\n-\x0b\n",
        "ours": "<p>a\n-\x0b</p>\n",
        "oracle": "<table>\n<thead>\n<tr>\n<th>a</th>\n</tr>\n</thead>\n</table>\n",
        "source": "GFM 0.29-gfm §4.10 Tables (extension)",
        "reason": "the spec trims spaces; cmark-gfm treats vertical tab as space in the delimiter row",
    },
    {
        "name": "email-last-digit",
        "mode": "gfm",
        "input": "b@c.1\n",
        "ours": "<p><a href=\"mailto:b@c.1\">b@c.1</a></p>\n",
        "oracle": "<p>b@c.1</p>\n",
        "source": "GFM 0.29 §6.9 Autolinks (extension)",
        "reason": "the last character must not be - or _; cmark-gfm also requires a final letter or period",
    },
    {
        "name": "email-domain-leading-period",
        "mode": "gfm",
        "input": "o@.o\n",
        "ours": "<p>o@.o</p>\n",
        "oracle": "<p><a href=\"mailto:o@.o\">o@.o</a></p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "the domain is one or more characters separated by periods, so it cannot start with a period; cmark-gfm links it",
    },
]

INLINE_ATOMS = [
    "word", "a", "foo", " ", "  ", "\t",
    "*", "**", "***", "_", "__", "~", "~~", "~~~", "`", "``",
    "[", "]", "(", ")", "!", "\\", "\\*", "\\[", "\\\\", "\\|",
    "&amp;", "&#35;", "&#9;", "&#x41;", "&#1234567;", "&#x10FFFF;",
    "&#0;", "&ngE;", "&copy;", "&copy", "&nope;",
    "http://a.b", "https://x.y/p?q=1&r=2", "www.a.b", "www.a.b/c.", "foo@bar.baz",
    "a_b@c.example", "x a_b@c.example y", "a.b@c.example", "a+b@c.d", "a@b", "a@b.",
    "|", ":", ";", "'", '"', "=", "+", "-", ".", ",", "/", "?", "#",
    "\u00a3", "\u20ac", "\u00a0", "\u00e9", "\u65e5\u672c", "\u1e9e",
    "<b>", "</b>", "<a href='u'>", "<a x y>", "<a x>", "<!-- c -->", "<!-->",
    "<!--->", "<?p?>", "<![CDATA[x]]>", "<script>x</script>",
    "*a*", "**b**", "_c_", "~~d~~", "`e`", "[f](g)", "[f](<g h>)", "[f](g \"t\")",
    "[f](g 't')", "[f](g (t))", "[f](g \"a(b)\")", "[f](g \"a(b\")", "![i](j)",
    "[k][l]", "[m]", "[a]", "[a b]", "[A]", "[a\u00a0b]", "[a]: /u \"t\"",
    "***x***", "**a *b* c**", "a_b_c", "http://", "://", "(a(b)",
]

BLANK = ["", " ", "\t"]


def inline_text(rng, atoms=3):
    parts = []
    count = rng.randint(1, atoms)
    for index in range(count):
        if index == 0:
            # A type 7 HTML block cannot interrupt a paragraph in 0.31.2;
            # never start a line with a tag so base oracles agree.
            atom = rng.choice([a for a in INLINE_ATOMS if not a.startswith("<")])
        else:
            atom = rng.choice(INLINE_ATOMS)
        if parts and "@" in atom and "@" in parts[-1]:
            parts.append(" ")
        parts.append(atom)
    return "".join(parts)


def block_paragraph(rng):
    lines = [inline_text(rng) for _ in range(rng.randint(1, 2))]
    return "\n".join(lines)


def block_heading(rng):
    marker = "#" * rng.randint(1, 6)
    return f"{marker} {inline_text(rng)}" if rng.random() < 0.8 else marker


def block_setext(rng):
    underline = rng.choice(["===", "---", "=", "-"])
    return f"{inline_text(rng)}\n{underline}"


def block_fence(rng):
    fence = "`" * rng.randint(3, 4)
    info = rng.choice(["", "zig", "a b", "a&amp;b"])
    body = rng.choice(["code", "x\ny", "```", "<b>", "&amp;"])
    return f"{fence}{info}\n{body}\n{fence}"


def block_indented(rng):
    return "\n".join("    " + inline_text(rng) for _ in range(rng.randint(1, 2)))


def block_quote(rng):
    inner = rng.choice([block_paragraph(rng), block_heading(rng), "- a\n- b"])
    return "\n".join("> " + line if line else ">" for line in inner.split("\n"))


def block_list(rng):
    marker = rng.choice(["-", "*", "+", "1.", "2)"])
    task = rng.choice(["", "[ ] ", "[x] ", "[X] ", "[] "])
    lines = []
    for i in range(rng.randint(1, 3)):
        indent = " " * rng.randint(1, 3) if i else ""
        prefix = marker if i == 0 else rng.choice([marker, "-", "*"])
        content = "item" if (i == 0 and task) else inline_text(rng)
        lines.append(f"{indent}{prefix} {task if i == 0 else ''}{content}")
    if rng.random() < 0.3:
        lines.append("")
        lines.append("  " + inline_text(rng))
    return "\n".join(lines)


def block_table(rng):
    columns = rng.randint(1, 3)
    header = " | ".join(inline_text(rng, 2) for _ in range(columns))
    aligns = [rng.choice(["---", ":--", "--:", ":-:", " - ", "-"]) for _ in range(columns)]
    lines = [header, " | ".join(aligns)]
    for _ in range(rng.randint(0, 3)):
        cells = rng.randint(1, columns + 1)
        row = " | ".join(inline_text(rng, 2) for _ in range(cells))
        if rng.random() < 0.3:
            row = "| " + row + " |"
        lines.append(row)
    if rng.random() < 0.2:
        lines.append(rng.choice(["bar", "> q", "para"]))
    return "\n".join(lines)


def block_refdef(rng):
    label = rng.choice(["a", "A", "a b", "a\u00a0b", "foo", "x"])
    dest = rng.choice(["/url", "<a b>", "a(b)c", "/u?a=1&b=2", "u", "<>"])
    title = rng.choice(["", " \"t\"", " 'a(b)'", " (a(b))", " \"a(b)\"", " \"a(b\""])
    return f"[{label}]: {dest}{title}"


def block_html(rng):
    return rng.choice(
        [
            "<div>\nraw\n</div>",
            "<!-- comment -->",
            "<!-->",
            "<?php echo 1; ?>",
            "<!DOCTYPE html>",
            "<![CDATA[x]]>",
            "<script>\nx < y\n</script>",
            "<pre>\na\n</pre>",
        ]
    )


def block_thematic(rng):
    return rng.choice(["---", "***", "___", " - - -", "___ "])


def block_blank(rng):
    return rng.choice(BLANK)


BLOCKS = [
    block_paragraph,
    block_paragraph,
    block_paragraph,
    block_heading,
    block_setext,
    block_fence,
    block_indented,
    block_quote,
    block_list,
    block_list,
    block_table,
    block_table,
    block_refdef,
    block_html,
    block_thematic,
    block_blank,
]


def generate_document(rng):
    parts = [rng.choice(BLOCKS)(rng) for _ in range(rng.randint(1, 4))]
    separator = rng.choice(["\n", "\n\n", "\r\n", "\r\n\r\n", "\r", "\n\n\n"])
    doc = separator.join(parts)
    if rng.random() < 0.85:
        doc += rng.choice(["\n", "\r\n", "\r"])
    return doc


class RenderError(Exception):
    def __init__(self, message, stderr):
        super().__init__(message)
        self.stderr = stderr


def run_render(inputs, plain):
    """Render a list of documents through one markdown-render process."""
    args = [str(RENDER)] + (["--plain"] if plain else [])
    payload = "".join(doc.encode("utf-8").hex() + "\n" for doc in inputs)
    proc = subprocess.run(args, input=payload.encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if proc.returncode != 0:
        stderr = proc.stderr.decode(errors="replace")
        raise RenderError(f"markdown-render failed ({proc.returncode})", stderr)
    lines = proc.stdout.decode("ascii").splitlines()
    if len(lines) != len(inputs):
        raise RenderError(f"markdown-render returned {len(lines)} results for {len(inputs)} inputs", "")
    return [bytes.fromhex(line).decode("utf-8", "surrogateescape") for line in lines]


_RENDER_CLIENTS = {}


def _render_client(plain):
    client = _RENDER_CLIENTS.get(plain)
    if client is not None and client.poll() is None:
        return client
    args = [str(RENDER)] + (["--plain"] if plain else []) + ["--interactive"]
    client = subprocess.Popen(
        args,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    _RENDER_CLIENTS[plain] = client
    return client


def render_one(doc, plain):
    client = _render_client(plain)
    line = (doc.encode("utf-8").hex() + "\n").encode("ascii")
    try:
        client.stdin.write(line)
        client.stdin.flush()
        out = client.stdout.readline()
    except BrokenPipeError:
        out = b""
    if not out:
        stderr = client.stderr.read().decode(errors="replace")
        client.wait()
        _RENDER_CLIENTS.pop(plain, None)
        raise RenderError("markdown-render failed", stderr)
    return bytes.fromhex(out.decode("ascii").strip()).decode("utf-8", "surrogateescape")


def _close_render_clients():
    for client in list(_RENDER_CLIENTS.values()):
        try:
            client.stdin.close()
            client.terminate()
            client.wait(timeout=2)
        except Exception:
            pass
    _RENDER_CLIENTS.clear()

atexit.register(_close_render_clients)


def render_crashes(doc, plain):
    try:
        render_one(doc, plain)
        return False
    except RenderError:
        return True


UNSAFE = 1 << 17

_CMARK = None
_CMARK_GFM = None
_LIBC = None


def _libc():
    global _LIBC
    if _LIBC is None:
        _LIBC = ctypes.CDLL(None)
        _LIBC.free.argtypes = [ctypes.c_void_p]
    return _LIBC


class Cmark:
    """cmark 0.31.2 through libcmark, one call per document."""

    def __init__(self):
        binary = shutil.which("cmark")
        if binary is None:
            raise SystemExit("cmark is not on PATH; enter the dev shell (direnv) first")
        libdir = pathlib.Path(binary).resolve().parent.parent / "lib"
        self.lib = ctypes.CDLL(str(libdir / "libcmark.so"))
        self.lib.cmark_markdown_to_html.argtypes = [
            ctypes.c_char_p,
            ctypes.c_size_t,
            ctypes.c_int,
        ]
        self.lib.cmark_markdown_to_html.restype = ctypes.c_void_p

    def render(self, doc):
        data = doc.encode("utf-8")
        out = self.lib.cmark_markdown_to_html(data, len(data), UNSAFE)
        if not out:
            return None
        try:
            return ctypes.string_at(out).decode("utf-8", "surrogateescape")
        finally:
            _libc().free(out)


class CmarkGfm:
    """cmark-gfm 0.29.0.gfm.13 through its libraries, with the four extensions."""

    def __init__(self):
        binary = shutil.which("cmark-gfm")
        if binary is None:
            raise SystemExit("cmark-gfm is not on PATH; enter the dev shell (direnv) first")
        libdir = pathlib.Path(binary).resolve().parent.parent / "lib"
        self.core = ctypes.CDLL(str(libdir / "libcmark-gfm.so"))
        self.ext = ctypes.CDLL(str(libdir / "libcmark-gfm-extensions.so"))
        core = self.core
        core.cmark_parser_new.argtypes = [ctypes.c_int]
        core.cmark_parser_new.restype = ctypes.c_void_p
        core.cmark_parser_feed.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
        core.cmark_parser_finish.argtypes = [ctypes.c_void_p]
        core.cmark_parser_finish.restype = ctypes.c_void_p
        core.cmark_parser_free.argtypes = [ctypes.c_void_p]
        core.cmark_find_syntax_extension.argtypes = [ctypes.c_char_p]
        core.cmark_find_syntax_extension.restype = ctypes.c_void_p
        core.cmark_parser_attach_syntax_extension.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        core.cmark_parser_attach_syntax_extension.restype = ctypes.c_int
        core.cmark_render_html.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
        core.cmark_render_html.restype = ctypes.c_void_p
        core.cmark_node_free.argtypes = [ctypes.c_void_p]
        self.ext.cmark_gfm_core_extensions_ensure_registered()
        self.extensions = [
            core.cmark_find_syntax_extension(name)
            for name in (b"table", b"strikethrough", b"autolink", b"tasklist")
        ]
        if any(extension is None for extension in self.extensions):
            raise SystemExit("cmark-gfm is missing one of the four core extensions")

    def render(self, doc, extensions=True):
        core = self.core
        data = doc.encode("utf-8")
        parser = core.cmark_parser_new(0)
        if not parser:
            return None
        try:
            if extensions:
                for extension in self.extensions:
                    core.cmark_parser_attach_syntax_extension(parser, extension)
            core.cmark_parser_feed(parser, data, len(data))
            node = core.cmark_parser_finish(parser)
            if not node:
                return None
            try:
                out = core.cmark_render_html(node, UNSAFE, None)
                if not out:
                    return None
                try:
                    return ctypes.string_at(out).decode("utf-8", "surrogateescape")
                finally:
                    _libc().free(out)
            finally:
                core.cmark_node_free(node)
        finally:
            core.cmark_parser_free(parser)


def cmark_plain(doc):
    global _CMARK
    if _CMARK is None:
        _CMARK = Cmark()
    return _CMARK.render(doc)


def cmark_gfm_ext(doc):
    global _CMARK_GFM
    if _CMARK_GFM is None:
        _CMARK_GFM = CmarkGfm()
    return _CMARK_GFM.render(doc, extensions=True)


def cmark_gfm_plain(doc):
    global _CMARK_GFM
    if _CMARK_GFM is None:
        _CMARK_GFM = CmarkGfm()
    return _CMARK_GFM.render(doc, extensions=False)


def normalize_inputs(html):
    """cmark-gfm 0.29 writes checkbox inputs in its own attribute order."""
    if "<input" not in html:
        return html
    return html.replace(
        '<input type="checkbox" disabled="" />', '<input disabled="" type="checkbox">'
    ).replace(
        '<input type="checkbox" checked="" disabled="" />',
        '<input checked="" disabled="" type="checkbox">',
    )


def base_oracles_agree(doc):
    plain = cmark_plain(doc)
    gfm_plain = cmark_gfm_plain(doc)
    return plain is not None and plain == gfm_plain


def _whole(doc, pattern):
    return re.fullmatch(pattern, doc) is not None


def is_loose_list_after_hr(doc, ours, oracle):
    if "<hr />" not in ours or "<hr />" not in oracle:
        return False
    if ours.count("<p>") <= oracle.count("<p>"):
        return False
    normalized = doc.replace("\r\n", "\n").replace("\r", "\n")
    marker = r"(?:[-+*]|\d{1,9}[.)])"
    thematic = r"(?:\*{3,}|-{3,}|_{3,})"
    after_blank = r"(?:[ \t]+[^\n]*|" + marker + r"[ \t]+[^\n]*)"
    if re.fullmatch(
        marker + r"[ \t]+(?:" + marker + r"[ \t]+)?" + thematic + r"[ \t]*\n\n"
        + after_blank + r"\n?",
        normalized,
    ):
        return True
    return re.fullmatch(
        marker + r"(?:[ \t]+[^\n]*)?\n[ \t]+(?:" + marker + r"[ \t]+)?"
        + thematic + r"[ \t]*\n[ \t]*\n" + after_blank + r"\n?",
        normalized,
    ) is not None


def _symbol_adjacent_to_flanking(doc):
    for index, char in enumerate(doc):
        if ord(char) < 0x80 or not unicodedata.category(char).startswith("S"):
            continue
        before = doc[index - 1] if index > 0 else ""
        after = doc[index + 1] if index + 1 < len(doc) else ""
        if before in ("_", "~") or after in ("_", "~"):
            return True
    return False


def classify_gfm(doc, ours, oracle):
    """Named cmark-gfm divergences only, matched against the whole shrunk input."""
    lines = r"(?:\r\n|\r|\n)"
    if (
        "\\|" in doc
        and "<table>" in ours
        and "<table>" in oracle
        and ours.count("\\") > oracle.count("\\")
    ):
        return "table-prefix-unescaped-pipe"
    if re.fullmatch(
        r"(?:"
        r"[-*+] [^\r\n]*\r?\n[ \t]+[^\r\n]*\|[^\r\n]*\r?\n[ \t]+[-: |]+\r?\n[-*+] [^\r\n]*\r?\n?"
        r"|"
        r"[-*+] [^\r\n]*\|[^\r\n]*\r?\n[ \t]+[-: |]+\r?\n[-*+] [^\r\n]*\r?\n?"
        r")",
        doc,
    ):
        if "<table>" in ours and "<tbody>" not in ours and ours.count("<p>") < oracle.count("<p>"):
            return "header-only-table-loose-list"
    if _whole(doc, r"[^\n]*<!--[^\n]*--->[^\n]*\n?") and "<!--" in ours:
        return "comment-trailing-dash"
    if _whole(doc, r"[-*+] \[ \][^\n]*\[[xX]\][^\n]*\n?"):
        if oracle.count("checked") > ours.count("checked"):
            return "tasklist-any-x"
    if _whole(doc, r"[^\n]*www\.(?:[^A-Za-z0-9_-]|_+(?:[^A-Za-z0-9_-]|$))[^\n]*\n?"):
        if oracle.count("<a href=") > ours.count("<a href="):
            return "www-empty-domain"
    if _whole(doc, r"[^\n]*https?://-[^\n]*\n?") and ours.count("<a href=") > oracle.count("<a href="):
        return "domain-leading-hyphen"
    if _whole(doc, r"[^\n]*https?://_[^\n]*\n?") and ours.count("<a href=") > oracle.count("<a href="):
        return "domain-leading-underscore"
    if re.fullmatch(r"(?:https?://|www\.)[^\s\r\n]*\\[^\s\r\n]*_[^\s\r\n]*\r?\n?", doc):
        if ours.count("<a href=") > oracle.count("<a href="):
            return "autolink-domain-backslash"
    if re.search(r"_[^\s_]+_|~~|~[^~\s]+~", doc) and _symbol_adjacent_to_flanking(doc):
        markup = lambda html: (
            html.count("<em>") + html.count("<strong>") + html.count("<del>")
        )
        if markup(ours) != markup(oracle):
            return "symbol-flanking"
    if re.fullmatch(r"~~[^\r\n]*~[^\r\n]*~~\r?\n?", doc):
        if "<del>" in ours and "<del>" not in oracle:
            return "strikethrough-mismatched-run"
    if re.fullmatch(r"[^<@]*", doc):
        if "~" in doc and ("*" in doc or "_" in doc):
            ours_markup = ours.count("<em>") + ours.count("<strong>")
            oracle_markup = oracle.count("<em>") + oracle.count("<strong>")
            if ours_markup != oracle_markup:
                return "strikethrough-breaks-emphasis"
    if re.fullmatch(r"(?:[^\r\n]*(?:\r\n|\r|\n))*\[[^\]\r\n]*\]:[^\r\n]*"
                    + lines + r"[^\r\n]+" + lines + r"[^\r\n]+" + lines + r"?", doc):
        if "<table>" in ours and "<table>" in oracle:
            match = re.search(r"(?:^|[\r\n])\[([^\]\r\n]*)\]:", doc)
            if match is not None:
                label = f"[{match.group(1)}]:"
                if label in oracle and label not in ours:
                    return "refdef-before-table"
    if re.fullmatch(r"[A-Za-z0-9._+-]+@[A-Za-z0-9._-]*[0-9]\n?", doc):
        if ours.count("mailto:") > oracle.count("mailto:"):
            return "email-last-digit"
    if re.fullmatch(r"(?:[A-Za-z0-9]+\s+)?[A-Za-z0-9._+-]+@\.[A-Za-z0-9._-]+\n?", doc):
        if oracle.count("mailto:") > ours.count("mailto:"):
            return "email-domain-leading-period"
    if re.fullmatch(
        r"[A-Za-z0-9._+-]+@(?:[A-Za-z0-9._-]|&#(?:[xX][0-9A-Fa-f]+|[0-9]+);)*@[A-Za-z0-9._-]*\n?",
        doc,
    ):
        if ours != oracle:
            return "email-multiple-at-entity" if "&#" in doc else "email-multiple-at"
    if re.fullmatch(
        r"[^\r\n]+" + lines + r"[|\-: \t]*-[|\-: \t]*" + lines
        + r"[^\r\n]+" + lines + r"[|\-: \t]*-[|\-: \t]*" + lines + r"?",
        doc,
    ):
        if "<table>" in ours and "<table>" not in oracle:
            return "table-after-failed-delimiter"
    if re.fullmatch(
        r"[^\r\n]+" + lines + r"[|\-: \t]*-[|\-: \t]*" + lines
        + r"[|\-: \t]*-[|\-: \t]*" + lines + r"?",
        doc,
    ):
        if "<table>" in ours and "<table>" not in oracle:
            return "table-after-failed-delimiter"
    if is_loose_list_after_hr(doc, ours, oracle):
        return "loose-list-after-thematic-break"
    if "\x0b" in doc and _whole(doc, r"[^\n]*\n[^\n]*\x0b[^\n]*\n?"):
        if "<table>" in oracle and "<table>" not in ours:
            return "vtab-table-delimiter"
    if _whole(doc, r"[^\n]*(?:https?://|www\.)[^\n]*&[A-Za-z#][A-Za-z0-9]*;[^\n]*\n?"):
        if ours.count("<a href=") >= 1 or oracle.count("<a href=") >= 1:
            return "autolink-raw-entity"
    return None


def is_core_mismatch(doc):
    return render_one(doc, True) != cmark_plain(doc)


def is_gfm_mismatch(doc):
    ours = normalize_inputs(render_one(doc, False))
    oracle = cmark_gfm_ext(doc)
    if oracle is None:
        return False
    oracle = normalize_inputs(oracle)
    if ours == oracle:
        return False
    return base_oracles_agree(doc)


def shrink(doc, predicate, budget=300):
    """Delta-debug lines, then characters, while the predicate holds."""
    calls = [0]

    def holds(candidate):
        if not candidate or calls[0] >= budget:
            return False
        calls[0] += 1
        return predicate(candidate)

    def ddmin(items, join):
        count = 2
        while len(items) >= 2 and calls[0] < budget:
            chunk = (len(items) + count - 1) // count
            reduced = False
            for start in range(0, len(items), chunk):
                candidate = join(items[:start] + items[start + chunk :])
                if holds(candidate):
                    items = items[:start] + items[start + chunk :]
                    count = max(1, count - 1)
                    reduced = True
                    break
            if not reduced:
                if count >= len(items):
                    break
                count = min(len(items), count * 2)
        return items

    while calls[0] < budget:
        before = doc
        if len(doc) > 1:
            doc = "".join(ddmin(doc.splitlines(keepends=True), "".join))
        if len(doc) > 1:
            doc = "".join(ddmin(list(doc), "".join))
        # One greedy pass catches single-character removals ddmin skipped.
        index = 0
        while index < len(doc) and calls[0] < budget:
            candidate = doc[:index] + doc[index + 1 :]
            if holds(candidate):
                doc = candidate
            else:
                index += 1
        if doc == before:
            break
    return doc


COMMONMARK_JS = ROOT / ".zig-cache" / "oracle" / "commonmark-0.31.2.js"
COMMONMARK_JS_URL = "https://unpkg.com/commonmark@0.31.2/dist/commonmark.js"
COMMONMARK_JS_SHA256 = "4d124568b8d4490df72fea8aa0f9a144c5b581b0de0eb63d3a996104b2797edc"
_CMARK_JS_STATE = None
_CMARK_JS_CACHE = {}


def tiebreak_equal(left, right):
    def normalize(text):
        return text.replace("&#x27;", "'").replace("&#39;", "'").replace("&apos;", "'")

    return normalize(left) == normalize(right)


def commonmark_js(doc):
    """commonmark.js 0.31.2 as a tiebreaker, when node is available."""
    global _CMARK_JS_STATE
    if _CMARK_JS_STATE is None:
        if shutil.which("node") is None:
            raise SystemExit("commonmark.js requires node on PATH; enter the dev shell (direnv) first")
        try:
            if not COMMONMARK_JS.exists():
                import hashlib
                import urllib.request

                COMMONMARK_JS.parent.mkdir(parents=True, exist_ok=True)
                with urllib.request.urlopen(COMMONMARK_JS_URL, timeout=60) as response:
                    data = response.read()
                if hashlib.sha256(data).hexdigest() != COMMONMARK_JS_SHA256:
                    raise ValueError("commonmark.js digest mismatch")
                COMMONMARK_JS.write_bytes(data)
            _CMARK_JS_STATE = True
        except Exception as error:
            raise SystemExit(f"commonmark.js unavailable: {error}")
    if doc in _CMARK_JS_CACHE:
        return _CMARK_JS_CACHE[doc]
    script = (
        "const cm=require(process.argv[1]);const fs=require('fs');"
        "const input=fs.readFileSync(0,'utf8');"
        "const parser=new cm.Parser();const renderer=new cm.HtmlRenderer();"
        "process.stdout.write(renderer.render(parser.parse(input)));"
    )
    proc = subprocess.run(
        ["node", "-e", script, str(COMMONMARK_JS)],
        input=doc.encode("utf-8"),
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    result = proc.stdout.decode("utf-8", "surrogateescape") if proc.returncode == 0 else None
    _CMARK_JS_CACHE[doc] = result
    return result


def classify_core(doc, ours, oracle, js):
    """Only the named core exception: commonmark.js strips NBSP."""
    if "\xa0" in doc and js is not None and tiebreak_equal(js, ours.replace("\xa0", "")):
        return "nbsp-kept"
    return None


SELF_TESTS = [
    {
        "name": "decoded-backslash-in-autolink",
        "mode": "gfm",
        "input": "http://x\\[\n",
        "bad_ours": "<p><a href=\"http://x%5B\">http://x[</a></p>\n",
    },
]


def verify_self_tests():
    """A stored wrong output must stay a failure, never a named exception."""
    failures = 0
    for case in SELF_TESTS:
        if case["mode"] == "core":
            oracle = cmark_plain(case["input"])
            js = commonmark_js(case["input"])
            name = classify_core(case["input"], case["bad_ours"], oracle, js)
        else:
            oracle = normalize_inputs(cmark_gfm_ext(case["input"]))
            name = classify_gfm(case["input"], case["bad_ours"], oracle)
        if case["bad_ours"] == oracle:
            print(f"self-test {case['name']}: fixture is not wrong")
            failures += 1
        elif name is not None:
            print(f"self-test {case['name']}: wrong output excused as {name}")
            failures += 1
    return failures


def verify_known_cases():
    failures = 0
    for case in KNOWN_DIVERGENCES:
        plain = case["mode"] == "core"
        ours = render_one(case["input"], plain)
        oracle = cmark_plain(case["input"]) if plain else cmark_gfm_ext(case["input"])
        if not plain and oracle is not None:
            oracle = normalize_inputs(oracle)
        if ours != case["ours"]:
            print(f"named case {case['name']}: our output changed")
            print(f"  input:  {case['input']!r}")
            print(f"  expect: {case['ours']!r}")
            print(f"  got:    {ours!r}")
            failures += 1
        elif oracle != case["oracle"]:
            print(f"named case {case['name']}: oracle output changed")
            print(f"  input:  {case['input']!r}")
            print(f"  expect: {case['oracle']!r}")
            print(f"  got:    {oracle!r}")
            failures += 1
        elif "js" in case:
            js = commonmark_js(case["input"])
            if js != case["js"]:
                print(f"named case {case['name']}: commonmark.js output changed")
                print(f"  input:  {case['input']!r}")
                print(f"  expect: {case['js']!r}")
                print(f"  got:    {js!r}")
                failures += 1
    return failures


def render_all(docs, mode):
    """Return (plain outputs, gfm outputs, crashes). Batch first; on a crash,
    fall back to one process per document to find the offender."""
    want_plain = mode != "gfm"
    want_gfm = mode != "core"
    try:
        plains = run_render(docs, True) if want_plain else [None] * len(docs)
        gfms = run_render(docs, False) if want_gfm else [None] * len(docs)
        return plains, gfms, []
    except RenderError:
        pass

    plains = [None] * len(docs)
    gfms = [None] * len(docs)
    crashes = []
    for index, doc in enumerate(docs):
        if want_plain:
            try:
                plains[index] = render_one(doc, True)
            except RenderError as error:
                crashes.append(("core", doc, error))
        if want_gfm:
            try:
                gfms[index] = render_one(doc, False)
            except RenderError as error:
                crashes.append(("gfm", doc, error))
    return plains, gfms, crashes


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--count", type=int, default=300, help="documents to generate per run")
    parser.add_argument("--seed", type=int, default=0x4D41524B, help="PRNG seed")
    parser.add_argument("--mode", choices=["both", "core", "gfm"], default="both")
    parser.add_argument("--no-shrink", action="store_true", help="skip shrinking a mismatch")
    parser.add_argument(
        "--max-failures",
        type=int,
        default=0,
        help="stop after this many unexpected failures (0 means run to the end)",
    )
    args = parser.parse_args()

    if not RENDER.exists():
        sys.exit(f"{RENDER} is missing; run `just diff` or `zig build render` first")
    for binary in ("cmark", "cmark-gfm"):
        if shutil.which(binary) is None:
            sys.exit(f"{binary} is not on PATH; enter the dev shell (direnv) first")
    if commonmark_js("") is None:
        sys.exit("commonmark.js failed to load")

    if verify_self_tests() != 0:
        sys.exit(1)
    if verify_known_cases() != 0:
        sys.exit(1)

    started = time.monotonic()
    rng = random.Random(args.seed)
    docs = [generate_document(rng) for _ in range(args.count)]
    plains, gfms, crashes = render_all(docs, args.mode)

    for mode_name, doc, error in crashes:
        print(f"\n{mode_name} render crash on input:\n{doc!r}")
        first_line = error.stderr.splitlines()[0] if error.stderr else str(error)
        print(f"error: {first_line}")
        if not args.no_shrink:
            plain = mode_name == "core"
            minimized = shrink(doc, lambda candidate: render_crashes(candidate, plain), budget=100)
            if minimized != doc:
                print(f"minimized:\n{minimized!r}")

    failures = len(crashes)
    skipped_base = 0
    cmark_only = 0
    cmark_only_examples = []
    known_seen = {}
    known_examples = {}
    checked = 0
    for doc, mine_plain, mine_gfm in zip(docs, plains, gfms):
        if args.max_failures and failures >= args.max_failures:
            break
        checked += 1
        oracle_plain = cmark_plain(doc) if mine_plain is not None else None
        oracle_gfm = cmark_gfm_ext(doc) if mine_gfm is not None else None

        if mine_plain is not None and oracle_plain is not None and mine_plain != oracle_plain:
            minimized = doc if args.no_shrink else shrink(doc, is_core_mismatch)
            our_min = render_one(minimized, True)
            oracle_min = cmark_plain(minimized)
            js = commonmark_js(minimized)
            kind = classify_core(minimized, our_min, oracle_min, js)
            if kind is not None:
                known_seen[kind] = known_seen.get(kind, 0) + 1
                if kind not in known_examples:
                    known_examples[kind] = (minimized, our_min, oracle_min)
            elif js is not None and tiebreak_equal(js, our_min):
                cmark_only += 1
                if len(cmark_only_examples) < 5:
                    cmark_only_examples.append((minimized, our_min, oracle_min))
            else:
                print(f"\ncore mismatch on input:\n{doc!r}")
                if minimized != doc:
                    print(f"minimized:\n{minimized!r}")
                print(f"ours:   {our_min!r}")
                print(f"cmark:  {oracle_min!r}")
                print(f"js:     {js!r}")
                failures += 1

        if mine_gfm is not None and oracle_gfm is not None:
            ours = normalize_inputs(mine_gfm)
            oracle = normalize_inputs(oracle_gfm)
            if ours != oracle:
                if not base_oracles_agree(doc):
                    skipped_base += 1
                else:
                    minimized = doc if args.no_shrink else shrink(doc, is_gfm_mismatch)
                    our_min = normalize_inputs(render_one(minimized, False))
                    oracle_min = normalize_inputs(cmark_gfm_ext(minimized))
                    kind = classify_gfm(minimized, our_min, oracle_min)
                    if kind is None:
                        js = commonmark_js(minimized)
                        core_ours = normalize_inputs(render_one(minimized, True))
                        core_oracle = cmark_plain(minimized)
                        core_kind = classify_core(minimized, core_ours, core_oracle, js)
                        if core_kind is not None:
                            kind = core_kind
                        elif (
                            js is not None
                            and core_oracle is not None
                            and tiebreak_equal(js, core_ours)
                            and not tiebreak_equal(js, core_oracle)
                        ):
                            if args.mode == "gfm":
                                cmark_only += 1
                                if len(cmark_only_examples) < 5:
                                    cmark_only_examples.append((minimized, core_ours, core_oracle))
                            kind = "__cmark_only__"
                    if kind == "__cmark_only__":
                        pass
                    elif kind is not None:
                        known_seen[kind] = known_seen.get(kind, 0) + 1
                        if kind not in known_examples:
                            known_examples[kind] = (minimized, our_min, oracle_min)
                    else:
                        print(f"\ngfm mismatch on input:\n{doc!r}")
                        if minimized != doc:
                            print(f"minimized:\n{minimized!r}")
                        print(f"ours:      {our_min!r}")
                        print(f"cmark-gfm: {oracle_min!r}")
                        failures += 1

    elapsed = time.monotonic() - started
    print(
        f"differential: {checked} of {len(docs)} documents, seed 0x{args.seed:x}, "
        f"{elapsed:.1f}s, {failures} failures, "
        f"{cmark_only} cmark-only, "
        f"{skipped_base} skipped on 0.29 base disagreement"
    )
    if cmark_only:
        print(f"  cmark-only: {len(cmark_only_examples)} of {cmark_only} shown (commonmark.js agrees with us)")
        for example_doc, example_our, example_oracle in cmark_only_examples:
            print(
                f"    e.g. {example_doc!r} ours={example_our!r} cmark={example_oracle!r}"
            )
    for name in sorted(known_seen):
        example_doc, example_our, example_oracle = known_examples[name]
        print(
            f"  known {name}: {known_seen[name]} e.g. {example_doc!r} "
            f"ours={example_our!r} oracle={example_oracle!r}"
        )
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
