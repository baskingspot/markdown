#!/usr/bin/env python3
"""Pathological inputs ported from cmark-gfm's test/pathological_tests.py.

Each case is one input and a regex its HTML must match. Every case runs in a
subprocess through zig-out/bin/markdown-render with a per-case timeout, so a
quadratic or crashing case fails with a clear name instead of hanging the run.

Adapted from github/cmark-gfm at 0.29.0.gfm.14, test/pathological_tests.py
(BSD-2-Clause). The table case needs the table extension; all cases run with
the four GFM extensions enabled.

One change from upstream: its table case uses `-\v` as the delimiter row.
cmark-gfm treats vertical tab as space there; the published GFM §4.10 trims
spaces, so we use `:-`, which makes the same one-column table and keeps the
line from being a setext underline.
"""

import argparse
import itertools
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RENDER = ROOT / "zig-out" / "bin" / "markdown-render"


def hash_collisions():
    refmap_size = 16
    count = 50000

    def badhash(ref):
        h = 0
        for ch in ref:
            h = (ord(ch) + ((h << 6) & 0xFFFFFFFF) + ((h << 16) & 0xFFFFFFFF) - h) & 0xFFFFFFFF
        return (h % refmap_size) == 0

    keys = ("x%d" % i for i in itertools.count())
    collisions = itertools.islice((k for k in keys if badhash(k)), count)
    bad_key = next(collisions)
    document = "".join("[%s]: /url\n\n[%s]\n\n" % (key, bad_key) for key in collisions)
    return document, re.compile(r"(<p>\[%s\]</p>\n){%d}" % (bad_key, count - 1))


def cases():
    return [
        (
            "nested strong emph",
            ("*a **a " * 65000) + "b" + (" a** a*" * 65000),
            re.compile(r"(<em>a <strong>a ){65000}b( a</strong> a</em>){65000}"),
        ),
        (
            "many emph closers with no openers",
            "a_ " * 65000,
            re.compile(r"(a[_] ){64999}a_"),
        ),
        (
            "many emph openers with no closers",
            "_a " * 65000,
            re.compile(r"(_a ){64999}_a"),
        ),
        (
            "many link closers with no openers",
            "a]" * 65000,
            re.compile(r"(a\]){65000}"),
        ),
        (
            "many link openers with no closers",
            "[a" * 65000,
            re.compile(r"(\[a){65000}"),
        ),
        (
            "mismatched openers and closers",
            "*a_ " * 50000,
            re.compile(r"([*]a[_] ){49999}[*]a_"),
        ),
        (
            "openers and closers multiple of 3",
            "a**b" + ("c* " * 50000),
            re.compile(r"a[*][*]b(c[*] ){49999}c[*]"),
        ),
        (
            "link openers and emph closers",
            "[ a_" * 50000,
            re.compile(r"(\[ a_){50000}"),
        ),
        (
            "pattern [ (]( repeated",
            "[ (](" * 80000,
            re.compile(r"(\[ \(\]\(){80000}"),
        ),
        (
            "pattern ![[]() repeated",
            "![[]()" * 160000,
            re.compile(r'(!\[<a href=""></a>){160000}'),
        ),
        (
            "hard link/emph case",
            "**x [a*b**c*](d)",
            re.compile(r'\*\*x <a href="d">a<em>b\*\*c</em></a>'),
        ),
        (
            "nested brackets",
            ("[" * 50000) + "a" + ("]" * 50000),
            re.compile(r"\[{50000}a\]{50000}"),
        ),
        (
            "nested block quotes",
            ("> " * 50000) + "a",
            re.compile(r"(<blockquote>\n){50000}"),
        ),
        (
            "deeply nested lists",
            "".join("  " * x + "* a\n" for x in range(0, 1000)),
            re.compile(
                r"<ul>\n(<li>a\n<ul>\n){999}<li>a</li>\n</ul>\n(</li>\n</ul>\n){999}"
            ),
        ),
        (
            "U+0000 in input",
            "abc\u0000de\u0000",
            re.compile("abc\ufffd?de\ufffd?"),
        ),
        (
            "backticks",
            "".join("e" + "`" * x for x in range(1, 5000)),
            re.compile(r"^<p>[e`]*</p>\n$"),
        ),
        (
            "unclosed links A",
            "[a](<b" * 30000,
            re.compile(r"(\[a\]\(&lt;b){30000}"),
        ),
        (
            "unclosed links B",
            "[a](b" * 30000,
            re.compile(r"(\[a\]\(b){30000}"),
        ),
        (
            "unclosed <!--",
            "</" + "<!--" * 300000,
            re.compile(r"&lt;/(&lt;!--){300000}"),
        ),
        (
            "tables",
            "aaa\rbbb\n:-\n" * 30000,
            re.compile(
                r'^<p>aaa</p>\n<table>\n<thead>\n<tr>\n<th align="left">bbb</th>\n</tr>\n'
                r'</thead>\n<tbody>\n(<tr>\n<td align="left">aaa</td>\n</tr>\n'
                r'<tr>\n<td align="left">bbb</td>\n</tr>\n'
                r'<tr>\n<td align="left">:-</td>\n</tr>\n){29999}</tbody>\n</table>\n$'
            ),
        ),
        ("reference collisions", *hash_collisions()),
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--timeout", type=float, default=60.0, help="seconds per case")
    parser.add_argument("--filter", default="", help="substring of case names to run")
    args = parser.parse_args()

    if not RENDER.exists():
        sys.exit(f"{RENDER} is missing; run `zig build render` first")

    failures = 0
    selected = [(name, text, regex) for name, text, regex in cases() if args.filter in name]
    print(f"pathological: {len(selected)} cases, timeout {args.timeout}s")
    for name, text, regex in selected:
        payload = text.encode("utf-8").hex() + "\n"
        started = time.monotonic()
        try:
            proc = subprocess.run(
                [str(RENDER)],
                input=payload.encode("ascii"),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=args.timeout,
            )
        except subprocess.TimeoutExpired:
            elapsed = time.monotonic() - started
            print(f"  TIMEOUT {name} ({elapsed:.2f}s)")
            failures += 1
            continue
        elapsed = time.monotonic() - started
        if proc.returncode != 0:
            print(f"  ERROR   {name} (exit {proc.returncode})")
            stderr = proc.stderr.decode(errors="replace").splitlines()
            if stderr:
                print(f"          {stderr[0]}")
            failures += 1
            continue
        try:
            output = bytes.fromhex(proc.stdout.decode("ascii").strip()).decode(
                "utf-8", "surrogateescape"
            )
        except ValueError as error:
            print(f"  ERROR   {name} (bad output: {error})")
            failures += 1
            continue
        if regex.search(output) is None:
            print(f"  FAILED  {name} ({elapsed:.2f}s, output mismatch)")
            failures += 1
        else:
            print(f"  ok      {name} ({elapsed:.2f}s)")
    print(f"pathological: {len(selected) - failures} passed, {failures} failed")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
