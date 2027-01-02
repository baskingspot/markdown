//! The conformance suites: CommonMark 0.31.2, the published GFM spec, and
//! cmark-gfm's extension edge cases.
//!
//! Fixtures live beside this file and are generated or copied by
//! tools/extract_spec.py. Each fixture uses the spec.txt fence format: a line
//! of 32 backticks and `example`, an optional extension label, markdown, a
//! line `.`, expected HTML, and the closing fence.
//!
//! Expected failures are listed by example number. A listed example that
//! passes is a failure too, so the list can only shrink.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

const markdown = @import("markdown");

const max_shown = 10;
const fence = "````````````````````````````````";

const Suite = enum {
    commonmark,
    gfm_section,
    gfm_all,
    extensions,
    extra,
};

const Example = struct {
    number: u32,
    section: []const u8,
    label: []const u8,
    markdown: []const u8,
    html: []const u8,
};

const Inventory = struct {
    arena: std.heap.ArenaAllocator,
    examples: []Example,

    fn deinit(self: *Inventory) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Copies `source`, replacing the right arrow the specs use for a tab with an
/// actual tab, and splits it into examples.
fn load(gpa: mem.Allocator, source: []const u8) !Inventory {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const allocator = arena.allocator();

    const arrow = "\xe2\x86\x92";
    const text = try allocator.alloc(u8, source.len);
    var length: usize = 0;
    var index: usize = 0;
    while (index < source.len) {
        if (mem.startsWith(u8, source[index..], arrow)) {
            text[length] = '\t';
            length += 1;
            index += arrow.len;
        } else {
            text[length] = source[index];
            length += 1;
            index += 1;
        }
    }
    const body = text[0..length];

    var examples: std.ArrayList(Example) = .empty;
    var section: []const u8 = "";
    var number: u32 = 0;
    var line: LineIterator = .{ .text = body };
    while (line.next()) |current| {
        if (current.text.len > 0 and current.text[0] == '#') {
            var level: usize = 0;
            while (level < current.text.len and current.text[level] == '#') level += 1;
            // A subsection heading (### and deeper) stays in its ## section.
            if (level <= 2) {
                section = mem.trim(u8, current.text[level..], &ascii.whitespace);
            }
            continue;
        }
        if (!isExampleFence(current.text)) continue;

        const after_keyword = current.text[fence.len + " example".len ..];
        const label = mem.trim(u8, after_keyword, &ascii.whitespace);
        const markdown_start = current.next;
        var markdown_end: ?usize = null;
        while (line.next()) |md_line| {
            if (mem.eql(u8, md_line.text, ".")) {
                markdown_end = md_line.start;
                break;
            }
        }
        const html_start = line.position;
        var html_end: ?usize = null;
        while (line.next()) |html_line| {
            if (mem.eql(u8, html_line.text, fence)) {
                html_end = html_line.start;
                break;
            }
        }
        const md_end = markdown_end orelse return error.MissingExampleSeparator;
        const expected_end = html_end orelse return error.MissingExampleFence;
        number += 1;
        try examples.append(allocator, .{
            .number = number,
            .section = section,
            .label = label,
            .markdown = body[markdown_start..md_end],
            .html = body[html_start..expected_end],
        });
    }

    return .{ .arena = arena, .examples = try examples.toOwnedSlice(allocator) };
}

fn isExampleFence(line: []const u8) bool {
    if (line.len < fence.len + " example".len) return false;
    if (!mem.eql(u8, line[0..fence.len], fence)) return false;
    if (!mem.startsWith(u8, line[fence.len..], " example")) return false;
    if (line.len == fence.len + " example".len) return true;
    return line[fence.len + " example".len] == ' ';
}

const Line = struct {
    start: usize,
    next: usize,
    text: []const u8,
};

const LineIterator = struct {
    text: []const u8,
    position: usize = 0,

    fn next(self: *LineIterator) ?Line {
        if (self.position >= self.text.len) return null;
        const start = self.position;
        const end = mem.findScalarPos(u8, self.text, start, '\n') orelse self.text.len;
        self.position = if (end < self.text.len) end + 1 else self.text.len;
        return .{ .start = start, .next = self.position, .text = self.text[start..end] };
    }
};

const Override = struct {
    number: u32,
    html: []const u8,
    source: []const u8,
    reason: []const u8,
};

/// The GFM page's base examples predate CommonMark 0.31.2's comment grammar.
/// 0.31.2 wins, so these two expectations come from cmark 0.31.2 and §4.6.
const override_raw_html_649: Override = .{
    .number = 649,
    .html = "<p>foo <!-- not a comment -- two hyphens --></p>\n",
    .source = "CommonMark 0.31.2 §4.6 Raw HTML",
    .reason = "0.29-gfm expects the old comment rule; 0.31.2 allows `--` inside a comment",
};
const override_raw_html_650: Override = .{
    .number = 650,
    .html = "<p>foo <!--> foo --&gt;</p>\n<p>foo <!-- foo---></p>\n",
    .source = "CommonMark 0.31.2 §4.6 Raw HTML",
    .reason = "0.29-gfm expects the old rule; 0.31.2 accepts `<!-- foo--->`",
};

/// In the all-extensions pass, the autolink extension changes three base
/// examples written before extended autolinks existed.
const override_autolink_617: Override = .{
    .number = 617,
    .html = "<p>&lt; <a href=\"http://foo.bar\">http://foo.bar</a> &gt;</p>\n",
    .source = "GFM 0.29-gfm §6.9 Autolinks (extension)",
    .reason = "the base example predates extended autolinks; the URL follows a space",
};
const override_autolink_620: Override = .{
    .number = 620,
    .html = "<p><a href=\"http://example.com\">http://example.com</a></p>\n",
    .source = "GFM 0.29-gfm §6.9 Autolinks (extension)",
    .reason = "the base example predates extended autolinks; the URL starts the line",
};
const override_autolink_621: Override = .{
    .number = 621,
    .html = "<p><a href=\"mailto:foo@bar.example.com\">foo@bar.example.com</a></p>\n",
    .source = "GFM 0.29-gfm §6.9 Autolinks (extension)",
    .reason = "the base example predates extended autolinks; the address starts the line",
};

const gfm_section_overrides = [_]Override{
    override_raw_html_649,
    override_raw_html_650,
};

const gfm_all_overrides = [_]Override{
    override_autolink_617,
    override_autolink_620,
    override_autolink_621,
    override_raw_html_649,
    override_raw_html_650,
};

fn expectedHtml(suite: Suite, example: Example) []const u8 {
    const list: []const Override = switch (suite) {
        .commonmark => &.{},
        .gfm_section => &gfm_section_overrides,
        .gfm_all => &gfm_all_overrides,
        .extensions => &.{},
        .extra => &.{},
    };
    for (list) |override| {
        if (override.number == example.number) return override.html;
    }
    return example.html;
}

const Report = struct {
    passed: u32 = 0,
    expected_failures: u32 = 0,
    line_endings_expected: u32 = 0,
    unexpected_failures: u32 = 0,
    stale_expected_failures: u32 = 0,
    shown: u32 = 0,
};

const LineEndingFailure = struct {
    suite: Suite,
    variant: []const u8,
    number: u32,
};

/// Line-ending variants that currently differ from LF. Each entry must shrink:
/// a listed variant that starts matching LF fails the suite until removed.
const known_line_ending_failures: []const LineEndingFailure = &.{};

fn lineEndingKnownFailure(suite: Suite, variant: []const u8, number: u32) bool {
    for (known_line_ending_failures) |entry| {
        if (entry.suite == suite and entry.number == number and
            mem.eql(u8, entry.variant, variant)) return true;
    }
    return false;
}

const known_failures_commonmark: []const u32 = &.{};
const known_failures_gfm_section: []const u32 = &.{};
const known_failures_gfm_all: []const u32 = &.{};
const known_failures_extensions: []const u32 = &.{};
const known_failures_extra: []const u32 = &.{};

fn knownFailure(suite: Suite, number: u32) bool {
    const list: []const u32 = switch (suite) {
        .commonmark => known_failures_commonmark,
        .gfm_section => known_failures_gfm_section,
        .gfm_all => known_failures_gfm_all,
        .extensions => known_failures_extensions,
        .extra => known_failures_extra,
    };
    for (list) |entry| {
        if (entry == number) return true;
    }
    return false;
}

const RenderCase = struct {
    extensions: std.EnumSet(markdown.Extension) = .empty,
    html: markdown.HtmlWriter.Options = .trusted,
    normalize_inputs: bool = false,
    ignore_expected: bool = false,
};

fn sectionExtensions(label: []const u8) !std.EnumSet(markdown.Extension) {
    var set: std.EnumSet(markdown.Extension) = .empty;
    if (label.len == 0) return set;
    if (mem.eql(u8, label, "table")) {
        set.insert(.tables);
    } else if (mem.eql(u8, label, "tasklist")) {
        set.insert(.task_items);
    } else if (mem.eql(u8, label, "strikethrough")) {
        set.insert(.strikethrough);
    } else if (mem.eql(u8, label, "autolink")) {
        set.insert(.autolinks);
    } else if (mem.eql(u8, label, "tagfilter")) {
        // Raw HTML filtering is an HTML writer option, not a parser extension.
    } else {
        return error.UnknownExtensionLabel;
    }
    return set;
}

fn render(
    gpa: mem.Allocator,
    source: []const u8,
    case: RenderCase,
    out: *Io.Writer,
) !void {
    const parser_options: markdown.Parser.Options = .{ .extensions = case.extensions };
    try markdown.renderHtml(gpa, source, out, parser_options, case.html);
}

/// cmark-gfm's extensions.txt writes checkbox inputs in its own attribute
/// order. The published GFM spec fixes the order this library writes.
fn normalizeInputs(gpa: mem.Allocator, html: []const u8) ![]u8 {
    const disabled = "<input type=\"checkbox\" disabled=\"\" />";
    const checked = "<input type=\"checkbox\" checked=\"\" disabled=\"\" />";
    const variants: [2][2][]const u8 = .{
        .{ disabled, "<input disabled=\"\" type=\"checkbox\">" },
        .{ checked, "<input checked=\"\" disabled=\"\" type=\"checkbox\">" },
    };
    var current = try gpa.dupe(u8, html);
    for (variants) |pair| {
        const replaced = try replaceAll(gpa, current, pair[0], pair[1]);
        gpa.free(current);
        current = replaced;
    }
    return current;
}

fn replaceAll(
    gpa: mem.Allocator,
    haystack: []const u8,
    needle: []const u8,
    replacement: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = haystack;
    while (mem.find(u8, rest, needle)) |at| {
        try out.appendSlice(gpa, rest[0..at]);
        try out.appendSlice(gpa, replacement);
        rest = rest[at + needle.len ..];
    }
    try out.appendSlice(gpa, rest);
    return out.toOwnedSlice(gpa);
}

const included_extension_sections = [_][]const u8{
    "Tables",
    "Strikethroughs",
    "Autolinks",
    "HTML tag filter",
    "Interop",
    "Task lists",
};

fn extensionSectionIncluded(section: []const u8) bool {
    for (included_extension_sections) |name| {
        if (mem.eql(u8, name, section)) return true;
    }
    return false;
}

fn renderCaseFor(suite: Suite, example: Example) !?RenderCase {
    switch (suite) {
        .commonmark => return .{},
        .gfm_section => {
            var case: RenderCase = .{ .extensions = try sectionExtensions(example.label) };
            if (mem.eql(u8, example.label, "tagfilter")) {
                case.html = .{ .raw_html = .filter, .urls = .any };
            }
            return case;
        },
        .gfm_all => {
            var case: RenderCase = .{ .extensions = markdown.gfm };
            if (mem.eql(u8, example.label, "tagfilter")) {
                case.html = .{ .raw_html = .filter, .urls = .any };
            }
            return case;
        },
        .extensions => {
            if (!extensionSectionIncluded(example.section)) return null;
            var case: RenderCase = .{ .extensions = markdown.gfm, .normalize_inputs = true };
            if (mem.eql(u8, example.section, "HTML tag filter")) {
                case.html = .{ .raw_html = .filter, .urls = .any };
            }
            const expected = mem.trim(u8, example.html, &ascii.whitespace);
            if (mem.eql(u8, expected, "<IGNORE>")) case.ignore_expected = true;
            return case;
        },
        .extra => return .{ .extensions = markdown.gfm },
    }
}

/// Rewrites CRLF and lone CR line endings as LF.
fn normalizeLineEndings(gpa: mem.Allocator, source: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < source.len) {
        if (source[i] == '\r') {
            try out.append(gpa, '\n');
            i += 1;
            if (i < source.len and source[i] == '\n') i += 1;
        } else {
            try out.append(gpa, source[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Rewrites every LF in an LF-normalized `source` as `ending`. The HTML
/// parser must give the same output for CR, CRLF, and LF line endings.
fn withLineEnding(gpa: mem.Allocator, source: []const u8, ending: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = source;
    while (mem.findScalar(u8, rest, '\n')) |at| {
        try out.appendSlice(gpa, rest[0..at]);
        try out.appendSlice(gpa, ending);
        rest = rest[at + 1 ..];
    }
    try out.appendSlice(gpa, rest);
    return out.toOwnedSlice(gpa);
}

fn runSuite(
    gpa: mem.Allocator,
    suite: Suite,
    fixture: []const u8,
    label: []const u8,
) !void {
    var inventory = try load(gpa, fixture);
    defer inventory.deinit();

    var report: Report = .{};
    for (inventory.examples) |example| {
        const case = (try renderCaseFor(suite, example)) orelse continue;

        var output: Io.Writer.Allocating = .init(gpa);
        defer output.deinit();
        render(gpa, example.markdown, case, &output.writer) catch |err| {
            std.debug.print("example {d} ({s}) failed to render: {s}\n", .{
                example.number,
                example.section,
                @errorName(err),
            });
            report.unexpected_failures += 1;
            continue;
        };
        var actual = output.written();

        const lf_source = try normalizeLineEndings(gpa, example.markdown);
        defer gpa.free(lf_source);
        var lf_variant_output: Io.Writer.Allocating = .init(gpa);
        defer lf_variant_output.deinit();
        try render(gpa, lf_source, case, &lf_variant_output.writer);

        const variants = [_]struct { name: []const u8, ending: []const u8 }{
            .{ .name = "crlf", .ending = "\r\n" },
            .{ .name = "cr", .ending = "\r" },
        };
        for (variants) |variant| {
            const variant_source = try withLineEnding(gpa, lf_source, variant.ending);
            defer gpa.free(variant_source);
            var variant_output: Io.Writer.Allocating = .init(gpa);
            defer variant_output.deinit();
            try render(gpa, variant_source, case, &variant_output.writer);
            const known = lineEndingKnownFailure(suite, variant.name, example.number);
            if (!mem.eql(u8, variant_output.written(), lf_variant_output.written())) {
                if (known) {
                    report.line_endings_expected += 1;
                } else {
                    report.unexpected_failures += 1;
                    if (report.shown < max_shown) {
                        report.shown += 1;
                        std.debug.print(
                            "{s}: example {d} ({s}) {s} line endings differ from LF\n" ++
                                "--- markdown (LF) ---\n{s}\n--- LF ---\n{s}\n" ++
                                "--- {s} ---\n{s}\n",
                            .{
                                label,
                                example.number,
                                example.section,
                                variant.name,
                                example.markdown,
                                lf_variant_output.written(),
                                variant.name,
                                variant_output.written(),
                            },
                        );
                    }
                }
            } else if (known) {
                report.stale_expected_failures += 1;
                std.debug.print(
                    "{s}: example {d} ({s}) {s} now matches LF; " ++
                        "remove it from known line-ending failures\n",
                    .{ label, example.number, example.section, variant.name },
                );
            }
        }

        const want = if (suite == .extensions) example.html else expectedHtml(suite, example);
        var owned_want: ?[]u8 = null;
        defer if (owned_want) |bytes| gpa.free(bytes);
        var owned_actual: ?[]u8 = null;
        defer if (owned_actual) |bytes| gpa.free(bytes);
        var comparable_want = want;
        if (case.normalize_inputs) {
            owned_want = try normalizeInputs(gpa, want);
            owned_actual = try normalizeInputs(gpa, actual);
            comparable_want = owned_want.?;
            actual = owned_actual.?;
        }

        const passed = case.ignore_expected or mem.eql(u8, comparable_want, actual);
        if (passed) {
            if (knownFailure(suite, example.number)) {
                report.stale_expected_failures += 1;
                std.debug.print(
                    "{s}: example {d} ({s}) now passes; remove it from known failures\n",
                    .{ label, example.number, example.section },
                );
            } else {
                report.passed += 1;
            }
        } else if (knownFailure(suite, example.number)) {
            report.expected_failures += 1;
        } else {
            report.unexpected_failures += 1;
            if (report.shown < max_shown) {
                report.shown += 1;
                std.debug.print(
                    "\n{s}: example {d} ({s}){s}{s}{s}\n" ++
                        "--- markdown ---\n{s}\n--- expected ---\n{s}\n--- actual ---\n{s}\n",
                    .{
                        label,
                        example.number,
                        example.section,
                        if (example.label.len > 0) " [" else "",
                        example.label,
                        if (example.label.len > 0) "]" else "",
                        example.markdown,
                        comparable_want,
                        actual,
                    },
                );
            }
        }
    }

    std.debug.print(
        "conformance {s}: {d} passed, {d} known failures, {d} unexpected failures\n",
        .{ label, report.passed, report.expected_failures, report.unexpected_failures },
    );
    if (report.line_endings_expected > 0) {
        std.debug.print("{s}: {d} known line-ending failures\n", .{
            label,
            report.line_endings_expected,
        });
    }
    if (report.stale_expected_failures > 0) {
        std.debug.print("{s}: {d} listed failures now pass\n", .{
            label,
            report.stale_expected_failures,
        });
    }
    try testing.expectEqual(@as(u32, 0), report.unexpected_failures);
    try testing.expectEqual(@as(u32, 0), report.stale_expected_failures);
}

test "commonmark 0.31.2 spec examples" {
    const fixture = @embedFile("commonmark/spec.txt");
    var inventory = try load(testing.allocator, fixture);
    defer inventory.deinit();
    try testing.expectEqual(@as(usize, 652), inventory.examples.len);
    try runSuite(testing.allocator, .commonmark, fixture, "commonmark");
}

test "gfm published examples, each section's extensions" {
    const fixture = @embedFile("gfm/spec.txt");
    var inventory = try load(testing.allocator, fixture);
    defer inventory.deinit();
    try testing.expectEqual(@as(usize, 677), inventory.examples.len);
    try runSuite(testing.allocator, .gfm_section, fixture, "gfm section");
}

test "gfm published examples, all four extensions" {
    const fixture = @embedFile("gfm/spec.txt");
    try runSuite(testing.allocator, .gfm_all, fixture, "gfm all");
}

test "cmark-gfm extension edge cases" {
    const fixture = @embedFile("gfm/extensions.txt");
    var inventory = try load(testing.allocator, fixture);
    defer inventory.deinit();
    try testing.expectEqual(@as(usize, 30), inventory.examples.len);
    try runSuite(testing.allocator, .extensions, fixture, "extensions");
}

test "targeted differential cases" {
    const fixture = @embedFile("extra.txt");
    var inventory = try load(testing.allocator, fixture);
    defer inventory.deinit();
    try testing.expectEqual(@as(usize, 79), inventory.examples.len);
    try runSuite(testing.allocator, .extra, fixture, "extra");
}
