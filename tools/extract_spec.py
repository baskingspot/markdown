#!/usr/bin/env python3
"""Fetch and write the conformance corpora under test/.

Three upstream sources are pinned by SHA-256:

- commonmark-spec 0.31.2 (spec.txt and LICENSE), copied verbatim.
- The published GFM specification page, https://github.github.com/gfm/
  (Version 0.29-gfm). The page is rendered HTML; the examples are extracted
  into test/gfm/spec.txt in the same fence format spec.txt uses, with the
  section name above each group and the extension label after `example`.
- cmark-gfm's test/extensions.txt, copied verbatim.

The cached downloads live in .zig-cache/spec/. A digest mismatch means the
upstream file changed; review the change before updating a digest here.
"""

import hashlib
import html
import pathlib
import re
import sys
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
CACHE = ROOT / ".zig-cache" / "spec"

FENCE = "`" * 32

SOURCES = {
    "spec.txt": (
        "https://raw.githubusercontent.com/commonmark/commonmark-spec/"
        "9103e341a973013013bb1a80e13567007c5cef6f/spec.txt",
        "257c41ad946f7a1414a499aca402a1aa8fdac3678532266611348c1cf54f4b80",
    ),
    "commonmark-LICENSE": (
        "https://raw.githubusercontent.com/commonmark/commonmark-spec/"
        "9103e341a973013013bb1a80e13567007c5cef6f/LICENSE",
        "3e4806ba6f20073e8ce40da5a0c4b59f7f44287965f538e195a4d734d833557b",
    ),
    "gfm.html": (
        "https://github.github.com/gfm/",
        "b153d814fdfc8624bb6da7449162c1cd707a637f7d1c1b636eb44b9cf63fa220",
    ),
    "extensions.txt": (
        "https://raw.githubusercontent.com/github/cmark-gfm/"
        "7fe8904ee31fa24b772ae565c4908b1394850de6/test/extensions.txt",
        "a2a45e98be9fca95f564f927265a0f63beea6cae5369d1cf4bde44caa51b2a3a",
    ),
}

GFM_LABELS = {
    "Tables (extension)": "table",
    "Task list items (extension)": "tasklist",
    "Strikethrough (extension)": "strikethrough",
    "Autolinks (extension)": "autolink",
    "Disallowed Raw HTML (extension)": "tagfilter",
}

GFM_LICENSE = """\
The files in this directory are derived from upstream works licensed under
CC-BY-SA 4.0: https://creativecommons.org/licenses/by-sa/4.0/

`spec.txt` holds the examples from the GitHub Flavored Markdown Spec,
Version 0.29-gfm (2019-04-06), https://github.github.com/gfm/. The published
specification is based on the CommonMark Spec by John MacFarlane.

`extensions.txt` is copied from https://github.com/github/cmark-gfm at
0.29.0.gfm.14 (commit 7fe8904ee31fa24b772ae565c4908b1394850de6),
test/extensions.txt, Copyright Yuki Izumi.
"""


def fetch(name):
    url, digest = SOURCES[name]
    path = CACHE / name
    if not path.exists():
        CACHE.mkdir(parents=True, exist_ok=True)
        with urllib.request.urlopen(url, timeout=60) as response:
            path.write_bytes(response.read())
    data = path.read_bytes()
    actual = hashlib.sha256(data).hexdigest()
    if actual != digest:
        sys.exit(
            f"{name}: sha256 {actual} does not match the pinned {digest}; "
            "review the upstream change before updating tools/extract_spec.py"
        )
    return data


def split_example_lines(text):
    """Split a code block's text into lines, dropping the final newline."""
    if text.endswith("\n"):
        text = text[:-1]
    if text == "":
        return []
    return text.split("\n")


def extract_gfm(page):
    starts = [m.start() for m in re.finditer(r'<div class="example" id="example-(\d+)">', page)]
    if len(starts) != 677:
        sys.exit(f"expected 677 GFM examples, found {len(starts)}")

    headings = []
    for match in re.finditer(r"<h([123])[^>]*>(.*?)</h\1>", page, re.S):
        body = match.group(2)
        body = re.sub(r'<span class="number">[^<]*</span>', "", body)
        body = re.sub(r"<a [^>]*></a>", "", body)
        text = html.unescape(re.sub(r"<[^>]+>", "", body)).strip()
        headings.append((match.start(), text))

    def clean(fragment):
        fragment = fragment.replace('<span class="space"> </span>', " ")
        fragment = re.sub(r"<[^>]+>", "", fragment)
        return html.unescape(fragment).replace("\u2192", "\t")

    examples = []
    for index, start in enumerate(starts):
        end = starts[index + 1] if index + 1 < len(starts) else len(page)
        chunk = page[start:end]
        number = int(re.match(r'<div class="example" id="example-(\d+)">', chunk).group(1))
        if number != index + 1:
            sys.exit(f"example numbering gap at {number}, expected {index + 1}")
        markdown = re.search(r'<code class="language-markdown">(.*?)</code>', chunk, re.S)
        rendered = re.search(r'<code class="language-html">(.*?)</code>', chunk, re.S)
        if not markdown or not rendered:
            sys.exit(f"example {number} lacks a markdown or html column")
        section = ""
        for position, text in headings:
            if position < start:
                section = text
            else:
                break
        examples.append(
            {
                "number": number,
                "section": section,
                "markdown": clean(markdown.group(1)),
                "html": clean(rendered.group(1)),
            }
        )

    lines = [
        "# GitHub Flavored Markdown Spec examples",
        "# Version 0.29-gfm (2019-04-06), https://github.github.com/gfm/",
        "# Extracted by tools/extract_spec.py. CC-BY-SA 4.0; see LICENSE.",
        "",
    ]
    section = None
    for example in examples:
        if example["section"] != section:
            section = example["section"]
            lines.append(f"# {section}")
            lines.append("")
        label = GFM_LABELS.get(section, "")
        fence = f"{FENCE} example" + (f" {label}" if label else "")
        lines.append(fence)
        lines.extend(split_example_lines(example["markdown"]))
        lines.append(".")
        lines.extend(split_example_lines(example["html"]))
        lines.append(FENCE)
        lines.append("")
    return "\n".join(lines) + "\n", examples


def main():
    commonmark_dir = ROOT / "test" / "commonmark"
    gfm_dir = ROOT / "test" / "gfm"
    commonmark_dir.mkdir(parents=True, exist_ok=True)
    gfm_dir.mkdir(parents=True, exist_ok=True)

    spec = fetch("spec.txt")
    (commonmark_dir / "spec.txt").write_bytes(spec)
    license_text = fetch("commonmark-LICENSE")
    (commonmark_dir / "LICENSE").write_bytes(license_text)

    gfm_page = fetch("gfm.html").decode("utf-8")
    gfm_text, examples = extract_gfm(gfm_page)
    (gfm_dir / "spec.txt").write_text(gfm_text, encoding="utf-8")
    (gfm_dir / "LICENSE").write_text(GFM_LICENSE, encoding="utf-8")
    (gfm_dir / "extensions.txt").write_bytes(fetch("extensions.txt"))

    print(f"wrote test/commonmark/spec.txt: {spec.count((FENCE + ' example').encode())} examples")
    print(f"wrote test/gfm/spec.txt: {len(examples)} examples")
    print("wrote test/gfm/extensions.txt")


if __name__ == "__main__":
    main()
