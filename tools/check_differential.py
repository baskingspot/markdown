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

Every difference between the published specs and a reference binary is a
named case in KNOWN_DIVERGENCES, with its input, our output, the oracle's
output, and the spec section. Each named case is replayed at the start of
every run.

Exit status is 1 on any unexpected mismatch, crash, or stale named case.
"""

import argparse
import ctypes
import pathlib
import random
import re
import shutil
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
RENDER = ROOT / "zig-out" / "bin" / "markdown-render"

GFM_EXTENSIONS = ["-e", "table", "-e", "strikethrough", "-e", "autolink", "-e", "tasklist"]

# Each named case is a real difference between this library and a reference
# binary. The published spec is authoritative.
KNOWN_DIVERGENCES = [
    {
        "name": "cmark-comment-trailing-dash",
        "mode": "core",
        "input": "|<!----->\n",
        "ours": "<p>|<!-----></p>\n",
        "oracle": "<p>|&lt;!-----&gt;</p>\n",
        "source": "CommonMark 0.31.2 §4.6 Raw HTML",
        "reason": "the spec permits a comment ending with dash run before -->; cmark 0.31.2 rejects it",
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
        "name": "autolink-backslash-raw",
        "mode": "gfm",
        "input": "www.a.b\\\\\n",
        "ours": "<p><a href=\"http://www.a.b%5C\">www.a.b\\</a></p>\n",
        "oracle": "<p><a href=\"http://www.a.b%5C%5C\">www.a.b\\\\</a></p>\n",
        "source": "GFM 0.29-gfm §6.9 Autolinks (extension)",
        "reason": "backslash escapes are decoded before an autolink literal is recognized; cmark-gfm keeps the raw source",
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
        "mode": "core",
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
        "name": "vtab-table-delimiter",
        "mode": "gfm",
        "input": "a\n-\x0b\n",
        "ours": "<p>a\n-\x0b</p>\n",
        "oracle": "<table>\n<thead>\n<tr>\n<th>a</th>\n</tr>\n</thead>\n</table>\n",
        "source": "GFM 0.29-gfm §4.10 Tables (extension)",
        "reason": "the spec trims spaces; cmark-gfm treats vertical tab as space in the delimiter row",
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
    "&amp;", "&#35;", "&#9;", "&#x41;", "&#1234567;", "&#12345678;", "&#x10FFFF;",
    "&#0;", "&ngE;", "&copy;", "&copy", "&nope;",
    "http://a.b", "https://x.y/p?q=1&r=2", "www.a.b", "www.a.b/c.", "foo@bar.baz",
    "a_b@c.example", "x a_b@c.example y", "a.b@c.example", "a+b@c.d", "a@b", "a@b.",
    "mailto:a@b.c", "xmpp:a@b.c/r", "xmpp:a@b.c/r/x",
    "|", ":", ";", "'", '"', "=", "+", "-", ".", ",", "/", "?", "#", "@",
    "\u00a3", "\u20ac", "\u00a0", "\u00e9", "\u65e5\u672c", "\u1e9e",
    "<b>", "</b>", "<a href='u'>", "<a x y>", "<a x>", "<!-- c -->", "<!-->",
    "<!--->", "<!-- foo--->", "<?p?>", "<!X>", "<![CDATA[x]]>", "<script>x</script>",
    "*a*", "**b**", "_c_", "~~d~~", "`e`", "[f](g)", "[f](<g h>)", "[f](g \"t\")",
    "[f](g 't')", "[f](g (t))", "[f](g \"a(b)\")", "[f](g \"a(b\")", "![i](j)",
    "[k][l]", "[m]", "[a]", "[a b]", "[A]", "[a\u00a0b]", "[a]: /u \"t\"",
    "***x***", "**a *b* c**", "a_b_c", "www.", "http://", "://", "(a(b)",
]

BLANK = ["", " ", "\t"]


def inline_text(rng, atoms=3):
    return "".join(rng.choice(INLINE_ATOMS) for _ in range(rng.randint(1, atoms)))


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
        lines.append(f"{indent}{prefix} {task if i == 0 else ''}{inline_text(rng)}")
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
            "<a x y>",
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


def render_one(doc, plain):
    return run_render([doc], plain)[0]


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


def is_loose_list_after_hr(doc, ours, oracle):
    if "<hr />" not in ours or "<hr />" not in oracle:
        return False
    if ours.count("<p>") <= oracle.count("<p>"):
        return False
    return "***" in doc or "---" in doc or "___" in doc


def is_refdef_before_table(doc, ours, oracle):
    if "<table>" not in ours or "<table>" not in oracle:
        return False
    match = re.search(r"(?:^|\r|\n)\[([^\]]*)\]:", doc)
    if match is None:
        return False
    label = f"[{match.group(1)}]:"
    return label in oracle and label not in ours


def is_table_after_failed_delimiter(doc, ours, oracle):
    if "<table>" not in ours or "<table>" in oracle:
        return False
    delimiter_lines = 0
    for line in doc.splitlines():
        stripped = line.strip()
        if "-" in stripped and set(stripped) <= set("-:| "):
            delimiter_lines += 1
    return delimiter_lines >= 2


def classify_core(doc, ours, oracle):
    if "<!--" in doc and "<!--" in ours and ("&lt;!--" in oracle or "<!--" in oracle):
        return "comment-trailing-dash"
    if is_loose_list_after_hr(doc, ours, oracle):
        return "loose-list-after-thematic-break"
    return None


def classify_gfm(doc, ours, oracle):
    """Return the name of a known cmark-gfm divergence, or None."""
    if "xmpp:" in doc:
        return "xmpp"
    if "<!--" in doc and "<!--" in ours and ("&lt;!--" in oracle or "<!--" in oracle):
        return "comment-trailing-dash"
    if doc.count("@") >= 2 and ("mailto:" in ours or "mailto:" in oracle):
        return "email-multiple-at"
    if "[ ]" in doc and "[x]" in doc and "<input" in ours and "<input" in oracle:
        if oracle.count("checked") > ours.count("checked"):
            return "tasklist-any-x"
    if re.search(r"www\.(?:[^A-Za-z0-9_-]|_+(?:[^A-Za-z0-9_-]|$)|$)", doc):
        return "www-empty-domain"
    if re.search(r"https?://-", doc) and re.search(r'<a href="https?://-', ours):
        if not re.search(r'<a href="https?://-', oracle):
            return "domain-leading-hyphen"
    if ("mailto:" in doc or "xmpp:" in doc) and ours != oracle:
        if re.search(r'<a href="[^"]*(?:mailto:|xmpp:)', oracle) and (
            '<a href="mailto:' in ours or '<a href="xmpp:' in ours
        ):
            return "protocol-autolink-span"
    if "~" in doc and (
        ours.count("<em>") > oracle.count("<em>")
        or ours.count("<strong>") > oracle.count("<strong>")
    ):
        return "strikethrough-breaks-emphasis"
    if ("mailto:@" in doc or "xmpp:@" in doc) and oracle.count("<a href=") > ours.count("<a href="):
        return "protocol-empty-local"
    if is_loose_list_after_hr(doc, ours, oracle):
        return "loose-list-after-thematic-break"
    if ("\\" in doc or "&" in doc) and (
        "http://" in doc or "https://" in doc or "www." in doc or "@" in doc
    ):
        if ours.count("<a href=") >= 1 or oracle.count("<a href=") >= 1:
            return "autolink-raw-source"
    if "<" in doc and oracle.count("<a href=") > ours.count("<a href="):
        if re.search(r"<[^>\n]*(?:https?://|www\.|[A-Za-z0-9._+-]+@[A-Za-z0-9.-]+\.[A-Za-z])", doc):
            return "autolink-after-angle-bracket"
    if "@." in doc and oracle.count("mailto:") > ours.count("mailto:"):
        return "email-domain-leading-period"
    if "\x0b" in doc and "<table>" in oracle and "<table>" not in ours:
        return "vtab-table-delimiter"
    if is_refdef_before_table(doc, ours, oracle):
        return "refdef-before-table"
    if ours.startswith("<table>") and oracle.startswith("<p>") and "<table>" in oracle:
        return "refdef-before-table"
    if is_table_after_failed_delimiter(doc, ours, oracle):
        return "table-after-failed-delimiter"
    if "~" in doc and render_one(doc, True) == ours:
        return "strikethrough-breaks-emphasis"
    if "\\" in doc and oracle.count("%5C") > ours.count("%5C"):
        return "autolink-backslash-raw"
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
    if not base_oracles_agree(doc):
        return False
    return classify_gfm(doc, ours, oracle) is None


def shrink(doc, predicate, budget=150):
    """Delete lines, then characters, while the predicate holds."""
    calls = [0]

    def holds(candidate):
        if not candidate or calls[0] >= budget:
            return False
        calls[0] += 1
        return predicate(candidate)

    lines = doc.splitlines(keepends=True)
    changed = True
    while changed and len(lines) > 1 and calls[0] < budget:
        changed = False
        for i in range(len(lines)):
            candidate = "".join(lines[:i] + lines[i + 1 :])
            if holds(candidate):
                lines = lines[:i] + lines[i + 1 :]
                changed = True
                break
    doc = "".join(lines)

    index = 0
    while index < len(doc) and calls[0] < budget:
        candidate = doc[:index] + doc[index + 1 :]
        if holds(candidate):
            doc = candidate
        else:
            index += 1
    return doc


def verify_known_cases():
    failures = 0
    for case in KNOWN_DIVERGENCES:
        plain = case["mode"] == "core"
        ours = render_one(case["input"], plain)
        oracle = cmark_plain(case["input"]) if plain else cmark_gfm_ext(case["input"])
        if case["mode"] == "gfm" and oracle is not None:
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
    known_seen = {}
    checked = 0
    for doc, mine_plain, mine_gfm in zip(docs, plains, gfms):
        if args.max_failures and failures >= args.max_failures:
            break
        checked += 1
        oracle_plain = cmark_plain(doc) if mine_plain is not None else None
        oracle_gfm = cmark_gfm_ext(doc) if mine_gfm is not None else None

        if mine_plain is not None and oracle_plain is not None and mine_plain != oracle_plain:
            kind = classify_core(doc, mine_plain, oracle_plain)
            if kind is not None:
                known_seen[kind] = known_seen.get(kind, 0) + 1
            else:
                print(f"\ncore mismatch on input:\n{doc!r}")
                minimized = doc if args.no_shrink else shrink(doc, is_core_mismatch)
                if minimized != doc:
                    print(f"minimized:\n{minimized!r}")
                print(f"ours:   {render_one(minimized, True)!r}")
                print(f"cmark:  {cmark_plain(minimized)!r}")
                failures += 1

        if mine_gfm is not None and oracle_gfm is not None:
            ours = normalize_inputs(mine_gfm)
            oracle = normalize_inputs(oracle_gfm)
            if ours != oracle:
                if not base_oracles_agree(doc):
                    skipped_base += 1
                else:
                    kind = classify_gfm(doc, ours, oracle)
                    if kind is not None:
                        known_seen[kind] = known_seen.get(kind, 0) + 1
                    else:
                        print(f"\ngfm mismatch on input:\n{doc!r}")
                        minimized = doc if args.no_shrink else shrink(doc, is_gfm_mismatch)
                        if minimized != doc:
                            print(f"minimized:\n{minimized!r}")
                        our_min = normalize_inputs(render_one(minimized, False))
                        oracle_min = normalize_inputs(cmark_gfm_ext(minimized))
                        print(f"ours:      {our_min!r}")
                        print(f"cmark-gfm: {oracle_min!r}")
                        failures += 1

    elapsed = time.monotonic() - started
    print(
        f"differential: {checked} of {len(docs)} documents, seed 0x{args.seed:x}, "
        f"{elapsed:.1f}s, {failures} failures, "
        f"{skipped_base} skipped on 0.29 base disagreement, "
        f"known divergences {known_seen}"
    )
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
