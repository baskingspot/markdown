//! Optional GitHub Flavored Markdown features above the CommonMark core.

/// Each extension can be enabled independently. The full set is GFM; the
/// empty set is CommonMark.
pub const Extension = enum {
    tables,
    strikethrough,
    autolinks,
    task_items,
};
