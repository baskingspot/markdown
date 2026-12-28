# markdown: Markdown in Zig: CommonMark and GitHub Flavored Markdown, parsed from the specs. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

markdown := "README.md AGENTS.md CHANGELOG.md THIRD_PARTY.md docs/content docs/config.toml docs/slop .github"

[private]
default:
    @just --list

[doc("Run unit tests, table tests, conformance suites, guide examples, limits, and the fuzz seed replay")]
[group("test")]
test:
    zig build test --summary all

[doc("Fuzz the parser's event-stream properties with a bounded number of inputs")]
[group("test")]
fuzz BUDGET="10K":
    #!/usr/bin/env bash
    set -euo pipefail
    # Zig 0.17.1 can exit successfully after a crash. If saving the
    # input fails, the file error can replace the crash diagnostic.
    log=$(mktemp)
    trap 'rm -f "$log"' EXIT
    zig build fuzz --fuzz={{ quote(BUDGET) }} 2>&1 | tee "$log"
    if grep -Eq '^error:|failed with error\.|terminated with signal|input saved to ' "$log"; then
        echo 'fuzz: Zig reported a failure but exited successfully' >&2
        exit 1
    fi
    if ! grep -q '======= FUZZING REPORT =======' "$log"; then
        echo 'fuzz: missing fuzzing report' >&2
        exit 1
    fi

[doc("Differential run against cmark 0.31.2 and cmark-gfm on generated Markdown fragments")]
[group("test")]
diff COUNT="300":
    zig build render
    python3 tools/check_differential.py --count {{ quote(COUNT) }}

[doc("Pathological inputs from cmark-gfm, each with a timeout")]
[group("test")]
pathological TIMEOUT="60":
    zig build render
    python3 tools/pathological.py --timeout {{ quote(TIMEOUT) }}

[doc("Regenerate src/entities.zig and src/unicode.zig from the pinned upstream data")]
[group("build")]
tables:
    python3 tools/gen_tables.py

[doc("Fetch and extract the CommonMark and GFM conformance corpora under test/")]
[group("build")]
specs:
    python3 tools/extract_spec.py

[doc("Lint Zig, Nix, Markdown, the workflows, and this justfile: ziglint, ziglint fmt, nix fmt, oxfmt, actionlint, zizmor, and just --fmt")]
[group("lint")]
lint:
    ziglint
    ziglint fmt --check src docs/examples test build.zig
    nix fmt -- --ci
    oxfmt --check {{ markdown }}
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src docs/examples test build.zig
    nix fmt
    oxfmt {{ markdown }}
    just --fmt

[doc("Run the benchmarks; args pass to the binary: just bench --benchtime=250ms --filter=Inline")]
[group("bench")]
bench *ARGS:
    zig build bench -- {{ ARGS }}

[doc("Run every benchmark once: proves the suite builds and runs, without measuring")]
[group("bench")]
bench-smoke:
    zig build bench -- --benchtime=8x --count=1 --no-env

[doc("Everything CI runs: the tests, lint, and the site build")]
[group("ci")]
ci: test bench-smoke lint doc

[doc("Build the site into zig-out/site/markdown/: the guide (Zola, from docs/) and the API reference (docgen JSON, rendered by the theme's api.html) under api/. The router in baskingspot/site serves /markdown/... from it")]
[group("docs")]
doc: api
    baskingspot-docs build markdown

[doc("Edit the guide with live reload (http://127.0.0.1:1111), API reference included")]
[group("docs")]
guide: api
    baskingspot-docs serve markdown

# The API reference data. docgen comes from the baskingspot flake's docs shell,
# so this is not a Zig build dependency.
[private]
api:
    docgen --root src/root.zig --title markdown --repo-url https://github.com/baskingspot/markdown --rev main --format json --out docs/data

[doc("Deploy the rendered docs to Cloudflare as an assets-only Worker (config in wrangler.jsonc). Needs CLOUDFLARE_API_TOKEN in the environment, plus CLOUDFLARE_ACCOUNT_ID if the token can see more than one account")]
[group("docs")]
doc-deploy: doc
    wrangler deploy
