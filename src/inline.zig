//! CommonMark phase 2: raw leaf content in, nested inline events out. The
//! delimiter and bracket stacks are explicit; no inline rule recurses.

const std = @import("std");
const ArrayList = std.ArrayList;
const ascii = std.ascii;
const assert = std.debug.assert;
const EnumSet = std.EnumSet;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const unicode = std.unicode;

const block = @import("block.zig");
const Event = @import("Event.zig");
const html_scan = @import("html_scan.zig");
const link_scan = @import("link_scan.zig");
const options = @import("options.zig");
const unicode_data = @import("unicode.zig");

const none = math.maxInt(u32);
const References = std.StringHashMapUnmanaged(block.Reference);

const Node = struct {
    start: u32,
    end: u32,
    parent: u32,
    first_child: u32,
    last_child: u32,
    previous_sibling: u32,
    next_sibling: u32,
    data: Data,
};

const Role = enum(u2) { ordinary, decoded, delimiter, bracket };

const static_text_tag: u30 = 0x3fffff00;
const static_bytes = blk: {
    var bytes: [256]u8 = undefined;
    for (&bytes, 0..) |*byte, index| byte.* = @intCast(index);
    break :blk bytes;
};

const Text = packed struct(u32) {
    index: u30,
    role: Role,
};

const Data = union(enum) {
    root,
    text: Text,
    html: Text,
    math,
    soft_break,
    hard_break,
    emphasis,
    strong,
    strikethrough,
    code_span,
    html_inline,
    inline_math,
    display_math,
    link: u32,
    image: u32,
    footnote_reference: u32,
};

const Input = union(enum) {
    root,
    element: Event.Element,
    text: []const u8,
    decoded_text: []const u8,
    html: []const u8,
    math,
    soft_break,
    hard_break,
};

comptime {
    assert(@sizeOf(Node) == 36);
    assert(@sizeOf(Data) == 8);
    assert(@sizeOf(Text) == 4);
    assert(@sizeOf(Delimiter) == 24);
    assert(@sizeOf(Bracket) == 20);
}

const Delimiter = struct {
    character: u8,
    run_length: u32,
    can_open: bool,
    can_close: bool,
    node: u32,
    position: u32,
    previous: u32,
    next: u32,
};

const Bracket = struct {
    node: u32,
    position: u32,
    previous: u32,
    image: bool,
    active: bool,
    bracket_after: bool,
    in_link: bool,
    in_image: bool,
};

const HtmlSkip = enum { comment, cdata, declaration, processing_instruction };

const Frame = union(enum) { enter: u32, exit: u32 };

pub const Scratch = struct {
    nodes: ArrayList(Node) = .empty,
    delimiters: ArrayList(Delimiter) = .empty,
    brackets: ArrayList(Bracket) = .empty,
    failed_backticks: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    strings: ArrayList([]const u8) = .empty,
    links: ArrayList(Event.Link) = .empty,
    events: ArrayList(Event) = .empty,
    pending: ArrayList(Frame) = .empty,

    pub fn deinit(self: *Scratch, gpa: Allocator) void {
        self.nodes.deinit(gpa);
        self.delimiters.deinit(gpa);
        self.brackets.deinit(gpa);
        self.failed_backticks.deinit(gpa);
        self.strings.deinit(gpa);
        self.links.deinit(gpa);
        self.events.deinit(gpa);
        self.pending.deinit(gpa);
        self.* = undefined;
    }

    fn clear(self: *Scratch) void {
        self.nodes.clearRetainingCapacity();
        self.delimiters.clearRetainingCapacity();
        self.brackets.clearRetainingCapacity();
        self.failed_backticks.clearRetainingCapacity();
        self.strings.clearRetainingCapacity();
        self.links.clearRetainingCapacity();
        self.events.clearRetainingCapacity();
        self.pending.clearRetainingCapacity();
    }
};

const Parser = struct {
    arena: Allocator,
    scratch: Allocator,
    gpa: Allocator,
    content: block.Content,
    end: u32,
    references: *const References,
    footnotes: *const block.Footnotes,
    extensions: EnumSet(options.Extension),
    expanded: *u64,
    expansion_limit: u64,
    nodes: *ArrayList(Node),
    strings: *ArrayList([]const u8),
    links: *ArrayList(Event.Link),
    delimiters: *ArrayList(Delimiter),
    brackets: *ArrayList(Bracket),
    pending_frames: *ArrayList(Frame),
    last_delimiter: u32 = none,
    last_bracket: u32 = none,
    no_link_openers: bool = true,
    failed_backticks: *std.AutoHashMapUnmanaged(u32, u32),
    backticks_scanned: bool = false,
    html_skip: EnumSet(HtmlSkip) = .empty,

    fn node(self: *Parser, index: u32) *Node {
        return &self.nodes.items[index];
    }

    fn delimiter(self: *Parser, index: u32) *Delimiter {
        return &self.delimiters.items[index];
    }

    fn bracket(self: *Parser, index: u32) *Bracket {
        return &self.brackets.items[index];
    }

    fn roleOf(self: *Parser, index: u32) Role {
        return switch (self.node(index).data) {
            .text => |text| text.role,
            else => .ordinary,
        };
    }

    fn setRole(self: *Parser, index: u32, new_role: Role) void {
        self.node(index).data.text.role = new_role;
    }

    fn textBytes(self: *Parser, index: u32) []const u8 {
        const node_value = self.node(index);
        return switch (node_value.data) {
            .text => |text| if (text.role == .decoded)
                self.decodedBytes(text)
            else
                self.content.bytes[node_value.start..node_value.end],
            else => unreachable,
        };
    }

    fn htmlBytes(self: *Parser, index: u32) []const u8 {
        const node_value = self.node(index);
        return switch (node_value.data) {
            .html => |text| if (text.role == .decoded)
                self.decodedBytes(text)
            else
                self.content.bytes[node_value.start..node_value.end],
            else => unreachable,
        };
    }

    fn decodedBytes(self: *Parser, text: Text) []const u8 {
        if (text.index & static_text_tag == static_text_tag) {
            return static_bytes[text.index & 0xff ..][0..1];
        }
        return self.strings.items[text.index];
    }

    fn elementValue(self: *Parser, index: u32) Event.Element {
        return switch (self.node(index).data) {
            .emphasis => .emphasis,
            .strong => .strong,
            .strikethrough => .strikethrough,
            .code_span => .code_span,
            .html_inline => .html_inline,
            .inline_math => .inline_math,
            .display_math => .display_math,
            .link => |link| .{ .link = self.links.items[link] },
            .image => |link| .{ .image = self.links.items[link] },
            .footnote_reference => |string_index| .{ .footnote_reference = .{
                .label = self.strings.items[string_index],
            } },
            else => unreachable,
        };
    }

    fn isElement(data: Data) bool {
        return switch (data) {
            .emphasis,
            .strong,
            .strikethrough,
            .code_span,
            .html_inline,
            .inline_math,
            .display_math,
            .link,
            .image,
            .footnote_reference,
            => true,
            else => false,
        };
    }

    fn addString(self: *Parser, bytes: []const u8) Allocator.Error!u32 {
        const index: u32 = @intCast(self.strings.items.len);
        try self.strings.append(self.gpa, bytes);
        return index;
    }

    fn addLink(self: *Parser, link: Event.Link) Allocator.Error!u32 {
        const index: u32 = @intCast(self.links.items.len);
        try self.links.append(self.gpa, link);
        return index;
    }

    fn makeData(self: *Parser, input: Input, start: u32, end: u32) Allocator.Error!Data {
        return switch (input) {
            .root => .root,
            .text => .{ .text = .{ .index = 0, .role = .ordinary } },
            .decoded_text => |bytes| .{ .text = .{
                .index = if (bytes.len == 1 and bytes[0] < 0x80)
                    static_text_tag | bytes[0]
                else
                    @intCast(try self.addString(bytes)),
                .role = .decoded,
            } },
            .html => |bytes| blk: {
                const source = self.content.bytes[start..end];
                const source_backed = bytes.ptr == source.ptr and bytes.len == source.len;
                break :blk .{ .html = .{
                    .index = if (source_backed)
                        0
                    else if (bytes.len == 1 and bytes[0] < 0x80)
                        static_text_tag | bytes[0]
                    else
                        @intCast(try self.addString(bytes)),
                    .role = if (source_backed) .ordinary else .decoded,
                } };
            },
            .math => .math,
            .soft_break => .soft_break,
            .hard_break => .hard_break,
            .element => |value| switch (value) {
                .emphasis => .emphasis,
                .strong => .strong,
                .strikethrough => .strikethrough,
                .code_span => .code_span,
                .html_inline => .html_inline,
                .inline_math => .inline_math,
                .display_math => .display_math,
                .link => |link| .{ .link = try self.addLink(link) },
                .image => |link| .{ .image = try self.addLink(link) },
                .footnote_reference => |note| .{
                    .footnote_reference = try self.addString(note.label),
                },
                else => unreachable,
            },
        };
    }

    fn parse(self: *Parser, out: *ArrayList(Event)) Allocator.Error!void {
        try self.nodes.append(self.gpa, .{
            .start = 0,
            .end = 0,
            .parent = none,
            .first_child = none,
            .last_child = none,
            .previous_sibling = none,
            .next_sibling = none,
            .data = .root,
        });
        var position = self.content.start;
        while (position < self.end) {
            position = try self.parseOne(position);
        }
        try self.processEmphasis(self.content.start);
        try self.consolidateText();
        if (self.extensions.contains(.autolinks)) {
            const bytes = self.content.bytes[self.content.start..self.end];
            if (mem.findScalar(u8, bytes, '@') != null or
                mem.findScalar(u8, bytes, '&') != null)
            {
                try self.postprocessEmails();
            }
        }
        return self.flatten(out);
    }

    fn parseOne(self: *Parser, position: u32) Allocator.Error!u32 {
        const c = self.content.bytes[position];
        return switch (c) {
            '\n', '\r' => self.parseNewline(position),
            '`' => self.parseCodeSpan(position),
            '\\' => self.parseBackslash(position),
            '<' => self.parseAngle(position),
            '*', '_' => self.parseDelimiter(position),
            '~' => if (self.extensions.contains(.strikethrough))
                self.parseDelimiter(position)
            else
                self.parseText(position),
            '[' => self.parseOpenBracket(position, false),
            '!' => if (position + 1 < self.end and self.content.bytes[position + 1] == '[' and
                !(self.extensions.contains(.footnotes) and position + 2 < self.end and
                    self.content.bytes[position + 2] == '^'))
                self.parseOpenBracket(position, true)
            else
                self.parseText(position),
            ']' => self.parseCloseBracket(position),
            '$' => if (self.extensions.contains(.math))
                self.parseMath(position)
            else
                self.parseText(position),
            ':', 'w' => if (self.extensions.contains(.autolinks))
                self.parseExtendedAutolink(position)
            else
                self.parseText(position),
            '&' => self.parseEntity(position),
            0 => self.parseNul(position),
            else => self.parseText(position),
        };
    }

    fn parseText(self: *Parser, start: u32) Allocator.Error!u32 {
        var end = start + 1;
        while (end < self.end) {
            const c = self.content.bytes[end];
            if (!self.isSpecial(c)) {
                end += 1;
                continue;
            }
            if (c == 'w' and
                !mem.startsWith(u8, self.content.bytes[end..self.end], "www."))
            {
                end += 1;
                continue;
            }
            if (c == ':' and
                (end + 2 >= self.end or self.content.bytes[end + 1] != '/' or
                    self.content.bytes[end + 2] != '/'))
            {
                end += 1;
                continue;
            }
            break;
        }
        const raw = self.content.bytes[start..end];
        if (self.node(0).last_child != none) {
            const previous = self.node(0).last_child;
            if (self.roleOf(previous) == .ordinary and
                self.node(previous).data == .text and self.node(previous).end == start)
            {
                self.node(previous).end = end;
                return end;
            }
        }
        _ = try self.append(.{ .text = raw }, start, end, 0);
        return end;
    }

    fn parseEntity(self: *Parser, start: u32) Allocator.Error!u32 {
        const input = self.content.bytes;
        const numeric = start + 1 < self.end and input[start + 1] == '#';
        const limit: u32 = if (numeric) 10 else 34;
        var end = start + 1;
        if (numeric) {
            end += 1;
            const base: u8 = if (end < self.end and (input[end] == 'x' or input[end] == 'X')) blk: {
                end += 1;
                break :blk 16;
            } else 10;
            while (end < self.end and end - start < limit) {
                _ = std.fmt.charToDigit(input[end], base) catch break;
                end += 1;
            }
        } else {
            while (end < self.end and end - start < limit and
                ascii.isAlphanumeric(input[end])) end += 1;
        }
        if (end < self.end and input[end] == ';') {
            const raw = input[start .. end + 1];
            const decoded = try link_scan.decode(self.arena, raw);
            if (!mem.eql(u8, raw, decoded)) {
                _ = try self.append(.{ .decoded_text = decoded }, start, end + 1, 0);
                return end + 1;
            }
        }
        return self.parseText(start);
    }

    fn parseNul(self: *Parser, start: u32) Allocator.Error!u32 {
        _ = try self.append(
            .{ .decoded_text = unicode.replacement_character_utf8[0..] },
            start,
            start + 1,
            0,
        );
        return start + 1;
    }

    fn isSpecial(self: *Parser, c: u8) bool {
        return switch (c) {
            '\n', '\r', '`', '\\', '<', '*', '_', '[', ']', '!' => true,
            '~' => self.extensions.contains(.strikethrough),
            ':', 'w' => self.extensions.contains(.autolinks),
            '$' => self.extensions.contains(.math),
            '&', 0 => true,
            else => false,
        };
    }

    fn parseMath(self: *Parser, start: u32) Allocator.Error!u32 {
        const input = self.content.bytes;
        const run = runLength(input, start, self.end, '$');
        if (run >= 3) {
            _ = try self.append(.{ .text = input[start .. start + run] }, start, start + run, 0);
            return start + run;
        }
        if (run == 2) {
            if (self.mathClose(start + 2, 2)) |close| {
                const element = try self.append(.{ .element = .display_math }, start, close + 2, 0);
                _ = try self.append(.math, start + 2, close, element);
                return close + 2;
            }
            _ = try self.append(.{ .text = input[start .. start + 2] }, start, start + 2, 0);
            return start + 2;
        }
        if (start + 1 >= self.end or isAsciiWhitespace(input[start + 1])) {
            _ = try self.append(.{ .text = input[start .. start + 1] }, start, start + 1, 0);
            return start + 1;
        }
        const close = self.mathClose(start + 1, 1) orelse {
            _ = try self.append(.{ .text = input[start .. start + 1] }, start, start + 1, 0);
            return start + 1;
        };
        const element = try self.append(.{ .element = .inline_math }, start, close + 1, 0);
        _ = try self.append(.math, start + 1, close, element);
        return close + 1;
    }

    /// Return the start of the closing delimiter, or null when the opener must
    /// stay literal. Braces and TeX comments hide dollars from the scan.
    fn mathClose(self: *Parser, start: u32, delimiter_len: u32) ?u32 {
        const input = self.content.bytes;
        var i = start;
        var braces: u64 = 0;
        while (i < self.end) {
            const c = input[i];
            if (c == '\\') {
                var run: u32 = 0;
                while (i + run < self.end and input[i + run] == '\\') run += 1;
                i += run;
                if (run % 2 == 1 and i < self.end) i += 1;
                continue;
            }
            if (c == '%') {
                i += 1;
                while (i < self.end and input[i] != '\n' and input[i] != '\r') i += 1;
                continue;
            }
            if (c == '{') {
                braces += 1;
                i += 1;
                continue;
            }
            if (c == '}') {
                if (braces > 0) braces -= 1;
                i += 1;
                continue;
            }
            if (c == '$' and braces == 0) {
                if (delimiter_len == 1) {
                    if (isAsciiWhitespace(input[i - 1])) return null;
                    if (i + 1 < self.end and ascii.isDigit(input[i + 1])) return null;
                    return i;
                }
                if (i + 1 < self.end and input[i + 1] == '$') return i;
            }
            i += 1;
        }
        return null;
    }

    fn parseNewline(self: *Parser, start: u32) Allocator.Error!u32 {
        var spaces: u32 = 0;
        var trailing: u32 = 0;
        if (self.node(0).last_child != none) {
            const last = self.node(0).last_child;
            if (self.node(last).data == .text and
                (self.roleOf(last) == .ordinary or self.roleOf(last) == .decoded))
            {
                const raw = self.content.bytes[self.node(last).start..self.node(last).end];
                while (trailing < raw.len and
                    (raw[raw.len - trailing - 1] == ' ' or raw[raw.len - trailing - 1] == '\t'))
                {
                    trailing += 1;
                }
                if (raw.len != 0 and raw[raw.len - 1] == ' ') {
                    while (spaces < raw.len and raw[raw.len - spaces - 1] == ' ') spaces += 1;
                }
                if (trailing != 0) self.trimTextEnd(last, trailing);
            }
        }
        _ = try self.append(
            if (spaces >= 2) .hard_break else .soft_break,
            start - trailing,
            start + 1,
            0,
        );
        var end = start + 1;
        while (end < self.end and
            (self.content.bytes[end] == ' ' or self.content.bytes[end] == '\t'))
        {
            end += 1;
        }
        return end;
    }

    fn parseBackslash(self: *Parser, start: u32) Allocator.Error!u32 {
        if (start + 1 < self.end) {
            const next = self.content.bytes[start + 1];
            if (next == '\n' or next == '\r') {
                _ = try self.append(.hard_break, start, start + 2, 0);
                return start + 2;
            }
            if (link_scan.isEscapable(next)) {
                _ = try self.append(
                    .{ .decoded_text = self.content.bytes[start + 1 .. start + 2] },
                    start,
                    start + 2,
                    0,
                );
                return start + 2;
            }
        }
        _ = try self.append(.{ .text = "\\" }, start, start + 1, 0);
        return start + 1;
    }

    fn parseCodeSpan(self: *Parser, start: u32) Allocator.Error!u32 {
        const run = runLength(self.content.bytes, start, self.end, '`');
        const content_start = start + run;
        const close = try self.findBacktickClose(content_start, run);
        if (close == none) {
            _ = try self.append(
                .{ .text = self.content.bytes[start..content_start] },
                start,
                content_start,
                0,
            );
            return content_start;
        }
        const inner_end = close - run;
        const code = try self.append(.{ .element = .code_span }, start, close, 0);
        const normalized = try self.normalizeCode(content_start, inner_end);
        if (normalized.len != 0) {
            _ = try self.append(.{ .decoded_text = normalized }, content_start, inner_end, code);
        }
        return close;
    }

    fn findBacktickClose(self: *Parser, start: u32, run: u32) Allocator.Error!u32 {
        // The first miss records the last run of each length. After that,
        // every search either fails here or consumes the span it scans.
        if (self.backticks_scanned) {
            const last = self.failed_backticks.get(run) orelse return none;
            if (last <= start) return none;
        }
        var i = start;
        while (i < self.end) {
            if (self.content.bytes[i] != '`') {
                i += 1;
                continue;
            }
            const length = runLength(self.content.bytes, i, self.end, '`');
            if (length == run) return i + run;
            if (!self.backticks_scanned) try self.failed_backticks.put(self.gpa, length, i);
            i += length;
        }
        self.backticks_scanned = true;
        return none;
    }

    fn normalizeCode(self: *Parser, start: u32, end: u32) Allocator.Error![]const u8 {
        var out: ArrayList(u8) = .empty;
        for (self.content.bytes[start..end]) |c| {
            try out.append(self.arena, if (c == '\n' or c == '\r') ' ' else c);
        }
        var all_space = true;
        for (out.items) |c| if (c != ' ') {
            all_space = false;
            break;
        };
        const normalized = if (!all_space and out.items.len >= 2 and
            out.items[0] == ' ' and out.items[out.items.len - 1] == ' ')
            out.items[1 .. out.items.len - 1]
        else
            out.items;
        return link_scan.replaceNul(self.arena, normalized);
    }

    fn parseAngle(self: *Parser, start: u32) Allocator.Error!u32 {
        if (try self.parseAngleAutolink(start)) |end| return end;
        if (self.skipHtml(start)) {
            _ = try self.append(.{ .text = "<" }, start, start + 1, 0);
            return start + 1;
        }
        const input = self.content.bytes[0..self.end];
        if (html_scan.inlineTag(input, start)) |end| {
            const tag_end: u32 = @intCast(end);
            const element = try self.append(.{ .element = .html_inline }, start, tag_end, 0);
            const raw = try link_scan.replaceNul(self.arena, input[start..end]);
            _ = try self.append(.{ .html = raw }, start, tag_end, element);
            return tag_end;
        }
        self.rememberHtmlFailure(start);
        _ = try self.append(.{ .text = "<" }, start, start + 1, 0);
        return start + 1;
    }

    fn parseAngleAutolink(self: *Parser, start: u32) Allocator.Error!?u32 {
        const input = self.content.bytes;
        var end = start + 1;
        while (end < self.end) : (end += 1) {
            const c = input[end];
            if (c == '>') break;
            if ((c != 0 and c <= 0x20) or c == 0x7f or c == '<') return null;
        }
        if (end >= self.end or input[end] != '>') return null;
        const raw = input[start + 1 .. end];
        const kind = angleAutolinkKind(raw) orelse return null;
        const destination = switch (kind) {
            .uri => try link_scan.decodeEntities(self.arena, raw),
            .email => try self.prefixed("mailto:", raw, false),
        };
        const link = try self.append(.{ .element = .{ .link = .{
            .destination = destination,
            .title = null,
        } } }, start, end + 1, 0);
        const label = try link_scan.decodeEntities(self.arena, raw);
        _ = try self.append(.{ .decoded_text = label }, start + 1, end, link);
        return end + 1;
    }

    fn skipHtml(self: *Parser, start: u32) bool {
        const input = self.content.bytes;
        if (mem.startsWith(u8, input[start..], "<!--")) return self.html_skip.contains(.comment);
        if (mem.startsWith(u8, input[start..], "<![CDATA[")) return self.html_skip.contains(.cdata);
        if (mem.startsWith(u8, input[start..], "<?")) {
            return self.html_skip.contains(.processing_instruction);
        }
        if (start + 2 < self.end and input[start + 1] == '!' and
            ascii.isAlphabetic(input[start + 2]))
        {
            return self.html_skip.contains(.declaration);
        }
        return false;
    }

    fn rememberHtmlFailure(self: *Parser, start: u32) void {
        const input = self.content.bytes;
        if (mem.startsWith(u8, input[start..], "<!--")) {
            self.html_skip.insert(.comment);
        } else if (mem.startsWith(u8, input[start..], "<![CDATA[")) {
            self.html_skip.insert(.cdata);
        } else if (mem.startsWith(u8, input[start..], "<?")) {
            self.html_skip.insert(.processing_instruction);
        } else if (start + 2 < self.end and input[start + 1] == '!' and
            ascii.isAlphabetic(input[start + 2]))
        {
            self.html_skip.insert(.declaration);
        }
    }

    fn parseDelimiter(self: *Parser, start: u32) Allocator.Error!u32 {
        const character = self.content.bytes[start];
        const run = runLength(self.content.bytes, start, self.end, character);
        const flank = self.flanking(start, run, character);
        const text = self.content.bytes[start .. start + run];
        const delimiter_node = try self.append(.{ .text = text }, start, start + run, 0);
        const eligible = character != '~' or run <= 2;
        if (eligible and (flank.can_open or flank.can_close)) {
            self.setRole(delimiter_node, .delimiter);
            try self.pushDelimiter(character, run, flank, delimiter_node, start + run);
        }
        return start + run;
    }

    const Flanking = struct { can_open: bool, can_close: bool };

    fn flanking(self: *Parser, start: u32, run: u32, character: u8) Flanking {
        const before = self.characterBefore(start);
        const after = self.characterAfter(start + run);
        const left = !after.whitespace and
            (!after.punctuation or before.whitespace or before.punctuation);
        const right = !before.whitespace and
            (!before.punctuation or after.whitespace or after.punctuation);
        if (character == '_') {
            return .{
                .can_open = left and (!right or before.punctuation),
                .can_close = right and (!left or after.punctuation),
            };
        }
        return .{ .can_open = left, .can_close = right };
    }

    const CharacterClass = struct { whitespace: bool, punctuation: bool };

    fn characterBefore(self: *Parser, start: u32) CharacterClass {
        if (start == self.content.start) return .{ .whitespace = true, .punctuation = false };
        var at = start - 1;
        while (at > self.content.start and (self.content.bytes[at] >> 6) == 2) at -= 1;
        return classify(self.content.bytes[at..start]);
    }

    fn characterAfter(self: *Parser, start: u32) CharacterClass {
        if (start >= self.end) return .{ .whitespace = true, .punctuation = false };
        return classify(self.content.bytes[start..self.end]);
    }

    fn pushDelimiter(
        self: *Parser,
        character: u8,
        run: u32,
        flank: Flanking,
        node_index: u32,
        position: u32,
    ) Allocator.Error!void {
        const index: u32 = @intCast(self.delimiters.items.len);
        try self.delimiters.append(self.gpa, .{
            .character = character,
            .run_length = run,
            .can_open = flank.can_open,
            .can_close = flank.can_close,
            .node = node_index,
            .position = position,
            .previous = self.last_delimiter,
            .next = none,
        });
        if (self.last_delimiter != none) self.delimiter(self.last_delimiter).next = index;
        self.last_delimiter = index;
    }

    fn processEmphasis(self: *Parser, stack_bottom: u32) Allocator.Error!void {
        var closer = self.firstDelimiterAfter(stack_bottom);
        if (closer == none) return;
        var openers_bottom: [3][3][2]u32 = undefined;
        for (&openers_bottom) |*by_length| {
            for (by_length) |*by_character| by_character.* = @splat(stack_bottom);
        }
        while (closer != none) {
            const current = self.delimiter(closer).*;
            if (!current.can_close or !isEmphasisCharacter(current.character)) {
                closer = current.next;
                continue;
            }
            const opener = self.findOpener(closer, stack_bottom, &openers_bottom);
            if (opener == none) {
                const can_open: u1 = @intFromBool(current.can_open);
                const slot = emphasisSlot(current.character);
                const bottom = &openers_bottom[current.run_length % 3][slot][can_open];
                bottom.* = current.position;
                const next = current.next;
                if (!current.can_open) self.removeDelimiter(closer);
                closer = next;
                continue;
            }
            closer = try self.insertEmphasis(opener, closer);
        }
        while (self.last_delimiter != none and
            self.delimiter(self.last_delimiter).position >= stack_bottom)
        {
            self.removeDelimiter(self.last_delimiter);
        }
    }

    fn firstDelimiterAfter(self: *Parser, stack_bottom: u32) u32 {
        if (self.last_delimiter == none) return none;
        var index = self.last_delimiter;
        var first: u32 = none;
        while (index != none) : (index = self.delimiter(index).previous) {
            if (self.delimiter(index).position < stack_bottom) break;
            first = index;
        }
        return first;
    }

    fn findOpener(
        self: *Parser,
        closer: u32,
        stack_bottom: u32,
        openers_bottom: *const [3][3][2]u32,
    ) u32 {
        const close = self.delimiter(closer).*;
        const can_open: u1 = @intFromBool(close.can_open);
        const slot = emphasisSlot(close.character);
        const bottom = openers_bottom[close.run_length % 3][slot][can_open];
        var opener = close.previous;
        while (opener != none) : (opener = self.delimiter(opener).previous) {
            const candidate = self.delimiter(opener).*;
            if (candidate.position < stack_bottom or candidate.position < bottom) {
                return none;
            }
            if (!candidate.can_open or candidate.character != close.character) continue;
            if (close.character == '~') {
                if (candidate.run_length == close.run_length) return opener;
                continue;
            }
            if (!(close.can_open or candidate.can_close) or close.run_length % 3 == 0 or
                (candidate.run_length + close.run_length) % 3 != 0) return opener;
        }
        return none;
    }

    fn insertEmphasis(self: *Parser, opener: u32, closer: u32) Allocator.Error!u32 {
        const open = self.delimiter(opener).*;
        const close = self.delimiter(closer).*;
        const use: u32 = if (open.character == '~')
            open.run_length
        else if (self.node(open.node).end - self.node(open.node).start >= 2 and
            self.node(close.node).end - self.node(close.node).start >= 2)
            2
        else
            1;
        const element: Event.Element = switch (open.character) {
            '~' => .strikethrough,
            else => if (use == 2) .strong else .emphasis,
        };
        _ = try self.wrap(open.node, close.node, element, use);
        self.removeDelimitersBetween(opener, closer);
        const opener_empty = self.consumeOpener(open.node, use);
        const closer_empty = self.consumeCloser(close.node, use);
        if (opener_empty) self.removeDelimiter(opener);
        if (closer_empty) {
            const next = close.next;
            self.removeDelimiter(closer);
            return next;
        }
        return closer;
    }

    fn wrap(
        self: *Parser,
        opener: u32,
        closer: u32,
        element: Event.Element,
        use: u32,
    ) Allocator.Error!u32 {
        const start = self.node(opener).end - use;
        const end = self.node(closer).start + use;
        const first = self.node(opener).next_sibling;
        const wrapper = try self.insertAfter(opener, .{ .element = element }, start, end);
        var child = first;
        while (child != closer) {
            const next = self.node(child).next_sibling;
            self.unlink(child);
            self.appendChild(wrapper, child);
            child = next;
        }
        return wrapper;
    }

    fn removeDelimitersBetween(self: *Parser, opener: u32, closer: u32) void {
        var index = self.delimiter(opener).next;
        while (index != closer) {
            const next = self.delimiter(index).next;
            self.removeDelimiter(index);
            index = next;
        }
    }

    fn consumeOpener(self: *Parser, index: u32, count: u32) bool {
        self.trimTextEnd(index, count);
        return self.node(index).start == self.node(index).end;
    }

    fn consumeCloser(self: *Parser, index: u32, count: u32) bool {
        self.trimTextStart(index, count);
        return self.node(index).start == self.node(index).end;
    }

    fn removeDelimiter(self: *Parser, index: u32) void {
        const removed = self.delimiter(index).*;
        if (removed.previous == none) {
            // Nothing before this delimiter.
        } else {
            self.delimiter(removed.previous).next = removed.next;
        }
        if (removed.next == none) {
            self.last_delimiter = removed.previous;
        } else {
            self.delimiter(removed.next).previous = removed.previous;
        }
    }

    fn parseOpenBracket(self: *Parser, start: u32, image: bool) Allocator.Error!u32 {
        const length: u32 = if (image) 2 else 1;
        const bracket_node = try self.append(
            .{ .text = self.content.bytes[start .. start + length] },
            start,
            start + length,
            0,
        );
        self.setRole(bracket_node, .bracket);
        if (self.last_bracket != none) self.bracket(self.last_bracket).bracket_after = true;
        const inherited_link = self.last_bracket != none and
            self.bracket(self.last_bracket).in_link;
        const inherited_image = self.last_bracket != none and
            self.bracket(self.last_bracket).in_image;
        const index: u32 = @intCast(self.brackets.items.len);
        try self.brackets.append(self.gpa, .{
            .node = bracket_node,
            .position = start + length,
            .previous = self.last_bracket,
            .image = image,
            .active = true,
            .bracket_after = false,
            .in_link = inherited_link or !image,
            .in_image = inherited_image or image,
        });
        if (!image) self.no_link_openers = false;
        self.last_bracket = index;
        return start + length;
    }

    fn parseCloseBracket(self: *Parser, start: u32) Allocator.Error!u32 {
        if (self.last_bracket == none) {
            _ = try self.append(.{ .text = "]" }, start, start + 1, 0);
            return start + 1;
        }
        const opener = self.last_bracket;
        if (!self.bracket(opener).image and self.no_link_openers) {
            self.popBracket();
            _ = try self.append(.{ .text = "]" }, start, start + 1, 0);
            return start + 1;
        }
        if (!self.bracket(opener).active) {
            self.popBracket();
            _ = try self.append(.{ .text = "]" }, start, start + 1, 0);
            return start + 1;
        }
        const suffix = try self.parseLinkSuffix(opener, start);
        if (suffix) |matched| {
            try self.finishLink(opener, start, matched);
            return matched.end;
        }
        if (self.extensions.contains(.footnotes)) {
            if (try self.footnoteReference(opener, start)) |end| return end;
        }
        self.popBracket();
        _ = try self.append(.{ .text = "]" }, start, start + 1, 0);
        return start + 1;
    }

    const LinkSuffix = struct {
        destination: []const u8,
        title: ?[]const u8,
        end: u32,
    };

    fn footnoteReference(self: *Parser, opener: u32, close: u32) Allocator.Error!?u32 {
        const open_bracket = self.bracket(opener).*;
        if (open_bracket.image) return null;
        const input = self.content.bytes;
        if (open_bracket.position >= close or input[open_bracket.position] != '^') return null;
        const raw_label = input[open_bracket.position + 1 .. close];
        if (!link_scan.footnoteLabelValid(raw_label)) return null;
        if (self.footnotes.count() == 0) return null;
        const normalized = try link_scan.normalizeLabel(self.scratch, raw_label);
        const label = self.footnotes.get(normalized) orelse return null;
        self.discardDelimitersAfter(open_bracket.position);
        var child = self.node(open_bracket.node).next_sibling;
        while (child != none) {
            const next = self.node(child).next_sibling;
            self.unlink(child);
            child = next;
        }
        self.node(open_bracket.node).data = .{ .footnote_reference = try self.addString(label) };
        self.node(open_bracket.node).end = close + 1;
        self.popBracket();
        return close + 1;
    }

    fn discardDelimitersAfter(self: *Parser, stack_bottom: u32) void {
        while (self.last_delimiter != none and
            self.delimiter(self.last_delimiter).position >= stack_bottom)
        {
            self.removeDelimiter(self.last_delimiter);
        }
    }

    fn parseLinkSuffix(self: *Parser, opener: u32, close: u32) Allocator.Error!?LinkSuffix {
        const after = close + 1;
        if (after < self.end and self.content.bytes[after] == '(') {
            if (try self.parseInlineDestination(after)) |suffix| return suffix;
        }
        var label_end = after;
        var raw_label: ?[]const u8 = null;
        if (after + 1 < self.end and self.content.bytes[after] == '[' and
            self.content.bytes[after + 1] == ']')
        {
            raw_label = "";
            label_end = after + 2;
        } else if (link_scan.label(self.content.bytes[0..self.end], after)) |label| {
            label_end = @intCast(label.end);
            raw_label = label.raw;
        }
        const shortcut = raw_label == null;
        if ((raw_label == null or raw_label.?.len == 0) and !self.bracket(opener).bracket_after) {
            raw_label = self.content.bytes[self.bracket(opener).position..close];
            if (shortcut) label_end = after;
        }
        const raw = raw_label orelse return null;
        const reference = try self.lookupReference(raw) orelse return null;
        return .{
            .destination = reference.destination,
            .title = reference.title,
            .end = label_end,
        };
    }

    fn parseInlineDestination(self: *Parser, open: u32) Allocator.Error!?LinkSuffix {
        const input = self.content.bytes[0..self.end];
        var i = skipInlineWhitespace(input, open + 1);
        var destination_raw: []const u8 = "";
        if (i < self.end and input[i] == ')') {
            return .{ .destination = "", .title = null, .end = @intCast(i + 1) };
        }
        const destination = link_scan.destination(input, i) orelse return null;
        destination_raw = destination.raw;
        i = destination.end;
        const before_title = i;
        const after_space = skipInlineWhitespace(input, i);
        var title_raw: ?[]const u8 = null;
        if (after_space != i) {
            if (link_scan.title(input, after_space)) |title| {
                title_raw = title.raw;
                i = title.end;
            }
        }
        if (title_raw == null) i = before_title;
        i = skipInlineWhitespace(input, i);
        if (i >= self.end or input[i] != ')') return null;
        return .{
            .destination = try link_scan.decode(self.arena, destination_raw),
            .title = if (title_raw) |raw| try link_scan.decode(self.arena, raw) else null,
            .end = @intCast(i + 1),
        };
    }

    fn lookupReference(self: *Parser, raw: []const u8) Allocator.Error!?block.Reference {
        if (!labelWithinLimit(raw)) return null;
        const normalized = try link_scan.normalizeLabel(self.scratch, raw);
        const reference = self.references.get(normalized) orelse return null;
        const size = reference.destination.len + if (reference.title) |title| title.len else 0;
        if (self.expanded.* + size > self.expansion_limit) return null;
        self.expanded.* += size;
        return reference;
    }

    fn finishLink(self: *Parser, opener: u32, close: u32, suffix: LinkSuffix) Allocator.Error!void {
        const open_bracket = self.bracket(opener).*;
        const element: Event.Element = if (open_bracket.image)
            .{ .image = .{ .destination = suffix.destination, .title = suffix.title } }
        else
            .{ .link = .{ .destination = suffix.destination, .title = suffix.title } };
        const link = try self.insertBefore(
            open_bracket.node,
            .{ .element = element },
            self.node(open_bracket.node).start,
            suffix.end,
        );
        var child = self.node(open_bracket.node).next_sibling;
        while (child != none) {
            const next = self.node(child).next_sibling;
            self.unlink(child);
            self.appendChild(link, child);
            child = next;
        }
        self.unlink(open_bracket.node);
        try self.processEmphasis(open_bracket.position);
        self.popBracket();
        if (!open_bracket.image) self.no_link_openers = true;
        _ = close;
    }

    fn popBracket(self: *Parser) void {
        self.last_bracket = self.bracket(self.last_bracket).previous;
    }

    fn parseExtendedAutolink(self: *Parser, start: u32) Allocator.Error!u32 {
        if (self.last_bracket != none) return self.parseText(start);
        if (self.content.bytes[start] == 'w') {
            if (try self.parseWww(start)) |end| return end;
        } else if (try self.parseUrl(start)) |end| {
            return end;
        }
        return self.parseText(start);
    }

    fn parseWww(self: *Parser, start: u32) Allocator.Error!?u32 {
        if (!self.autolinkBoundary(start) or
            !mem.startsWith(u8, self.content.bytes[start..self.end], "www.")) return null;
        const domain = checkDomain(self.content.bytes, start, self.end, false);
        if (domain == 0) return null;
        return self.finishExtended(start, start, start + domain, .www);
    }

    fn parseUrl(self: *Parser, start: u32) Allocator.Error!?u32 {
        const input = self.content.bytes;
        if (start + 2 >= self.end or input[start + 1] != '/' or input[start + 2] != '/') {
            return null;
        }
        var scheme_start = start;
        while (scheme_start > self.content.start and
            ascii.isAlphabetic(input[scheme_start - 1])) scheme_start -= 1;
        const scheme = input[scheme_start..start];
        if (scheme_start > self.content.start and input[scheme_start - 1] == '<') return null;
        if (!ascii.eqlIgnoreCase(scheme, "http") and
            !ascii.eqlIgnoreCase(scheme, "https") and
            !ascii.eqlIgnoreCase(scheme, "ftp")) return null;
        const domain = checkDomain(input, start + 3, self.end, true);
        if (domain == 0) return null;
        return self.finishExtended(scheme_start, start + 3, start + 3 + domain, .url);
    }

    const ExtendedKind = enum { www, url, email, mailto, xmpp };

    fn finishExtended(
        self: *Parser,
        start: u32,
        domain_start: u32,
        domain_end: u32,
        kind: ExtendedKind,
    ) Allocator.Error!?u32 {
        if (domain_end > self.end or domain_end <= start) return null;
        var end = domain_end;
        while (end < self.end and !isAsciiWhitespace(self.content.bytes[end]) and
            self.content.bytes[end] != '<') end += 1;
        end = autolinkDelim(self.content.bytes, start, end);
        if (end <= start or (kind == .url and end <= domain_start)) return null;
        if (kind != .www and self.node(0).last_child != none) {
            const previous = self.node(0).last_child;
            if (self.node(previous).data == .text and self.node(previous).end >= start) {
                self.trimTextEnd(previous, self.node(previous).end - start);
            }
        }
        const raw = self.content.bytes[start..end];
        const destination = switch (kind) {
            .www => try self.prefixed("http://", raw, false),
            .email => try self.prefixed("mailto:", raw, false),
            .url, .mailto, .xmpp => try link_scan.decodeEntities(self.arena, raw),
        };
        const link = try self.append(.{ .element = .{ .link = .{
            .destination = destination,
            .title = null,
        } } }, start, end, 0);
        const label = try link_scan.decodeEntities(self.arena, raw);
        _ = try self.append(.{ .decoded_text = label }, start, end, link);
        return end;
    }

    fn autolinkBoundary(self: *Parser, start: u32) bool {
        if (start == self.content.start) return true;
        const previous = self.content.bytes[start - 1];
        return isAsciiWhitespace(previous) or previous == '*' or previous == '_' or
            previous == '~' or previous == '(';
    }

    fn prefixed(
        self: *Parser,
        prefix: []const u8,
        raw: []const u8,
        escapes: bool,
    ) Allocator.Error![]const u8 {
        const decoded = if (escapes)
            try link_scan.decode(self.arena, raw)
        else
            try link_scan.decodeEntities(self.arena, raw);
        return self.arena.print("{s}{s}", .{ prefix, decoded });
    }

    fn trimTextEnd(self: *Parser, index: u32, count: u32) void {
        const text_node = self.node(index);
        if (text_node.data.text.role == .decoded and
            text_node.data.text.index & static_text_tag != static_text_tag)
        {
            const bytes = self.textBytes(index);
            self.strings.items[text_node.data.text.index] = bytes[0 .. bytes.len - count];
        }
        text_node.end -= count;
        if (text_node.start == text_node.end) self.unlink(index);
    }

    fn trimTextStart(self: *Parser, index: u32, count: u32) void {
        const text_node = self.node(index);
        if (text_node.data.text.role == .decoded and
            text_node.data.text.index & static_text_tag != static_text_tag)
        {
            const bytes = self.textBytes(index);
            self.strings.items[text_node.data.text.index] = bytes[count..];
        }
        text_node.start += count;
        if (text_node.start == text_node.end) self.unlink(index);
    }

    fn append(self: *Parser, data: Input, start: u32, end: u32, parent: u32) Allocator.Error!u32 {
        const index = try self.insert(parent, data, start, end);
        return index;
    }

    fn insert(self: *Parser, parent: u32, data: Input, start: u32, end: u32) Allocator.Error!u32 {
        const index: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.gpa, .{
            .start = start,
            .end = end,
            .parent = parent,
            .first_child = none,
            .last_child = none,
            .previous_sibling = self.node(parent).last_child,
            .next_sibling = none,
            .data = try self.makeData(data, start, end),
        });
        self.appendChild(parent, index);
        return index;
    }

    fn insertAfter(
        self: *Parser,
        sibling: u32,
        data: Input,
        start: u32,
        end: u32,
    ) Allocator.Error!u32 {
        const parent = self.node(sibling).parent;
        const index = try self.newNode(parent, data, start, end);
        const next = self.node(sibling).next_sibling;
        self.node(index).previous_sibling = sibling;
        self.node(index).next_sibling = next;
        self.node(sibling).next_sibling = index;
        if (next == none) {
            self.node(parent).last_child = index;
        } else {
            self.node(next).previous_sibling = index;
        }
        return index;
    }

    fn insertBefore(
        self: *Parser,
        sibling: u32,
        data: Input,
        start: u32,
        end: u32,
    ) Allocator.Error!u32 {
        const parent = self.node(sibling).parent;
        const index = try self.newNode(parent, data, start, end);
        const previous = self.node(sibling).previous_sibling;
        self.node(index).previous_sibling = previous;
        self.node(index).next_sibling = sibling;
        self.node(sibling).previous_sibling = index;
        if (previous == none) {
            self.node(parent).first_child = index;
        } else {
            self.node(previous).next_sibling = index;
        }
        return index;
    }

    fn newNode(self: *Parser, parent: u32, data: Input, start: u32, end: u32) Allocator.Error!u32 {
        const index: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.gpa, .{
            .start = start,
            .end = end,
            .parent = parent,
            .first_child = none,
            .last_child = none,
            .previous_sibling = none,
            .next_sibling = none,
            .data = try self.makeData(data, start, end),
        });
        return index;
    }

    fn appendChild(self: *Parser, parent: u32, child: u32) void {
        const previous = self.node(parent).last_child;
        self.node(child).parent = parent;
        self.node(child).previous_sibling = previous;
        self.node(child).next_sibling = none;
        if (previous == none) {
            self.node(parent).first_child = child;
        } else {
            self.node(previous).next_sibling = child;
        }
        self.node(parent).last_child = child;
    }

    fn unlink(self: *Parser, index: u32) void {
        const removed_node = self.node(index).*;
        if (removed_node.previous_sibling == none) {
            self.node(removed_node.parent).first_child = removed_node.next_sibling;
        } else {
            self.node(removed_node.previous_sibling).next_sibling = removed_node.next_sibling;
        }
        if (removed_node.next_sibling == none) {
            self.node(removed_node.parent).last_child = removed_node.previous_sibling;
        } else {
            self.node(removed_node.next_sibling).previous_sibling = removed_node.previous_sibling;
        }
    }

    fn consolidateText(self: *Parser) Allocator.Error!void {
        var index = self.node(0).first_child;
        while (index != none) {
            if (self.node(index).data == .text and try self.mergeNextText(index)) continue;
            if (self.node(index).first_child != none) {
                index = self.node(index).first_child;
            } else {
                index = self.nextAfter(index);
            }
        }
    }

    fn mergeNextText(self: *Parser, index: u32) Allocator.Error!bool {
        const next = self.node(index).next_sibling;
        if (next == none or self.node(next).data != .text) return false;
        if (self.node(index).end != self.node(next).start) return false;
        if (self.roleOf(index) == .decoded or self.roleOf(next) == .decoded) return false;
        self.setRole(index, .ordinary);
        self.node(index).end = self.node(next).end;
        self.node(index).next_sibling = self.node(next).next_sibling;
        if (self.node(next).next_sibling == none) {
            self.node(self.node(index).parent).last_child = index;
        } else {
            self.node(self.node(next).next_sibling).previous_sibling = index;
        }
        return true;
    }

    fn postprocessEmails(self: *Parser) Allocator.Error!void {
        var index = self.node(0).first_child;
        while (index != none) {
            if (isElement(self.node(index).data) and
                (self.elementValue(index) == .link or
                    self.elementValue(index) == .code_span or
                    self.elementValue(index) == .html_inline))
            {
                index = self.nextAfter(index);
                continue;
            }
            if (self.node(index).data == .text) {
                var last = index;
                while (self.node(last).next_sibling != none and
                    self.node(self.node(last).next_sibling).data == .text and
                    self.node(last).end == self.node(self.node(last).next_sibling).start)
                {
                    last = self.node(last).next_sibling;
                }
                index = try self.processEmailRun(index, last);
                continue;
            }
            if (self.node(index).first_child != none) {
                index = self.node(index).first_child;
            } else {
                index = self.nextAfter(index);
            }
        }
    }

    fn processEmailRun(self: *Parser, first: u32, last: u32) Allocator.Error!u32 {
        const after = self.nextAfter(last);
        if (first == last and self.roleOf(first) == .ordinary) {
            const bytes = self.textBytes(first);
            if (mem.findScalar(u8, bytes, '@') == null) return after;
            return self.processPlainEmailRun(first, last, bytes, after);
        }
        var text: ArrayList(u8) = .empty;
        defer text.deinit(self.gpa);
        var boundaries: ArrayList(u32) = .empty;
        defer boundaries.deinit(self.gpa);
        try boundaries.append(self.gpa, self.node(first).start);
        var decoded = false;
        var index = first;
        while (true) {
            const bytes = self.textBytes(index);
            const start = self.node(index).start;
            const end = self.node(index).end;
            const is_decoded = self.roleOf(index) == .decoded;
            if (is_decoded) decoded = true;
            try text.appendSlice(self.gpa, bytes);
            var k: usize = 1;
            while (k <= bytes.len) : (k += 1) {
                const offset = if (!is_decoded)
                    start + @as(u32, @intCast(k))
                else if (k == bytes.len)
                    end
                else
                    start + @as(u32, @intCast(
                        (@as(u64, @intCast(k)) * (end - start)) / bytes.len,
                    ));
                try boundaries.append(self.gpa, offset);
            }
            if (index == last) break;
            index = self.node(index).next_sibling;
        }
        if (!decoded) return self.processPlainEmailRun(first, last, text.items, after);
        var cursor: usize = 0;
        var matched_any = false;
        while (findEmail(text.items[cursor..])) |relative| {
            const match_start = cursor + relative.start;
            const match_end = cursor + relative.end;
            if (match_start != cursor) {
                const bytes = try self.arena.dupe(u8, text.items[cursor..match_start]);
                _ = try self.insertBefore(
                    first,
                    .{ .decoded_text = bytes },
                    boundaries.items[cursor],
                    boundaries.items[match_start],
                );
            }
            const label = text.items[match_start..match_end];
            const destination = if (relative.kind == .email)
                try self.arena.print("mailto:{s}", .{label})
            else
                try self.arena.dupe(u8, label);
            const start = boundaries.items[match_start];
            const end = boundaries.items[match_end];
            const link = try self.insertBefore(first, .{ .element = .{ .link = .{
                .destination = destination,
                .title = null,
            } } }, start, end);
            const label_bytes = try self.arena.dupe(u8, label);
            _ = try self.insert(link, .{ .decoded_text = label_bytes }, start, end);
            cursor = match_end;
            matched_any = true;
        }
        if (!matched_any) return after;
        if (cursor != text.items.len) {
            const bytes = try self.arena.dupe(u8, text.items[cursor..]);
            _ = try self.insertBefore(
                first,
                .{ .decoded_text = bytes },
                boundaries.items[cursor],
                boundaries.items[text.items.len],
            );
        }
        index = first;
        while (true) {
            const next = self.node(index).next_sibling;
            self.unlink(index);
            if (index == last) break;
            index = next;
        }
        return after;
    }

    fn processPlainEmailRun(
        self: *Parser,
        first: u32,
        last: u32,
        text: []const u8,
        after: u32,
    ) Allocator.Error!u32 {
        const raw_start = self.node(first).start;
        var cursor: usize = 0;
        var matched_any = false;
        while (findEmail(text[cursor..])) |relative| {
            const match_start = cursor + relative.start;
            const match_end = cursor + relative.end;
            if (match_start != cursor) {
                const pre_start = raw_start + @as(u32, @intCast(cursor));
                const pre_end = raw_start + @as(u32, @intCast(match_start));
                _ = try self.insertBefore(
                    first,
                    .{ .text = self.content.bytes[pre_start..pre_end] },
                    pre_start,
                    pre_end,
                );
            }
            const start = raw_start + @as(u32, @intCast(match_start));
            const end = raw_start + @as(u32, @intCast(match_end));
            const label = text[match_start..match_end];
            const destination = if (relative.kind == .email)
                try self.prefixed("mailto:", label, false)
            else
                try link_scan.decode(self.arena, label);
            const link = try self.insertBefore(first, .{ .element = .{ .link = .{
                .destination = destination,
                .title = null,
            } } }, start, end);
            _ = try self.insert(
                link,
                .{ .text = self.content.bytes[start..end] },
                start,
                end,
            );
            cursor = match_end;
            matched_any = true;
        }
        if (!matched_any) return after;
        if (cursor != text.len) {
            const start = raw_start + @as(u32, @intCast(cursor));
            const end = self.node(last).end;
            _ = try self.insertBefore(
                first,
                .{ .text = self.content.bytes[start..end] },
                start,
                end,
            );
        }
        var index = first;
        while (true) {
            const next = self.node(index).next_sibling;
            self.unlink(index);
            if (index == last) break;
            index = next;
        }
        return after;
    }

    fn nextAfter(self: *Parser, index: u32) u32 {
        if (self.node(index).next_sibling != none) return self.node(index).next_sibling;
        var parent = self.node(index).parent;
        while (parent != 0) {
            if (self.node(parent).next_sibling != none) return self.node(parent).next_sibling;
            parent = self.node(parent).parent;
        }
        return none;
    }

    const EmailMatch = struct {
        start: usize,
        end: usize,
        kind: ExtendedKind,
    };

    fn findEmail(text: []const u8) ?EmailMatch {
        var at: usize = 0;
        while (mem.findScalarPos(u8, text, at, '@')) |found| : (at = found + 1) {
            if (found + 1 >= text.len or
                (!ascii.isAlphanumeric(text[found + 1]) and
                    text[found + 1] != '-' and text[found + 1] != '_')) continue;
            var local = found;
            while (local > 0 and isEmailLocal(text[local - 1])) local -= 1;
            if (local == found) continue;
            var start = local;
            if (start > 0 and text[start - 1] == '<') continue;
            var kind: ExtendedKind = .email;
            if (hasProtocol(text, @intCast(local), 0, "mailto:")) {
                start = local - "mailto:".len;
                kind = .mailto;
            } else if (hasProtocol(text, @intCast(local), 0, "xmpp:")) {
                start = local - "xmpp:".len;
                kind = .xmpp;
            }
            var end = found + 1;
            var periods: u32 = 0;
            var resource = false;
            while (end < text.len) : (end += 1) {
                const c = text[end];
                if (ascii.isAlphanumeric(c) or c == '-' or c == '_') continue;
                if (c == '.' and end + 1 < text.len and ascii.isAlphanumeric(text[end + 1])) {
                    periods += 1;
                    continue;
                }
                if (kind == .xmpp and c == '/' and !resource) {
                    if (end + 1 >= text.len or
                        (!ascii.isAlphanumeric(text[end + 1]) and
                            text[end + 1] != '@' and text[end + 1] != '.')) break;
                    resource = true;
                    continue;
                }
                if (kind == .xmpp and c == '@' and resource) continue;
                break;
            }
            if (periods == 0 or end <= found + 1) continue;
            if (text[end - 1] == '-' or text[end - 1] == '_') continue;
            return .{ .start = start, .end = end, .kind = kind };
        }
        return null;
    }

    fn flatten(self: *Parser, events: *ArrayList(Event)) Allocator.Error!void {
        const pending = self.pending_frames;
        pending.clearRetainingCapacity();
        if (self.node(0).first_child != none) {
            try pending.append(self.gpa, .{ .enter = self.node(0).first_child });
        }
        while (pending.items.len != 0) {
            const frame = pending.pop().?;
            switch (frame) {
                .exit => |index| try events.append(self.gpa, .{
                    .span = self.content.span(self.node(index).start, self.node(index).end),
                    .data = .{ .exit = self.elementValue(index) },
                }),
                .enter => |index| {
                    if (self.node(index).next_sibling != none) {
                        try pending.append(
                            self.gpa,
                            .{ .enter = self.node(index).next_sibling },
                        );
                    }
                    const data = self.node(index).data;
                    const span = self.content.span(self.node(index).start, self.node(index).end);
                    if (isElement(data)) {
                        try events.append(self.gpa, .{
                            .span = span,
                            .data = .{ .enter = self.elementValue(index) },
                        });
                        try pending.append(self.gpa, .{ .exit = index });
                        if (self.node(index).first_child != none) {
                            try pending.append(
                                self.gpa,
                                .{ .enter = self.node(index).first_child },
                            );
                        }
                    } else switch (data) {
                        .text => try events.append(self.gpa, .{
                            .span = span,
                            .data = .{ .text = self.textBytes(index) },
                        }),
                        .html => try events.append(self.gpa, .{
                            .span = span,
                            .data = .{ .html = self.htmlBytes(index) },
                        }),
                        .math => {
                            const node_value = self.node(index);
                            const raw = self.content.bytes[node_value.start..node_value.end];
                            const bytes = try link_scan.replaceNul(self.arena, raw);
                            try events.append(self.gpa, .{
                                .span = span,
                                .data = .{ .math = bytes },
                            });
                        },
                        .soft_break => try events.append(self.gpa, .{
                            .span = span,
                            .data = .soft_break,
                        }),
                        .hard_break => try events.append(self.gpa, .{
                            .span = span,
                            .data = .hard_break,
                        }),
                        else => unreachable,
                    }
                },
            }
        }
    }
};

/// Parse one leaf. `expanded` is document-global and enforces cmark-gfm's
/// reference expansion bound across leaves.
pub fn parse(
    scratch: *std.heap.ArenaAllocator,
    arena: Allocator,
    gpa: Allocator,
    lists: *Scratch,
    content: block.Content,
    references: *const References,
    footnotes: *const block.Footnotes,
    extensions: EnumSet(options.Extension),
    expanded: *u64,
    expansion_limit: u64,
) Allocator.Error![]Event {
    var out: ArrayList(Event) = .empty;
    errdefer out.deinit(gpa);
    try parseInto(
        scratch,
        arena,
        gpa,
        lists,
        content,
        references,
        footnotes,
        extensions,
        expanded,
        expansion_limit,
        &out,
    );
    return out.toOwnedSlice(gpa);
}

/// Parse one leaf into `out`, which is cleared first and reused by the caller.
pub fn parseInto(
    scratch: *std.heap.ArenaAllocator,
    arena: Allocator,
    gpa: Allocator,
    lists: *Scratch,
    content: block.Content,
    references: *const References,
    footnotes: *const block.Footnotes,
    extensions: EnumSet(options.Extension),
    expanded: *u64,
    expansion_limit: u64,
    out: *ArrayList(Event),
) Allocator.Error!void {
    const bytes = mem.trimEnd(u8, content.slice(), " \t\n");
    lists.clear();
    out.clearRetainingCapacity();
    _ = scratch.reset(.retain_capacity);
    var parser: Parser = .{
        .arena = arena,
        .scratch = scratch.allocator(),
        .gpa = gpa,
        .strings = &lists.strings,
        .links = &lists.links,
        .nodes = &lists.nodes,
        .delimiters = &lists.delimiters,
        .brackets = &lists.brackets,
        .pending_frames = &lists.pending,
        .failed_backticks = &lists.failed_backticks,
        .content = content,
        .end = content.start + @as(u32, @intCast(bytes.len)),
        .references = references,
        .footnotes = footnotes,
        .extensions = extensions,
        .expanded = expanded,
        .expansion_limit = expansion_limit,
    };
    return parser.parse(out);
}

fn runLength(input: []const u8, start: u32, end: u32, character: u8) u32 {
    var run: u32 = 0;
    while (start + run < end and input[start + run] == character) run += 1;
    return run;
}

fn classify(input: []const u8) Parser.CharacterClass {
    const length = unicode.utf8ByteSequenceLength(input[0]) catch {
        return .{ .whitespace = false, .punctuation = false };
    };
    if (length > input.len) return .{ .whitespace = false, .punctuation = false };
    const cp = switch (length) {
        1 => input[0],
        2 => unicode.utf8Decode2(input[0..2].*) catch return .{
            .whitespace = false,
            .punctuation = false,
        },
        3 => unicode.utf8Decode3(input[0..3].*) catch return .{
            .whitespace = false,
            .punctuation = false,
        },
        4 => unicode.utf8Decode4(input[0..4].*) catch return .{
            .whitespace = false,
            .punctuation = false,
        },
        else => unreachable,
    };
    return .{
        .whitespace = unicode_data.isWhitespace(cp),
        .punctuation = unicode_data.isPunctuation(cp),
    };
}

fn isEmphasisCharacter(character: u8) bool {
    return character == '*' or character == '_' or character == '~';
}

fn emphasisSlot(character: u8) usize {
    return switch (character) {
        '*' => 0,
        '_' => 1,
        '~' => 2,
        else => unreachable,
    };
}

const AngleKind = enum { uri, email };

fn angleAutolinkKind(raw: []const u8) ?AngleKind {
    if (validUri(raw)) return .uri;
    if (validEmail(raw)) return .email;
    return null;
}

fn validUri(raw: []const u8) bool {
    const colon = mem.findScalar(u8, raw, ':') orelse return false;
    if (colon < 2 or colon > 32 or !ascii.isAlphabetic(raw[0])) return false;
    for (raw[1..colon]) |c| {
        if (!ascii.isAlphanumeric(c) and c != '+' and c != '.' and c != '-') return false;
    }
    for (raw[colon + 1 ..]) |c| {
        if (c <= 0x20 or c == 0x7f or c == '<' or c == '>') return false;
    }
    return true;
}

fn labelWithinLimit(raw: []const u8) bool {
    if (raw.len == 0) return false;
    var count: u16 = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const length = unicode.utf8ByteSequenceLength(raw[i]) catch 1;
        i += if (length <= raw.len - i) length else 1;
        count += 1;
        if (count > link_scan.max_label_characters) return false;
    }
    return true;
}

fn validEmail(raw: []const u8) bool {
    const at = mem.findScalar(u8, raw, '@') orelse return false;
    if (at == 0 or at + 1 >= raw.len) return false;
    for (raw[0..at]) |c| {
        if (!isEmailLocal(c) and c != '!' and c != '#' and c != '$' and c != '%' and
            c != '&' and c != '\'' and c != '*' and c != '/' and c != '=' and
            c != '?' and c != '^' and c != '`' and c != '{' and c != '|' and
            c != '}' and c != '~') return false;
    }
    var labels = mem.splitScalar(u8, raw[at + 1 ..], '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (!ascii.isAlphanumeric(label[0]) or
            !ascii.isAlphanumeric(label[label.len - 1])) return false;
        for (label) |c| if (!ascii.isAlphanumeric(c) and c != '-') return false;
    }
    return true;
}

fn skipInlineWhitespace(input: []const u8, start: usize) usize {
    var i = start;
    while (i < input.len and
        (input[i] == ' ' or input[i] == '\t' or input[i] == '\n' or input[i] == '\r')) i += 1;
    return i;
}

fn isAsciiWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn isEmailLocal(c: u8) bool {
    return ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_' or c == '+';
}

fn hasProtocol(input: []const u8, local: u32, start: u32, protocol: []const u8) bool {
    if (local < start + protocol.len) return false;
    const protocol_start = local - protocol.len;
    if (!mem.eql(u8, input[protocol_start..local], protocol)) return false;
    return protocol_start == start or !ascii.isAlphanumeric(input[protocol_start - 1]);
}

fn checkDomain(input: []const u8, start: u32, end: u32, allow_short: bool) u32 {
    if (start >= end) return 0;
    var i = start;
    var periods: u32 = 0;
    var label_after_period = false;
    while (i < end) : (i += 1) {
        const c = input[i];
        if (c == '\\') break;
        if (c == '_') {
            if (periods != 0 and i + 1 < end) label_after_period = true;
        } else if (c == '.') {
            if (i == start) return 0;
            periods += 1;
        } else if (!isHostCharacter(input, i, end) and c != '-') {
            break;
        } else if (periods != 0) {
            label_after_period = true;
        }
    }
    if (i == start) return 0;
    var host_end = i;
    while (host_end > start and input[host_end - 1] == '.') host_end -= 1;
    if (underscoresInLastTwoSegments(input, start, host_end, end) and periods <= 10) {
        return 0;
    }
    if (allow_short or (periods != 0 and label_after_period)) return i - start;
    return 0;
}

/// The last two segments of the scanned host must not contain an underscore.
/// Trailing periods are punctuation trimmed later, not empty segments.
fn underscoresInLastTwoSegments(
    input: []const u8,
    start: u32,
    host_end: u32,
    content_end: u32,
) bool {
    var i = start;
    var previous: u32 = 0;
    var current: u32 = 0;
    while (i < host_end) : (i += 1) {
        const c = input[i];
        if (c == '_') {
            if (i + 1 < content_end) current += 1;
        } else if (c == '.') {
            previous = current;
            current = 0;
        }
    }
    return previous != 0 or current != 0;
}

fn isHostCharacter(input: []const u8, start: u32, end: u32) bool {
    if (input[start] < 0x80) {
        const class = classify(input[start..end]);
        return !class.whitespace and !class.punctuation;
    }
    const length = unicode.utf8ByteSequenceLength(input[start]) catch return false;
    if (start + length > end) return false;
    const cp = switch (length) {
        2 => unicode.utf8Decode2(input[start..][0..2].*) catch return false,
        3 => unicode.utf8Decode3(input[start..][0..3].*) catch return false,
        4 => unicode.utf8Decode4(input[start..][0..4].*) catch return false,
        else => unreachable,
    };
    return !unicode_data.isWhitespace(cp);
}

fn autolinkDelim(input: []const u8, start: u32, initial_end: u32) u32 {
    var end = initial_end;
    var opening: u32 = 0;
    var closing: u32 = 0;
    for (input[start..initial_end]) |c| {
        if (c == '(') opening += 1;
        if (c == ')') closing += 1;
    }
    while (end > start) {
        switch (input[end - 1]) {
            ')' => {
                if (closing <= opening) return end;
                closing -= 1;
                end -= 1;
            },
            '?', '!', '.', ',', ':', '*', '_', '~', '\'', '"' => end -= 1,
            ';' => {
                var entity_start = end - 2;
                while (entity_start > start and
                    ascii.isAlphabetic(input[entity_start])) entity_start -= 1;
                if (entity_start < end - 2 and input[entity_start] == '&') {
                    end = entity_start;
                } else {
                    end -= 1;
                }
            },
            else => return end,
        }
    }
    return end;
}

test "emphasis links code and references produce nested events" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "*em **strong** [x](dest) `code`*";
    const line: block.Line = .{
        .start = 0,
        .end = @intCast(source.len),
        .ending = 0,
        .tab_spaces = 0,
        .newline = false,
    };
    const content: block.Content = .{
        .bytes = source,
        .lines = &.{line},
        .start = 0,
        .end = @intCast(source.len),
    };
    var references: References = .empty;
    var footnotes: block.Footnotes = .empty;
    var expanded: u64 = 0;
    var lists: Scratch = .{};
    defer lists.deinit(testing.allocator);
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const events = try parse(
        &scratch,
        arena.allocator(),
        testing.allocator,
        &lists,
        content,
        &references,
        &footnotes,
        .full,
        &expanded,
        100000,
    );
    defer testing.allocator.free(events);
    try testing.expect(events[0].data.enter == .emphasis);
    try testing.expect(events[1].data == .text);
    try testing.expect(events[2].data.enter == .strong);
    try testing.expect(events[events.len - 1].data.exit == .emphasis);
}

test "GFM autolinks and strikethrough" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "~~x~~ www.commonmark.org foo@bar.baz";
    const line: block.Line = .{
        .start = 0,
        .end = @intCast(source.len),
        .ending = 0,
        .tab_spaces = 0,
        .newline = false,
    };
    const content: block.Content = .{
        .bytes = source,
        .lines = &.{line},
        .start = 0,
        .end = @intCast(source.len),
    };
    var references: References = .empty;
    var footnotes: block.Footnotes = .empty;
    var expanded: u64 = 0;
    var lists: Scratch = .{};
    defer lists.deinit(testing.allocator);
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const events = try parse(
        &scratch,
        arena.allocator(),
        testing.allocator,
        &lists,
        content,
        &references,
        &footnotes,
        .full,
        &expanded,
        100000,
    );
    defer testing.allocator.free(events);
    var link_count: u32 = 0;
    var strikes: u32 = 0;
    for (events) |event| {
        if (event.data == .enter and event.data.enter == .link) link_count += 1;
        if (event.data == .enter and event.data.enter == .strikethrough) strikes += 1;
    }
    try testing.expectEqual(@as(u32, 2), link_count);
    try testing.expectEqual(@as(u32, 1), strikes);
}
