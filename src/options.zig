//! Optional features above the CommonMark core.

const std = @import("std");

/// Each extension can be enabled independently. The empty set is CommonMark.
/// The four GFM extensions are the default; math and footnotes are opt-in.
pub const Extension = enum {
    tables,
    strikethrough,
    autolinks,
    task_items,
    /// `$...$` inline math and `$$...$$` display math, opaque to inline
    /// parsing.
    math,
    /// `[^label]` references and `[^label]:` definitions.
    footnotes,
};

/// The four GitHub Flavored Markdown extensions. `Parser.Options` defaults to
/// this set, so a caller that does not name `extensions` gets GFM.
pub const gfm: std.EnumSet(Extension) = .initMany(&.{
    .tables,
    .strikethrough,
    .autolinks,
    .task_items,
});
