// SPDX-License-Identifier: Apache-2.0
//
// The `?` overlay: a box floating over the diff rather than a screen replacing
// it, so the review stays visible around the edges and the overlay reads as a
// layer.
//
// The geometry is separated from the drawing, because the geometry is the part
// that is easy to get wrong and impossible to see: how many columns fit, how
// many rows each holds, which slice of the list is on screen, and where the
// box sits. `fit` answers all of that as a pure function of the measurements,
// so the awkward cases - one column, a list too tall, a selection off the
// bottom - are unit tests rather than something to squint at in a terminal.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("vaxis");

const event = @import("../core/event.zig");
const frame_mod = @import("frame.zig");
const Frame = frame_mod.Frame;
const HelpView = frame_mod.HelpView;
const ComposeView = frame_mod.ComposeView;
const devicon = @import("devicon.zig");
const keytext = @import("keytext.zig");
const keymap = @import("keymap.zig");
const path_mod = @import("path.zig");
const prompt_mod = @import("prompt.zig");
const wrap_mod = @import("wrap.zig");
const suggest = @import("../core/suggest.zig");
const i18n = @import("../i18n/i18n.zig");

/// A byte range inside a border label.
const Span = struct { start: usize, len: usize };

/// A border label, and where the key names sit inside it so they can be
/// repainted in the accent: a key is a key wherever it is drawn, and one
/// colour in the list with another in the footer makes them look like two
/// different things.
const Footer = struct {
    text: []const u8,
    keys: []const Span,
};

/// The bottom label: what the overlay's own keys are, and where the key names
/// sit inside the text so they can be repainted in the accent.
///
/// Keys sharing a description collapse into one label - four bindings become
/// `J K move  H L tab`, because four rows each saying the same word is the
/// verbose spelling of it. `max` is the widest the label may be: a group that
/// would not fit ends it, so a narrow pane loses the last hint rather than
/// the whole row. `tail` is for the keys that are not bindings:
/// `<CR>` and `<Esc>` are `prompt.zig`'s submit and cancel, the same two every
/// prompt has, so they are passed in rather than generated.
/// `lead` is what the label opens with before any key: the filterable
/// overlays say so there, and the compose box - which is a text box, not a
/// list - says nothing.
fn footerOf(
    arena: Allocator,
    lead: []const u8,
    keys: []const keytext.HelpEntry,
    tail: []const keytext.HelpEntry,
    max: u16,
) Allocator.Error!Footer {
    var out: std.ArrayList(u8) = .empty;
    var spans: std.ArrayList(Span) = .empty;
    try out.appendSlice(arena, lead);

    var all: std.ArrayList(keytext.HelpEntry) = .empty;
    try all.appendSlice(arena, keys);
    try all.appendSlice(arena, tail);

    var n: usize = 0;
    while (n < all.items.len) {
        // Where this group started, to roll back to if it does not fit.
        const mark = out.items.len;
        var last = n;
        while (last + 1 < all.items.len and
            std.mem.eql(u8, all.items[last + 1].desc, all.items[n].desc)) last += 1;
        for (all.items[n .. last + 1]) |e| {
            // The first spelling only. An entry carries every alias of its
            // action - `]f / <Space>nf` - which is what the list above wants
            // and what a one-line footer inside a box cannot afford.
            const k = e.keys[0 .. std.mem.indexOf(u8, e.keys, keytext.row_keys_sep) orelse e.keys.len];
            try spans.append(arena, .{ .start = out.items.len, .len = k.len });
            try out.appendSlice(arena, k);
            try out.appendSlice(arena, " ");
        }
        try out.appendSlice(arena, i18n.word(all.items[n].desc));
        try out.appendSlice(arena, "  ");
        // A group that would not fit ends the label rather than overflowing
        // it. Whole groups, because half of `<Esc> close` says nothing - and
        // a footer that is dropped altogether for being one column too wide
        // is the worst of the three, which is what this used to do.
        if (wrap_mod.columns(out.items, .{ .method = .unicode }) > max) {
            out.shrinkRetainingCapacity(mark);
            while (spans.items.len > 0 and spans.items[spans.items.len - 1].start >= mark) {
                _ = spans.pop();
            }
            break;
        }
        n = last + 1;
    }
    // Trailing separator trimmed: the label sits inside a border, and two
    // spaces before the corner read as a gap in it. Guarded, because the lead
    // is one space now rather than seventeen columns of words: a budget that
    // fits no group at all leaves just that space, and subtracting from an
    // empty buffer would wrap rather than trim.
    if (out.items.len == 0) return .{ .text = "", .keys = spans.items };
    return .{ .text = out.items[0 .. out.items.len - 1], .keys = spans.items };
}

/// The tab strip, let into the *top* border with the active tab marked so it
/// can be repainted in the accent.
///
/// Into the border rather than onto a row of its own: a box already has a top
/// edge, and a popup in an 80x24 pane cannot spend one of its rows on labels
/// for its rows. Null highlights nothing, which is what a filter does - it
/// searches every tab, so none of them is the one being shown.
fn tabsOf(arena: Allocator, active: ?keymap.Group) Allocator.Error!Footer {
    var out: std.ArrayList(u8) = .empty;
    var spans: std.ArrayList(Span) = .empty;
    try out.appendSlice(arena, " ");
    for (std.enums.values(keymap.Group)) |g| {
        const label = groupLabel(g);
        if (active) |a| {
            if (g == a) try spans.append(arena, .{ .start = out.items.len, .len = label.len });
        }
        try out.appendSlice(arena, label);
        try out.appendSlice(arena, "  ");
    }
    return .{ .text = out.items[0 .. out.items.len - 1], .keys = spans.items };
}

fn groupLabel(g: keymap.Group) []const u8 {
    return switch (g) {
        .move => i18n.t("move"),
        .jump => i18n.t("jump"),
        .send => i18n.t("send"),
        .comment => i18n.t("comment"),
        .find => i18n.t("find"),
        .turns => i18n.t("turns"),
        .view => i18n.t("view"),
    };
}

// `<CR> open` and `<Esc> close` are deliberately absent from both list
// footers. They are the two most guessable keys in any picker - every one ever
// written selects with Enter and leaves with Escape - and the row is the only
// place the keys that are *not* guessable can be said. Spending twenty columns
// restating a convention pushed `<C-s> send  <C-x> send all  <C-d> del` towards
// the edge, where the footer's own truncation would have dropped them.
//
// The compose box keeps its `<Esc>`, because there it means something a picker
// does not: leave insert, then leave the box, two levels on one key.

/// What a footer opens with: one space off the border, and no words.
///
/// It used to say "type to filter", and that went the same way `<CR> open` and
/// `<Esc> close` did. The box already draws a `>` prompt with a cursor in it -
/// a reader looking at a text field with a caret does not need to be told that
/// typing goes there, and every fuzzy picker they have ever used works this
/// way. Seventeen columns is most of a key group on an 80-column pane.
const filter_lead = " ";

/// The prefix drawn before the filter text, from the prompt that collects it.
const prompt_filter_prefix = prompt_mod.Kind.help_filter.prefix();

/// One horizontal border of the box, with a label let into it.
fn borderLine(f: Frame, b: Border, corner_l: []const u8, corner_r: []const u8, label: []const u8, inner: u16) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(f.arena, corner_l);
    const lw = f.win.gwidth(label);
    const lead: u16 = if (lw == 0) 0 else 1;
    if (lead > 0) try out.appendSlice(f.arena, try f.rule(b.h, lead));
    if (lw <= inner) try out.appendSlice(f.arena, label);
    const used = if (lw <= inner) lead + lw else 0;
    try out.appendSlice(f.arena, try f.rule(b.h, inner -| used));
    try out.appendSlice(f.arena, corner_r);
    return out.toOwnedSlice(f.arena);
}

/// Blanks the box, draws its borders and the two labels let into them, and
/// returns a run of spaces as wide as the box - which the list then uses to
/// paint a selected row. Shared by both overlays, because a box is a box: only
/// what goes inside it differs.
/// Which set of corners an overlay draws with. The informational ones are
/// light and rounded; the compose box is heavy, because it is the only overlay
/// that takes the keyboard and should not look like the others.
const Border = struct {
    h: []const u8,
    v: []const u8,
    tl: []const u8,
    tr: []const u8,
    bl: []const u8,
    br: []const u8,

    fn light(g: frame_mod.Glyphs) Border {
        return .{ .h = g.box_h, .v = g.box_v, .tl = g.box_tl, .tr = g.box_tr, .bl = g.box_bl, .br = g.box_br };
    }

    fn heavy(g: frame_mod.Glyphs) Border {
        return .{ .h = g.heavy_h, .v = g.heavy_v, .tl = g.heavy_tl, .tr = g.heavy_tr, .bl = g.heavy_bl, .br = g.heavy_br };
    }
};

fn chromeOf(f: Frame, box: Box, title: Footer, foot: Footer, title_width: u16, footer_width: u16) Allocator.Error![]u8 {
    return chromeWith(f, box, title, foot, title_width, footer_width, Border.light(f.glyphs), f.theme.popup_border);
}

fn chromeWith(
    f: Frame,
    box: Box,
    title: Footer,
    foot: Footer,
    title_width: u16,
    footer_width: u16,
    b: Border,
    border_style: vaxis.Style,
) Allocator.Error![]u8 {
    const blank = try f.arena.alloc(u8, box.width);
    @memset(blank, ' ');
    var r: u16 = 0;
    while (r < box.height) : (r += 1) f.put(box.top + r, box.col, blank, f.theme.text);

    const border = border_style;
    const inner = box.content + 2;
    f.put(box.top, box.col, try borderLine(f, b, b.tl, b.tr, title.text, inner), border);
    f.put(box.top + box.height - 1, box.col, try borderLine(f, b, b.bl, b.br, foot.text, inner), border);
    // `borderLine` lays the label after a corner and one rule glyph, so the
    // label starts two columns in.
    if (footer_width <= inner) {
        for (foot.keys) |sp| {
            f.put(box.top + box.height - 1, box.col + 2 + f.win.gwidth(foot.text[0..sp.start]), foot.text[sp.start..][0..sp.len], f.theme.accent);
        }
    }
    if (title_width <= inner) {
        for (title.keys) |sp| {
            f.put(box.top, box.col + 2 + f.win.gwidth(title.text[0..sp.start]), title.text[sp.start..][0..sp.len], f.theme.accent);
        }
    }
    var body_row: u16 = 1;
    while (body_row < box.height - 1) : (body_row += 1) {
        f.put(box.top + body_row, box.col, b.v, border);
        f.put(box.top + body_row, box.col + box.width - 1, b.v, border);
    }
    return blank;
}

/// What a box is laid out from: the widest key column and description in the
/// list, how many rows there are, and the two labels let into the borders -
/// all in display columns, measured by the caller because only it has a window
/// to measure with.
pub const Metrics = struct {
    keys: u16 = 0,
    desc: u16 = 0,
    entries: usize = 0,
    title: u16 = 0,
    footer: u16 = 0,
    /// Most columns the grid may use. One everywhere now: a two-column grid
    /// made the reader scan in two directions to find a key, and the merged
    /// `]f / <Space>nf` rows are wide enough that the second column pushed the
    /// box past most panes. The grid is kept because a narrow list is the same
    /// code with `cols` of one.
    max_cols: u16 = 1,
    /// The selected row has something to show beside the list.
    preview: bool = false,
    /// Rows its panel wants, before the bounds below. Measured by the caller,
    /// which is the only one holding the text.
    preview_lines: u16 = 0,
    /// Columns the text area may not go under. Zero fits the widest row
    /// exactly, which is what the `?` popup wants and a list of paths does
    /// not - see `min_list_width`.
    min_content: u16 = 0,
    /// The most of the pane the box may take, as a percentage. Under a
    /// hundred only for the lists opened from the middle of a hunk, where a
    /// box covering the hunk hides what the reader is about to talk about.
    max_share: u8 = 100,
};

/// Narrowest panel worth drawing, and the widest worth spending on one.
pub const preview_min: u16 = 26;
pub const preview_max: u16 = 64;
/// What a stacked panel may take, and the fewest list rows worth keeping
/// above one. A floor as well as a ceiling: one row reads as a fault rather
/// than as a small answer.
pub const preview_rows_max: u16 = 8;
pub const preview_rows_min: u16 = 3;
const list_min_rows: u16 = 4;

/// What a panel *beside* the list may grow to. Larger than the stacked bound
/// because beside it costs the list no rows: it fills height the box has.
/// A ceiling, not a floor - the box takes whichever of the two wants more.
pub const preview_rows_beside: u16 = 20;

/// The space the box may float in: the body, or the whole pane in zen mode.
pub const Area = struct {
    width: u16,
    top: u16,
    height: u16,
};

/// Where the box goes and what of the list it shows. Everything the drawing
/// needs and nothing it does not.
pub const Box = struct {
    /// Grid: how many columns, and how many rows in each.
    cols: u16,
    per: usize,
    /// The slice of the list on screen, and what is left below it.
    offset: usize,
    shown: usize,
    hidden: usize,
    /// The box itself, in screen coordinates.
    col: u16,
    top: u16,
    width: u16,
    height: u16,
    /// Width of the text area, and of one column of the grid inside it.
    content: u16,
    column: u16,
    /// Columns the rows may use. Narrower than `content` only with a panel
    /// beside them.
    list_width: u16,
    /// The panel, in columns of `content` and rows of the list area. Zero
    /// width when there is none.
    preview_col: u16 = 0,
    preview_width: u16 = 0,
    preview_top: u16 = 0,
    preview_rows: u16 = 0,
};

/// Columns between the key and its description, and between two columns.
pub const gap: u16 = 2;

/// The floor under a list of paths. Without one the box tracks its widest row
/// and resizes on every keystroke of the filter, which is hard to aim at.
/// Forty-eight of the eighty columns a split pane has, and a floor rather than
/// a share: a list of short names has no use for a wider one.
pub const min_list_width: u16 = 48;

/// And the ceiling on the whole box. A list plus a panel grows with both, and
/// on a wide screen that reached the edges: a modal covering everything is a
/// mode, not an overlay. Beyond this the extra columns buy a longer path and
/// nothing else.
pub const max_box_width: u16 = 120;

/// The whole geometry, as a pure function of the measurements. Null when there
/// is no honest box to draw - below four rows there is no room for a border, a
/// filter line, one row and a border.
///
/// Two columns where the width allows, because the default keymap is 23 rows
/// and an 80x26 pane has 22 to give. The list scrolls a whole column at a
/// time, so the columns stay aligned and the selection is always inside the
/// window.
pub fn fit(m: Metrics, selected: usize, area: Area) ?Box {
    if (area.height < 4 or area.width < 24) return null;

    const one = @max(m.keys + gap + m.desc, 12);
    const max_content = @min(area.width -| 4, @max(max_box_width, m.min_content));

    var cols: u16 = if (m.max_cols > 1 and one * 2 + gap <= max_content and m.entries > 6) 2 else 1;
    var content = @min(max_content, @max(
        @max(one * cols + (cols - 1) * gap, m.min_content),
        @max(m.title, m.footer),
    ));
    // A second column that does not actually fit is worse than one: the list
    // would be laid out in a grid the box cannot show.
    if (content < one and cols == 2) {
        cols = 1;
        content = @min(max_content, one);
    }

    // Beside where the width allows, under where only the height does.
    // Beside first: the list keeps every row it had.
    //
    // The list has a floor and, until it shares the width with a panel, no
    // ceiling: one deep path takes the room the panel was drawing in. Half is
    // where a preview stops being one. A ceiling, so a list of short paths
    // keeps its natural width and only a long one is elided, towards the file
    // name that says which file it is.
    const list_w = if (m.preview and cols == 1)
        @min(one, @max(min_list_width, (max_content -| gap) / 2))
    else
        one;

    var beside: u16 = 0;
    if (m.preview and cols == 1 and max_content >= list_w + gap + preview_min) {
        beside = @min(preview_max, max_content - list_w - gap);
        content = @min(max_content, list_w + gap + beside);
    }

    // Rows: two borders and the filter line are chrome; the rest is the list.
    // Measured out of the share the box is allowed, not out of the pane: a
    // list capped alone would still fill the screen with a panel under it.
    // Six is the floor whatever the share says, or there is no list at all.
    const room: u16 = if (m.max_share >= 100)
        area.height
    else
        @max(6, @as(u16, @intCast(@as(u32, area.height) * m.max_share / 100)));
    var list_max = room -| 3;
    if (list_max == 0) return null;
    // Stacked, only when there was no room beside and the rows it takes still
    // leave a list worth reading. Sized to what the selection has to show;
    // the list is measured against what the panel is *allowed*, so its height
    // does not follow the selection.
    var under: u16 = 0;
    if (m.preview and beside == 0 and list_max >= list_min_rows + preview_rows_max + 1) {
        under = std.math.clamp(m.preview_lines, preview_rows_min, preview_rows_max);
        list_max -= preview_rows_max + 1;
    }

    const per_full: usize = (m.entries + cols - 1) / cols;
    var per: usize = @max(@min(per_full, list_max), 1);
    // A row of the list is spent on the "+N more" marker when there is more.
    if (m.entries > per * cols and per > 1) per -= 1;

    const window = per * cols;
    const sel = @min(selected, m.entries -| 1);
    const offset: usize = if (window > 0 and sel >= window) ((sel - window) / per + 1) * per else 0;
    const shown = @min(m.entries -| offset, window);
    const hidden = m.entries - offset - shown;

    var list_rows: u16 = @intCast(@max(per + @intFromBool(hidden > 0), 1));
    // A panel beside the list is as tall as the list, so a short list makes a
    // short panel rather than a box with a hole in it.
    // The same floor the stacked panel gets: one row is a sliver that reads as
    // a rendering fault rather than as a small answer.
    if (beside > 0) list_rows = @max(list_rows, @min(
        @max(m.preview_lines, preview_rows_min),
        room -| 3,
    ));
    const width = content + 4;
    const height = list_rows + 3 + (if (under > 0) under + 1 else 0);
    const col = (area.width -| width) / 2;
    // Pinned to the tallest the box could be: a centred box whose height
    // followed the selection would walk up the screen, taking the list.
    const height_max = list_rows + 3 + (if (under > 0) preview_rows_max + 1 else 0);
    const top = area.top + (area.height -| height_max) / 2;
    return .{
        .cols = cols,
        .per = per,
        .offset = offset,
        .shown = shown,
        .hidden = hidden,
        .col = col,
        .top = top,
        .width = width,
        .height = height,
        .content = content,
        .column = one,
        .list_width = if (beside > 0) content - beside - gap else content,
        .preview_col = if (beside > 0) col + 2 + content - beside else if (under > 0) col + 2 else 0,
        .preview_width = if (beside > 0) beside else if (under > 0) content else 0,
        .preview_top = if (beside > 0) top + 2 else if (under > 0) top + 2 + list_rows + 1 else 0,
        .preview_rows = if (beside > 0) list_rows else under,
    };
}

/// The help box stays put when switching tabs or filtering. Only the list
/// inside it changes; other popups can still size themselves to their content.
fn fitHelp(m: Metrics, selected: usize, area: Area) ?Box {
    const width = @min(area.width -| @min(4, area.width -| 24), max_box_width + 4);
    const height = @min(area.height -| @min(2, area.height -| 5), 20);
    const top = area.top + (area.height - height) / 2;
    var fixed = m;
    fixed.min_content = width -| 4;
    var box = fit(fixed, selected, .{ .width = width, .top = top, .height = height }) orelse return null;
    box.top = top;
    box.col += (area.width - width) / 2;
    box.height = height;
    return box;
}

fn putHelp(f: Frame, row: u16, col: u16, width: u16, text: []const u8, style: vaxis.Style) void {
    if (width == 0) return;
    const end = if (text.len <= width) text.len else wrap_mod.fitFront(text, width, f.method());
    f.put(row, col, text[0..end], style);
}

/// Draws the overlay centred in the body. The keys are rendered from the
/// bindings, so a key that moves moves here too.
pub fn draw(f: Frame, v: HelpView, top: u16, height: u16) Allocator.Error!void {
    const entries = v.entries;

    var m: Metrics = .{ .entries = entries.len };
    for (entries) |e| {
        m.keys = @max(m.keys, f.win.gwidth(e.keys));
        m.desc = @max(m.desc, f.win.gwidth(i18n.word(e.desc)));
    }

    const title = try tabsOf(f.arena, v.group);
    // The popup's own keys, along the bottom with the filter hint. `<Esc>` is
    // `prompt.zig`'s hardcoded cancel rather than a binding, which is why that
    // one is written out and the rest are generated.
    const foot = try footerOf(f.arena, filter_lead, v.keys, &.{}, f.width() -| 2);
    const query = try std.fmt.allocPrint(f.arena, "{s}{s}", .{ prompt_filter_prefix, v.query });
    m.title = f.win.gwidth(title.text);
    m.footer = f.win.gwidth(foot.text);

    const box = fitHelp(m, v.index, .{ .width = f.width(), .top = top, .height = height }) orelse return;

    const text_col = box.col + 2;
    const sel = @min(v.index, entries.len -| 1);
    const blank = try chromeOf(f, box, title, foot, m.title, m.footer);

    const text_end = text_col + box.content;
    putHelp(f, box.top + 1, text_col, box.content, query, f.theme.prompt);

    const list_top = box.top + 2;
    var i: usize = 0;
    while (i < box.shown and box.per > 0) : (i += 1) {
        const col_index: u16 = @intCast(i / box.per);
        if (col_index >= box.cols) break;
        const row = list_top + @as(u16, @intCast(i % box.per));
        const col = text_col + col_index * (box.column + gap);
        const row_width = @min(box.column, text_end -| col);
        if (row_width == 0) break;
        const e = entries[box.offset + i];
        const selected = box.offset + i == sel;
        const bg = f.theme.cursor_line.bg;
        if (selected) f.put(row, col, blank[0..row_width], f.theme.cursor_line);
        const keys_style = if (selected) frame_mod.withBg(f.theme.accent, bg) else f.theme.accent;
        const desc_style = if (selected) frame_mod.withBg(f.theme.text, bg) else f.theme.text;
        putHelp(f, row, col, @min(m.keys, row_width), e.keys, keys_style);
        const desc_offset = m.keys + gap;
        if (desc_offset < row_width) {
            putHelp(f, row, col + desc_offset, row_width - desc_offset, i18n.word(e.desc), desc_style);
        }
    }

    const overflow_row = list_top + @as(u16, @intCast(box.per));
    if (box.hidden > 0 and overflow_row < box.top + box.height - 1) {
        // A silently short list is indistinguishable from a keymap that really
        // is that small. Do not trade away the footer when there is no row.
        const more = try i18n.allocPrint(f.arena, "+{d} more", .{box.hidden});
        putHelp(f, overflow_row, text_col, box.content, more, f.theme.dim);
    }
    if (entries.len == 0) {
        putHelp(f, list_top, text_col, box.content, i18n.t("no key matches"), f.theme.dim);
    }
}

const testing = std.testing;

test "the popup footer marks exactly its key names, and no other text" {
    // The spans are what get repainted in the accent. An offset off by one
    // paints the space beside a key, or eats the first letter of a word, and
    // nothing else in the file would say so.
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    const nav: []const keytext.HelpEntry = &.{
        .{ .keys = "H", .desc = "move" },
        .{ .keys = "J", .desc = "move" },
        .{ .keys = "<Right>", .desc = "column" },
    };
    const foot = try footerOf(arena, filter_lead, nav, &.{.{ .keys = "<C-d>", .desc = "del" }}, 200);

    // Same description, so `H` and `J` collapse under one label.
    try testing.expectEqualStrings(" H J move  <Right> column  <C-d> del ", foot.text);

    const want = [_][]const u8{ "H", "J", "<Right>", "<C-d>" };
    try testing.expectEqual(want.len, foot.keys.len);
    for (foot.keys, want) |sp, expected| {
        try testing.expectEqualStrings(expected, foot.text[sp.start..][0..sp.len]);
    }
}

test "the box's footer spends its room on what the remark is for" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    var screen = try vaxis.Screen.init(testing.allocator, .{ .cols = 80, .rows = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 80, .height = 4, .screen = &screen };
    const f: Frame = .{ .win = win, .arena = arena, .theme = @import("theme.zig").default, .glyphs = frame_mod.Glyphs.unicode };

    const on_pr: ComposeView = .{
        .text = "",
        .kind = .{ .fresh = .{ .path = "a.zig", .line = 2 } },
        .posts = true,
        .bindings = keymap.default_bindings,
    };
    const keys = try composeKeys(f, on_pr);

    // Posting leads, because a remark that is never posted is never read -
    // and the footer sheds from the end, which is where it used to sit.
    try testing.expectEqualStrings("save", keys[0].desc);
    try testing.expectEqualStrings("save + post", keys[1].desc);
    try testing.expectEqualStrings("<C-p>", keys[1].keys);
    try testing.expectEqualStrings("save + send", keys[2].desc);
    // `<Esc>` is in `?`, not along the bottom of every box.
    for (keys) |k| try testing.expect(!std.mem.eql(u8, k.desc, "cancel"));

    // No request to post to, so the key that needs one is not advertised.
    var off_pr = on_pr;
    off_pr.posts = false;
    for (try composeKeys(f, off_pr)) |k| try testing.expect(!std.mem.eql(u8, k.desc, "save + post"));
}

test "a footer too wide for the box sheds whole groups, and never all of them" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    const nav: []const keytext.HelpEntry = &.{
        .{ .keys = "J", .desc = "move" },
        .{ .keys = "H", .desc = "tab" },
    };
    // Wide: everything is there.
    const full = try footerOf(arena, filter_lead, nav, &.{.{ .keys = "<C-d>", .desc = "del" }}, 200);
    try std.testing.expect(std.mem.indexOf(u8, full.text, "del") != null);

    // Narrow: the last group goes rather than the whole row. A footer that
    // vanishes for being one column too wide is the bug this replaced - it is
    // the only thing on screen saying what the keys are.
    // 20, not 30: the footer shed seventeen columns when "type to filter" went,
    // and a budget that no longer forces a decision tests nothing.
    const cut = try footerOf(arena, filter_lead, nav, &.{.{ .keys = "<C-d>", .desc = "del" }}, 20);
    try std.testing.expect(cut.text.len <= 20);
    try std.testing.expect(std.mem.indexOf(u8, cut.text, "move") != null);
    try std.testing.expect(std.mem.indexOf(u8, cut.text, "del") == null);

    // Every span still points inside the text it was trimmed with, or the
    // accent repaint would read past the end of it.
    for (cut.keys) |sp| try std.testing.expect(sp.start + sp.len <= cut.text.len);

    // A budget that fits nothing draws nothing. That is a change: the footer
    // used to survive any budget because " type to filter  " was seventeen
    // columns it always emitted, so "never empty" was a property of the words
    // rather than of the code. With them gone, an empty border is the honest
    // answer - and it is still whole groups or nothing, never half a key.
    const tiny = try footerOf(arena, filter_lead, nav, &.{.{ .keys = "<C-d>", .desc = "del" }}, 1);
    try std.testing.expect(tiny.text.len <= 1);
    try std.testing.expect(std.mem.indexOf(u8, tiny.text, "mov") == null);
    try std.testing.expectEqual(@as(usize, 0), tiny.keys.len);
}

test "one column by default, and the grid still fits two when asked" {
    const m: Metrics = .{ .keys = 10, .desc = 22, .entries = 23, .title = 6, .footer = 40 };

    // A wide pane no longer buys a second column: every list is one column and
    // scrolls, because a grid is read in two directions to find one key.
    const wide = fit(m, 0, .{ .width = 100, .top = 2, .height = 22 }).?;
    try testing.expectEqual(@as(u16, 1), wide.cols);

    // The grid is still there for a caller that wants it, and still refuses
    // when the width cannot hold two columns.
    var grid = m;
    grid.max_cols = 2;
    try testing.expectEqual(@as(u16, 2), fit(grid, 0, .{ .width = 100, .top = 2, .height = 22 }).?.cols);
    try testing.expectEqual(@as(u16, 1), fit(grid, 0, .{ .width = 46, .top = 2, .height = 22 }).?.cols);

    const narrow = fit(m, 0, .{ .width = 46, .top = 2, .height = 22 }).?;
    try testing.expectEqual(@as(u16, 1), narrow.cols);

    // Too small for a border, a filter line, a row and a border.
    try testing.expect(fit(m, 0, .{ .width = 100, .top = 0, .height = 3 }) == null);
    try testing.expect(fit(m, 0, .{ .width = 20, .top = 0, .height = 22 }) == null);
}

test "the preview goes beside the list, or under it, or not at all" {
    var m: Metrics = .{ .keys = 10, .desc = 0, .entries = 15, .title = 6, .footer = 40, .preview = true };
    const one = @max(m.keys + gap + m.desc, 12);

    // Wide: beside. The list keeps the width it would have had and the panel
    // takes what is left, so no row is narrower for having a panel.
    m.preview_lines = 4;
    const wide = fit(m, 0, .{ .width = 120, .top = 2, .height = 24 }).?;
    try testing.expect(wide.preview_width >= preview_min);
    try testing.expectEqual(one, wide.list_width);
    try testing.expectEqual(wide.col + 2 + wide.content - wide.preview_width, wide.preview_col);
    // Beside means level with the list, so the box has no hole in it.
    try testing.expectEqual(wide.top + 2, wide.preview_top);

    // Beside, the box grows to whichever of the list and the panel wants
    // more: a panel there costs the list no rows.
    var few = m;
    few.entries = 8;
    few.preview_lines = preview_rows_beside;
    const grown = fit(few, 0, .{ .width = 120, .top = 0, .height = 30 }).?;
    try testing.expectEqual(preview_rows_beside, grown.preview_rows);
    try testing.expectEqual(@as(usize, 8), grown.shown);

    // A ceiling, not a floor: two lines do not open a twenty-row box to draw
    // two lines in it. The list still sets the height here, being taller.
    few.preview_lines = 2;
    const snug = fit(few, 0, .{ .width = 120, .top = 0, .height = 30 }).?;
    try testing.expectEqual(@as(u16, 8), snug.preview_rows);

    // But a short list and a short panel still clear the floor, or the panel
    // is a sliver.
    var tiny_both = few;
    tiny_both.entries = 1;
    tiny_both.preview_lines = 1;
    const floored = fit(tiny_both, 0, .{ .width = 120, .top = 0, .height = 30 }).?;
    try testing.expectEqual(preview_rows_min, floored.preview_rows);

    // And the pane still wins over the ceiling.
    few.preview_lines = preview_rows_beside;
    const shallow = fit(few, 0, .{ .width = 120, .top = 0, .height = 14 }).?;
    try testing.expect(shallow.preview_rows < preview_rows_beside);
    try testing.expect(shallow.height <= 14);

    // A very wide pane is not all spent on the panel.
    const huge = fit(m, 0, .{ .width = 400, .top = 2, .height = 24 }).?;
    try testing.expectEqual(preview_max, huge.preview_width);

    // Narrow but tall: under, full width, with a row between.
    m.preview_lines = 12;
    const tall = fit(m, 0, .{ .width = 40, .top = 2, .height = 24 }).?;
    try testing.expectEqual(@as(u16, 0), tall.preview_width -| tall.content);
    try testing.expectEqual(preview_rows_max, tall.preview_rows);
    try testing.expect(tall.preview_top > tall.top + 2);
    // The list is still a list: the panel took rows it could spare.
    try testing.expect(tall.shown >= list_min_rows);

    // Two lines take the floor, not the ceiling - and the list keeps the rows
    // it had, being measured against what the panel is allowed.
    m.preview_lines = 2;
    const short = fit(m, 0, .{ .width = 40, .top = 2, .height = 24 }).?;
    try testing.expectEqual(preview_rows_min, short.preview_rows);
    try testing.expectEqual(tall.shown, short.shown);
    // And the box is pinned by its top, so the rows do not walk up the screen
    // when the panel shrinks: only the bottom edge moves.
    try testing.expectEqual(tall.top, short.top);
    try testing.expectEqual(tall.preview_top, short.preview_top);
    try testing.expect(short.height < tall.height);

    // One line and no facts still gets the floor: a one-row panel reads as a
    // rendering fault rather than as a small answer.
    m.preview_lines = 1;
    try testing.expectEqual(preview_rows_min, fit(m, 0, .{ .width = 40, .top = 2, .height = 24 }).?.preview_rows);
    m.preview_lines = 12;

    // Narrow and short: neither fits, so the picker is the picker it was.
    const small = fit(m, 0, .{ .width = 40, .top = 0, .height = 10 }).?;
    try testing.expectEqual(@as(u16, 0), small.preview_width);
    try testing.expectEqual(small.content, small.list_width);

    // And a list that asked for nothing gets the geometry it always had.
    m.preview = false;
    const plain = fit(m, 0, .{ .width = 120, .top = 2, .height = 24 }).?;
    try testing.expectEqual(@as(u16, 0), plain.preview_width);
    try testing.expectEqual(plain.content, plain.list_width);
}

test "a deep path does not take the room the panel draws in" {
    // A monorepo path: `apps/linows/src-tauri/src/platform/windows/update.rs`
    // plus the icon columns and the counts.
    var m: Metrics = .{ .keys = 62, .desc = 8, .entries = 6, .title = 6, .footer = 40, .preview = true };
    m.preview_lines = preview_rows_max;
    m.min_content = min_list_width;

    const shared = fit(m, 0, .{ .width = 120, .top = 0, .height = 30 }).?;
    // Half of the content, and the panel gets the other half rather than
    // whatever the longest path left over.
    try testing.expect(shared.list_width <= (shared.content -| gap) / 2 + 1);
    try testing.expect(shared.preview_width >= shared.list_width -| 1);

    // A ceiling, not a target: short paths keep their natural width, so a
    // list of them is not padded out to half the box.
    m.keys = 20;
    const snug = fit(m, 0, .{ .width = 120, .top = 0, .height = 30 }).?;
    try testing.expectEqual(@as(u16, 20 + gap + 8), snug.list_width);

    // And the floor still wins: halving a narrow pane must not put the list
    // under the width a list of paths needs.
    m.keys = 62;
    const narrow = fit(m, 0, .{ .width = 80, .top = 0, .height = 30 }).?;
    try testing.expect(narrow.list_width >= @min(min_list_width, narrow.content));

    // With no panel asked for, the list is as wide as its widest row, which
    // is what every other list does.
    m.preview = false;
    const alone = fit(m, 0, .{ .width = 120, .top = 0, .height = 30 }).?;
    try testing.expectEqual(@as(u16, 62 + gap + 8), alone.list_width);
}

test "a box does not grow to the edges of a wide screen" {
    var m: Metrics = .{ .keys = 90, .desc = 8, .entries = 20, .title = 6, .footer = 40, .preview = true };
    m.preview_lines = preview_rows_max;
    m.min_content = min_list_width;

    // A list and a panel both grow, and together they reached the edges. A
    // modal covering everything is a mode, not an overlay.
    const wide = fit(m, 0, .{ .width = 300, .top = 0, .height = 40 }).?;
    try testing.expect(wide.width <= max_box_width + 4);

    // The pane still wins when it is the smaller of the two.
    const narrow = fit(m, 0, .{ .width = 70, .top = 0, .height = 40 }).?;
    try testing.expect(narrow.width <= 70);

    // And the floor outranks the ceiling, or a list of short names in a wide
    // pane would be capped below the width a list of paths needs.
    var floor = m;
    floor.min_content = 200;
    const tall_floor = fit(floor, 0, .{ .width = 300, .top = 0, .height = 40 }).?;
    try testing.expect(tall_floor.content >= max_box_width);
}

test "a list of short names still gets a box worth opening" {
    // Two short paths: the widest row is a dozen columns, and without a floor
    // the box was that wide and resized on every keystroke of the filter.
    var m: Metrics = .{ .keys = 12, .desc = 0, .entries = 2, .title = 6, .footer = 20 };
    m.min_content = min_list_width;
    const narrow = fit(m, 0, .{ .width = 100, .top = 0, .height = 20 }).?;
    try testing.expectEqual(min_list_width, narrow.content);

    // A floor, not a share: a wide pane is not spent on a list that has no
    // use for it.
    const wide = fit(m, 0, .{ .width = 300, .top = 0, .height = 20 }).?;
    try testing.expectEqual(min_list_width, wide.content);

    // And the pane still wins: a floor taller than the room available would
    // draw a box wider than the terminal.
    const tiny = fit(m, 0, .{ .width = 30, .top = 0, .height = 20 }).?;
    try testing.expectEqual(@as(u16, 26), tiny.content);

    // A row wider than the floor is still what decides the width.
    m.keys = 90;
    const long = fit(m, 0, .{ .width = 120, .top = 0, .height = 20 }).?;
    try testing.expect(long.content > min_list_width);
}

test "a list may be held to a share of the pane, and scrolls for the rest" {
    var m: Metrics = .{ .keys = 10, .desc = 0, .entries = 30, .title = 6, .footer = 40 };

    // The default is the whole pane: the `?` popup wants its rows, and a file
    // list showing more files is a file list doing its job.
    const whole = fit(m, 0, .{ .width = 100, .top = 0, .height = 30 }).?;
    try testing.expectEqual(@as(u16, 30), whole.height);

    // Held to seventy, the box leaves the rest of the pane showing and says
    // how many rows it could not draw.
    m.max_share = 70;
    const held = fit(m, 0, .{ .width = 100, .top = 0, .height = 30 }).?;
    try testing.expect(held.height <= 21);
    try testing.expect(held.hidden > 0);
    try testing.expectEqual(m.entries, held.shown + held.hidden);

    // The ceiling applies to the whole box, not to the list alone: with a
    // panel under it a list capped on its own would still fill the pane.
    m.preview = true;
    m.preview_lines = preview_rows_max;
    const with_panel = fit(m, 0, .{ .width = 40, .top = 0, .height = 30 }).?;
    try testing.expect(with_panel.height <= 21);
    try testing.expect(with_panel.preview_rows > 0);

    // A share of a short pane still leaves a list rather than a box with a
    // filter line and nothing under it.
    m.preview = false;
    const tiny = fit(m, 0, .{ .width = 100, .top = 0, .height = 6 }).?;
    try testing.expect(tiny.shown >= 1);
}

test "a list too tall keeps a row for the count of what is left" {
    // The marker is not decoration: a silently short list is indistinguishable
    // from a keymap that really is that small.
    const m: Metrics = .{ .keys = 10, .desc = 22, .entries = 30, .title = 6, .footer = 40 };
    const box = fit(m, 0, .{ .width = 46, .top = 2, .height = 10 }).?;

    try testing.expectEqual(@as(u16, 1), box.cols);
    try testing.expect(box.hidden > 0);
    // Every entry is accounted for: shown, hidden, or scrolled above.
    try testing.expectEqual(m.entries, box.offset + box.shown + box.hidden);
    // Chrome is two borders and the filter line, plus a row for the marker.
    try testing.expectEqual(@as(u16, @intCast(box.per + 1 + 3)), box.height);
}

test "the window follows the selection, a whole column at a time" {
    const m: Metrics = .{ .keys = 10, .desc = 22, .entries = 30, .title = 6, .footer = 40 };
    const area: Area = .{ .width = 100, .top = 2, .height = 12 };

    // A selection inside the first window does not scroll it at all.
    const first = fit(m, 3, area).?;
    try testing.expectEqual(@as(usize, 0), first.offset);

    // One past the end of the window scrolls by exactly one column, so the
    // columns stay aligned rather than sliding row by row.
    const window = first.per * first.cols;
    const next = fit(m, window, area).?;
    try testing.expectEqual(first.per, next.offset);
    try testing.expect(next.offset + next.shown > window);

    // The last row is always inside the window it scrolled to.
    const last = fit(m, m.entries - 1, area).?;
    try testing.expect(m.entries - 1 >= last.offset);
    try testing.expect(m.entries - 1 < last.offset + last.shown);
}

test "the box is centred in the area it floats over" {
    const m: Metrics = .{ .keys = 10, .desc = 22, .entries = 8, .title = 6, .footer = 40 };
    const box = fit(m, 0, .{ .width = 100, .top = 2, .height = 22 }).?;

    try testing.expectEqual((100 - box.width) / 2, box.col);
    try testing.expectEqual(2 + (22 - box.height) / 2, box.top);
    try testing.expect(box.col + box.width <= 100);
    try testing.expect(box.top + box.height <= 2 + 22);
}

test "an empty list still draws a box to say so in" {
    const box = fit(.{ .entries = 0, .title = 6, .footer = 40 }, 0, .{ .width = 60, .top = 0, .height = 20 }).?;
    try testing.expectEqual(@as(usize, 0), box.shown);
    try testing.expectEqual(@as(usize, 0), box.hidden);
    try testing.expect(box.height >= 4);
}

/// The `F` overlay: every changed file, filtered as you type, `Enter` to jump.
/// One column always - a row is a path, and splitting paths across two columns
/// costs each of them the width it needs.
pub fn drawFiles(f: Frame, v: frame_mod.FilesView, top: u16, height: u16) Allocator.Error!void {
    const entries = v.entries;

    // Fixed cells before the path: the "you are here" mark and a space, plus
    // the icon and another space when the glyph set has icons. Fixed, because
    // a slot that is only sometimes there steps every path beside it one
    // column sideways.
    const icons = f.glyphs.file_icons;
    const lead: u16 = if (v.gutter) 2 + @as(u16, if (icons) 2 else 0) else 0;

    var m: Metrics = .{ .entries = entries.len, .max_cols = 1 };
    for (entries) |e| {
        m.keys = @max(m.keys, lead + f.win.gwidth(e.path));
        m.desc = @max(m.desc, countsWidth(e));
    }
    // Asked for by the rows, not by a flag on the view: a selection with
    // something to show is a list that wants a panel.
    const shown_sel = @min(v.index, entries.len -| 1);
    const detail: ?frame_mod.FileEntry = if (entries.len > 0) entries[shown_sel] else null;
    m.preview = if (detail) |d| d.preview.len > 0 or d.detail.len > 0 else false;
    if (detail) |d| m.preview_lines = previewLines(d);
    // Pinned: measured across every row rather than from the selected one, so
    // the box holds its size while the selection moves. The filter can still
    // empty the list; the box does not follow the cursor.
    if (v.fixed) {
        const pinned = fixedPanel(entries);
        m.preview = pinned.show;
        m.preview_lines = pinned.lines;
    }
    m.max_share = v.max_share;
    // Every list this widget draws: three that settled on different widths
    // would read as three widgets.
    m.min_content = min_list_width;

    // No tabs: the file list is one list. A `Footer` with no marked span
    // is a plain label, which is what the shared chrome wants.
    var title: Footer = .{ .text = i18n.word(v.title), .keys = &.{} };
    // A question takes the title, and only the title: it says the key that
    // answers it, so a second copy of that along the bottom border is the
    // same sentence twice.
    if (v.ask.len > 0) title = .{ .text = try std.fmt.allocPrint(f.arena, " {s} ", .{v.ask}), .keys = &.{} };
    const foot = try footerOf(f.arena, filter_lead, v.keys, v.extra_keys, f.width() -| 2);
    const query = try std.fmt.allocPrint(f.arena, "{s}{s}", .{ prompt_filter_prefix, v.query });
    m.title = f.win.gwidth(title.text);
    m.footer = f.win.gwidth(foot.text);

    const box = fit(m, v.index, .{ .width = f.width(), .top = top, .height = height }) orelse return;
    if (v.layout) |hl| hl.* = .{ .cols = box.cols, .per = box.per };

    const text_col = box.col + 2;
    const sel = @min(v.index, entries.len -| 1);
    // Clipped to the box that was laid out for it: a label wider than the
    // border is dropped whole, and a question nobody can see is not asked.
    if (v.ask.len > 0) {
        title = .{ .text = title.text[0..wrap_mod.fitFront(title.text, box.content, f.method())], .keys = &.{} };
        m.title = f.win.gwidth(title.text);
    }
    const blank = try chromeOf(f, box, title, foot, m.title, m.footer);
    // Loud, over the border the chrome already laid it into.
    if (v.ask.len > 0) f.put(box.top, box.col + 2, title.text, f.theme.del_sign);

    // The whole change, let into the right end of the top border - the same
    // place and the same two colours the status row uses, so it reads as the
    // number it is rather than as a second thing to learn. Drawn after the
    // border, over the rule it would otherwise sit on, and only when there is
    // room for it beside the title.
    if (v.totals) |t| {
        const plus = try std.fmt.allocPrint(f.arena, "+{d} ", .{t.added});
        const minus = try std.fmt.allocPrint(f.arena, "{s}{d} ", .{ f.glyphs.del, t.removed });
        const w = f.win.gwidth(plus) + f.win.gwidth(minus);
        const right = box.col + box.content + 2;
        if (right > box.col + m.title + 4 + w) {
            f.put(box.top, right -| w, plus, f.theme.added_count);
            f.put(box.top, right -| f.win.gwidth(minus), minus, f.theme.removed_count);
        }
    }

    f.put(box.top + 1, text_col, query, f.theme.prompt);

    const list_top = box.top + 2;
    var i: usize = 0;
    while (i < box.shown) : (i += 1) {
        const row = list_top + @as(u16, @intCast(i));
        const e = entries[box.offset + i];
        const on = box.offset + i == sel;
        const bg = if (on) f.theme.cursor_line.bg else null;
        if (on) f.put(row, text_col - 1, blank[0 .. box.list_width + 2], f.theme.cursor_line);

        // The file the review is on is marked rather than merely selected:
        // "where I am" and "what I am pointing at" are different questions,
        // and the list is opened to answer the first.
        if (v.gutter) {
            const here = if (e.current) f.glyphs.sep else " ";
            f.put(row, text_col, here, frame_mod.withBg(f.theme.accent, bg));
        }

        // The row carries its status in one colour: green arrived, red left,
        // amber changed, blue moved, grey cannot be read. One colour and not
        // two, so a row reads as one thing rather than as an icon and a path
        // that happen to be adjacent. The current file is bold on top of
        // whichever colour it is, so "where I am" survives.
        // A file outside the review has no status to colour by: nothing
        // happened to it. It was taking `file_modified` because that is what
        // the field defaults to, so every unchanged file in `<Space>d` claimed
        // to have been modified.
        var style = if (!e.in_review) f.theme.file_plain else switch (e.status) {
            .added => f.theme.file_added,
            .deleted => f.theme.file_deleted,
            .modified => f.theme.file_modified,
            .renamed => f.theme.file_renamed,
            .binary => f.theme.file_binary,
        };
        style.bold = e.current;
        const on_row = frame_mod.withBg(style, bg);

        // The icon takes its filetype colour, the way oil.nvim and neo-tree
        // draw it: the shape and the hue together are what let a reader find
        // the Zig file without reading a name. The path keeps the status
        // colour, so the row still says what happened to it.
        const icon_of = if (e.icon_path.len > 0) e.icon_path else e.path;
        if (if (e.plain) null else devicon.forPath(icon_of, icons)) |icon| {
            const hue = switch (icon.hue) {
                .red => f.theme.hues.red,
                .green => f.theme.hues.green,
                .yellow => f.theme.hues.yellow,
                .blue => f.theme.hues.blue,
                .magenta => f.theme.hues.magenta,
                .cyan => f.theme.hues.cyan,
                .muted => f.theme.hues.muted,
            };
            f.put(row, text_col + 2, icon.glyph, frame_mod.withBg(.{ .fg = hue }, bg));
        }
        // The counts keep their column and the path takes what is left, then
        // loses its middle rather than its tail: a terminal clips from the
        // right, and for a path that removes the file name - the one part
        // that says which file this is (`ui/path.zig`).
        const budget = box.list_width -| (lead + m.desc + gap);
        // A row saying it is not a path: either it has no filetype at all
        // (`plain`), or it names its file separately because its label is
        // composed of several things (`icon_path`). Neither has a name in the
        // middle worth saving, and eating the middle of a composed label
        // takes the columns it was built out of - so the tail goes, which is
        // what a terminal would have done anyway.
        const shown = if (e.plain or e.icon_path.len > 0)
            try path_mod.clip(f.arena, e.path, budget, f.glyphs.ellipsis, f.method())
        else
            try path_mod.elide(f.arena, e.path, budget, f.glyphs.ellipsis, f.method());
        f.put(row, text_col + lead, shown, on_row);

        // Counts right-aligned inside the box, so the paths stay readable as a
        // column even when one of them is very long.
        const counts_col = text_col + box.list_width - countsWidth(e);
        if (countsWidth(e) > 0 and counts_col > text_col + lead + f.win.gwidth(shown)) {
            var col = counts_col;
            col += try f.print(row, col, frame_mod.withBg(f.theme.added_count, bg), "+{d}", .{e.added}) + 1;
            _ = try f.print(row, col, frame_mod.withBg(f.theme.removed_count, bg), "{s}{d}", .{ f.glyphs.del, e.removed });
        }
    }

    if (box.hidden > 0) {
        const more = try i18n.allocPrint(f.arena, "+{d} more", .{box.hidden});
        f.put(list_top + @as(u16, @intCast(box.per)), text_col, more, f.theme.dim);
    }
    if (entries.len == 0) f.put(list_top, text_col, emptyWhy(v.query), f.theme.dim);

    if (box.preview_width > 0) {
        // Stacked: a rule where the panel is under the list, because two
        // blocks of text sharing a box with nothing between them read as one
        // block that has gone wrong. Nothing beside a panel that sits to the
        // right: the gap between the columns is already the boundary.
        if (box.preview_col == text_col and box.preview_top > list_top) {
            // Sized in columns and allocated in bytes: the rule glyph is one
            // column and three bytes, and using the byte count for both drew
            // a third of a rule.
            const g = f.glyphs.gap;
            const rule = try f.arena.alloc(u8, @as(usize, box.list_width) * g.len);
            var at: usize = 0;
            while (at < rule.len) : (at += g.len) @memcpy(rule[at..][0..g.len], g);
            f.put(box.preview_top - 1, text_col, rule, f.theme.rule);
        }
        if (detail) |d| try drawPreview(f, box, d);
    }
}

/// Whether a list draws a panel at all, and the rows it reserves for one.
const Panel = struct { show: bool = false, lines: u16 = 0 };

/// What a pinned list reserves: a panel when any row has one, as tall as the
/// tallest row asks for. Sized by the rows rather than by `preview_rows_beside`
/// because the bound is what a panel *may* grow to, not what one costs: a list
/// whose rows each show a line or two would otherwise reserve twenty rows of
/// the pane to draw two.
fn fixedPanel(entries: []const frame_mod.FileEntry) Panel {
    var out: Panel = .{};
    for (entries) |e| {
        if (e.preview.len == 0 and e.detail.len == 0) continue;
        out.show = true;
        out.lines = @max(out.lines, previewLines(e));
    }
    return out;
}

/// Rows the panel would use if it were given them: the detail line, a blank
/// under it, and one per line of what the row is showing. Counted rather than
/// assumed so a pane with a bare prompt on it does not reserve eight rows to
/// draw two.
fn previewLines(e: frame_mod.FileEntry) u16 {
    var n: u16 = 0;
    if (e.detail.len > 0) n += 1;
    if (e.preview.len == 0) return n;
    if (n > 0) n += 1;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, e.preview, "\n"), '\n');
    while (it.next()) |_| {
        n += 1;
        if (n >= preview_rows_beside) break;
    }
    return n;
}

/// The panel: one line of facts, then what the thing itself is showing.
///
/// The tail, not the head. A pane's screen is a log, and the last lines are
/// what it is doing now - which is the question the panel is here to answer.
/// Dimmed, because it is evidence rather than a list to move through, and the
/// selection has to stay the brightest thing in the box.
fn drawPreview(f: Frame, box: Box, e: frame_mod.FileEntry) Allocator.Error!void {
    var row = box.preview_top;
    const last = box.preview_top + box.preview_rows;
    if (e.detail.len > 0 and row < last) {
        const line = try path_mod.clip(f.arena, e.detail, box.preview_width, f.glyphs.ellipsis, f.method());
        f.put(row, box.preview_col, line, f.theme.dim);
        row += 1;
        // A blank between the facts and the screen, when there is a screen and
        // room to separate them.
        if (e.preview.len > 0 and row < last) row += 1;
    }
    if (e.preview.len == 0 or row >= last) return;

    // A log is read from its end, a diff and a remark from their start. For
    // the tail, count backwards for the lines that fit and then draw forwards;
    // for the head, start where the text does and stop when the panel is full.
    const room = last - row;
    var start: usize = 0;
    if (e.preview_kind == .log) {
        start = e.preview.len;
        var lines: u16 = 0;
        while (lines < room) {
            const cut = std.mem.lastIndexOfScalar(u8, e.preview[0..start -| 1], '\n');
            start = if (cut) |n| n + 1 else 0;
            lines += 1;
            if (start == 0) break;
        }
    }

    var at: u16 = 0;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, e.preview[start..], "\n"), '\n');
    while (it.next()) |raw| : (at += 1) {
        if (row >= last) break;
        // Wrapped, not clipped. A panel exists to be read, and a remark cut at
        // the column is the thing the row was already failing to show. Code
        // wraps too, the way the diff body does.
        var rest = raw;
        const style = if (at < e.preview_lead) f.theme.comment_open else previewStyle(f, e, raw);
        while (row < last) {
            const take = wrap_mod.fitFront(rest, box.preview_width, f.method());
            f.put(row, box.preview_col, rest[0..take], style);
            row += 1;
            rest = rest[take..];
            if (rest.len == 0) break;
            // A width that fits nothing would spin here.
            if (take == 0) break;
        }
    }
}

/// One line's colour. Only a diff has any: everywhere else a leading `+` is a
/// character someone typed, and colouring it would be the panel claiming to
/// understand text it was handed verbatim.
fn previewStyle(f: Frame, e: frame_mod.FileEntry, line: []const u8) vaxis.Style {
    if (e.preview_kind != .diff or line.len == 0) return f.theme.comment;
    return switch (line[0]) {
        '+' => f.theme.add_sign,
        '-' => f.theme.del_sign,
        '@' => f.theme.hunk_id,
        else => f.theme.comment,
    };
}

/// What an empty list says, and why it is two sentences rather than one.
///
/// "no file matches" is about a filter. Blaming one that was never typed sends
/// the reader looking for text they did not enter - which is what `<Space>F`
/// did in a directory git knows nothing about. An empty list and a filter that
/// excluded everything are different facts, and the same rule that keeps
/// `+0 -0` off a file that did not change applies to them.
pub fn emptyWhy(query: []const u8) []const u8 {
    return if (query.len > 0) i18n.t("no file matches") else i18n.t("nothing to list");
}

/// Width of `+12 −4`, which the layout needs before anything is drawn. Zero
/// for a file with no counts to draw: one outside the review, and a binary one,
/// which has no lines for a count to be about.
fn countsWidth(e: frame_mod.FileEntry) u16 {
    if (!e.in_review or e.status == .binary) return 0;
    return @intCast(2 + digits(e.added) + digits(e.removed) + 1);
}

fn digits(n: u32) usize {
    var w: usize = 1;
    var v = n;
    while (v >= 10) : (v /= 10) w += 1;
    return w;
}

test "a file list is one column, however wide the pane" {
    // Two columns of paths would give each of them half the width it needs,
    // and a path truncated in the middle is not a path.
    const m: Metrics = .{ .keys = 20, .desc = 8, .entries = 20, .title = 7, .footer = 50, .max_cols = 1 };
    const wide = fit(m, 0, .{ .width = 200, .top = 0, .height = 30 }).?;
    try testing.expectEqual(@as(u16, 1), wide.cols);

    // The key list, with the same measurements, does take the second column.
    var keys = m;
    keys.max_cols = 2;
    try testing.expectEqual(@as(u16, 2), fit(keys, 0, .{ .width = 200, .top = 0, .height = 30 }).?.cols);
}

test "a pinned list reserves the tallest panel its rows ask for, and no more" {
    // A detail line and nothing else is one row, not the twenty a panel may
    // grow to: the reserved height is what the rows cost.
    const brief = fixedPanel(&.{
        .{ .path = "a", .added = 1, .removed = 0, .detail = "one line" },
        .{ .path = "b", .added = 0, .removed = 0 },
    });
    try testing.expect(brief.show);
    try testing.expectEqual(@as(u16, 1), brief.lines);

    // A row with nothing to show does not take the panel from the rows that
    // have one, and the tallest of them sets the height for all of them.
    const tall = fixedPanel(&.{
        .{ .path = "a", .added = 0, .removed = 0 },
        .{ .path = "b", .added = 0, .removed = 0, .preview = "1\n2\n3\n" },
        .{ .path = "c", .added = 0, .removed = 0, .detail = "d" },
    });
    try testing.expect(tall.show);
    try testing.expectEqual(@as(u16, 3), tall.lines);

    // Still bounded: a pane's whole screen does not make a box taller than a
    // panel beside the list is allowed to be.
    const long = fixedPanel(&.{
        .{ .path = "a", .added = 0, .removed = 0, .preview = "x\n" ** 60 },
    });
    try testing.expectEqual(preview_rows_beside, long.lines);

    // Nothing to show anywhere, and nothing at all: no panel either way.
    try testing.expect(!fixedPanel(&.{.{ .path = "a", .added = 0, .removed = 0 }}).show);
    try testing.expect(!fixedPanel(&[_]frame_mod.FileEntry{}).show);
}

// -- the compose box ---------------------------------------------------------

/// The message being written, floating over the body, with the preset list
/// over that when `Ctrl-i` is open.
///
/// Sized to the text rather than to the screen: a one-line question gets a
/// small box and a paragraph grows one, up to half the body. A box that is
/// always eight rows tall makes the common case - a reference and six words -
/// look like a form to fill in.
/// Where the compose box sits and how big it is.
///
/// Pulled out because the overlays the box opens have to know: a file picker
/// laid out against the whole screen lands on top of the box that opened it,
/// and each hides rows of the other. `ComposeBox.above` is the room they get
/// instead.
/// The rows the box draws: hard lines first, each soft-wrapped inside them.
///
/// `ui/wrap.zig` wraps a diff line, which never contains a newline, so it
/// treats one as a zero-width control byte - correct there and wrong here.
/// `o` puts real newlines in the buffer, and a line break that renders as
/// nothing is a key that appears not to work.
const ComposeRows = struct {
    text: []const u8,
    width: u16,
    method: wrap_mod.Metrics,
    at: u32 = 0,
    inner: ?wrap_mod.Iterator = null,
    base: u32 = 0,
    done: bool = false,

    fn init(text: []const u8, width: u16, method: wrap_mod.Metrics) ComposeRows {
        return .{ .text = text, .width = width, .method = method };
    }

    fn next(self: *ComposeRows) ?wrap_mod.Chunk {
        while (true) {
            if (self.inner) |*it| {
                if (it.next()) |c| {
                    return .{ .start = self.base + c.start, .end = self.base + c.end };
                }
                self.inner = null;
            }
            if (self.done) return null;

            const rest = self.text[self.at..];
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const line = if (nl) |n| rest[0..n] else rest;
            self.base = self.at;
            self.at += @intCast(line.len + @intFromBool(nl != null));
            if (nl == null) self.done = true;
            self.inner = .init(line, self.width, self.method, .flush);
        }
    }
};

pub const ComposeBox = struct {
    col: u16,
    top: u16,
    width: u16,
    height: u16,
    content: u16,
    text_rows: u16,

    /// Where that room starts, which is below the box when the box is at the
    /// top of the screen.
    pub fn roomTop(self: ComposeBox, top: u16, height: u16) u16 {
        const over = self.top -| top;
        const under = (top + height) -| (self.top + self.height);
        return if (under > over) self.top + self.height else top;
    }

    pub fn room(self: ComposeBox, top: u16, height: u16) u16 {
        const over = self.top -| top;
        const under = (top + height) -| (self.top + self.height);
        return @max(over, under);
    }
};

pub fn composeBox(f: Frame, v: frame_mod.ComposeView, top: u16, height: u16) ?ComposeBox {
    if (height < 5 or f.width() < 24) return null;

    const margin: u16 = 2;
    const width = @min(f.width() -| margin * 2, @as(u16, 72));
    const content = width -| 4;
    if (content == 0) return null;

    var rows: u16 = 0;
    var count: ComposeRows = .init(v.text, content, f.method());
    while (count.next()) |_| rows += 1;

    const text_rows = @max(@as(u16, 1), @min(rows, height -| 4));
    const box_h = text_rows + 2;
    return .{
        .col = (f.width() -| width) / 2,
        .top = switch (v.at) {
            // Low by default, which is where a terminal puts the thing you
            // are typing into - and it leaves the room above in one piece for
            // the lists the box opens. Centred splits that room in two and
            // gives neither half enough.
            .bottom => top + (height -| box_h) -| 1,
            .top => top + 1,
            .centre => top + (height -| box_h) / 2,
        },
        .width = width,
        .height = box_h,
        .content = content,
        .text_rows = text_rows,
    };
}

pub fn drawCompose(f: Frame, v: frame_mod.ComposeView, top: u16, height: u16) Allocator.Error!void {
    const geom = composeBox(f, v, top, height) orelse return;
    const width = geom.width;
    const content = geom.content;
    const text_rows = geom.text_rows;
    const box_h = geom.height;
    const box_top = geom.top;
    const box_col = geom.col;

    const label = try std.fmt.allocPrint(f.arena, "{s} - {s}", .{
        v.what, if (v.kind == .view) i18n.t("VIEW") else if (v.normal) i18n.t("NORMAL") else i18n.t("INSERT"),
    });
    const title = try footerOf(f.arena, "", &.{}, &.{.{ .keys = "", .desc = label }}, content);
    const foot = try footerOf(f.arena, "", try composeKeys(f, v), &.{}, content);
    const box: Box = .{
        .cols = 1,
        .per = text_rows,
        .offset = 0,
        .shown = text_rows,
        .hidden = 0,
        .col = box_col,
        .top = box_top,
        .width = width,
        .height = box_h,
        .content = content,
        .column = content,
        .list_width = content,
    };
    _ = try chromeWith(f, box, title, foot, f.win.gwidth(title.text), f.win.gwidth(foot.text), Border.heavy(f.glyphs), f.theme.accent);

    // Which wrapped row the caret is on, so a message taller than the box
    // scrolls with it rather than being cut off at the border.
    var caret_at: u16 = 0;
    var seen: u16 = 0;
    var scan: ComposeRows = .init(v.text, content, f.method());
    while (scan.next()) |chunk| : (seen += 1) {
        if (v.cursor >= chunk.start and v.cursor <= chunk.end) caret_at = seen;
    }
    const first: u16 = if (caret_at >= text_rows) caret_at - text_rows + 1 else 0;

    // The caret's cell falls out of the same wrap the text is drawn with, so
    // the two cannot disagree - the bug `ui/wrap.zig` exists to prevent.
    var caret_row: u16 = 0;
    var caret_col: u16 = 0;
    var row: u16 = 0;
    var chunks: ComposeRows = .init(v.text, content, f.method());
    while (chunks.next()) |chunk| : (row += 1) {
        if (row < first) continue;
        if (row - first >= text_rows) break;
        const line = chunk.slice(v.text);
        f.put(box_top + 1 + row - first, box_col + 2, line, f.theme.text);
        if (v.cursor >= chunk.start and v.cursor <= chunk.end) {
            caret_row = row - first;
            caret_col = f.win.gwidth(v.text[chunk.start..v.cursor]);
        }
    }

    if (v.selected == null) {
        // A block in normal mode and a beam in insert, which is how every
        // modal editor says which one you are in without being read.
        f.win.setCursorShape(if (v.normal) .block else .beam);
        f.win.showCursor(box_col + 2 + caret_col, box_top + 1 + caret_row);
    }

    // Said before it happens, not discovered afterwards in the agent's input.
    if (v.joins and box_top + box_h < top + height) {
        f.put(box_top + box_h, box_col + 2, i18n.t("line breaks become spaces when sent"), f.theme.dim);
    }
    if (v.selected) |sel| try drawPresetList(f, v, box_col, box_top, box_h, width, top, height, sel);
}

/// What the box's footer says, read from the keymap every frame.
///
/// A note is saved, not sent: it goes to the store and reaches the agent later
/// as part of `review-N.md`, so the same key gets a different word depending on
/// what the box is for. A footer that said "send" would promise the wrong thing
/// about where the text is about to go.
///
/// `<Esc>` is not in it. Every modal box in the world leaves on `<Esc>`, and
/// the row is too short to spend on the one key nobody has to be told: the
/// footer sheds from the end, and what it used to shed was `save + post` - the
/// key that decides whether a remark ever reaches the request.
///
/// `o` and `i` are written rather than looked up, because they are vim's and
/// stay vim's - the box's *motions* are not remappable, only the things it
/// does that are not motions (`keymap.Modes.compose_only`).
fn composeKeys(f: Frame, v: ComposeView) Allocator.Error![]const keytext.HelpEntry {
    var out: std.ArrayList(keytext.HelpEntry) = .empty;
    const commit = switch (v.kind) {
        .reply => "reply on the request",
        .amend => "save on the request",
        .fresh, .edit => "save",
        .agent, .view => "send",
    };

    // Read only, so the footer is one word rather than the box's row: nothing
    // here is typed and nothing here is saved. Not "reply" either - a remark
    // with a thread opens in the overlay now, so the only ones that reach this
    // box are the ones with nothing to answer.
    if (v.kind == .view) {
        try add(f, v.bindings, .note_view, &out, .compose_cancel, "close");
        return out.toOwnedSlice(f.arena);
    }

    if (v.normal) try out.appendSlice(f.arena, &.{
        .{ .keys = "o", .desc = "new line" },
        .{ .keys = "i", .desc = "insert" },
    });
    try add(f, v.bindings, .note_input, &out, .compose_submit, commit);
    // Only the two that write a remark here: an amend and a reply go to the
    // forge and nowhere else, so "save + send" would promise nothing. Posting
    // leads, because it is what puts the remark where the author will read it
    // - and what gives it a thread to be answered on.
    if (v.kind.savesHere()) {
        if (v.posts) try add(f, v.bindings, .note_input, &out, .compose_post_now, "save + post");
        try add(f, v.bindings, .note_input, &out, .compose_send_now, "save + send");
    }
    // After them: Enter saves, so a second line needs a key - but a reader
    // wanting one is already typing and will find it in `?`.
    if (!v.normal) try add(f, v.bindings, .note_input, &out, .compose_newline, "line");
    if (!v.normal) {
        try add(f, v.bindings, .note_input, &out, .compose_presets, "preset");
        if (!v.kind.isComment()) try add(f, v.bindings, .note_input, &out, .compose_mention, "file");
    }
    return out.toOwnedSlice(f.arena);
}

/// One footer entry, skipped when nothing is bound to the command: a footer
/// that named a key the reader had unbound would be worse than a shorter one.
///
/// Takes the bindings and the mode rather than a view: every box has a footer,
/// and only one of them is the compose box.
fn add(
    f: Frame,
    bindings: []const keymap.Binding,
    mode: event.Mode,
    out: *std.ArrayList(keytext.HelpEntry),
    cmd: keymap.Command,
    desc: []const u8,
) Allocator.Error!void {
    var buf: [32]u8 = undefined;
    const keys = keytext.firstKeyFor(bindings, cmd, mode, &buf);
    if (keys.len == 0) return;
    try out.append(f.arena, .{ .keys = try f.arena.dupe(u8, keys), .desc = desc });
}

/// The `Ctrl-i` list, directly under the box so the caret it will insert at
/// stays on screen and in view while a question is chosen.
fn drawPresetList(
    f: Frame,
    v: frame_mod.ComposeView,
    col: u16,
    box_top: u16,
    box_h: u16,
    width: u16,
    area_top: u16,
    area_height: u16,
    sel: usize,
) Allocator.Error!void {
    if (v.presets.len == 0) return;
    const rows: u16 = @intCast(@min(v.presets.len, 6));
    // The same side the file list takes: whichever half of the screen the box
    // is not sitting in.
    const over = box_top -| area_top;
    const under = (area_top + area_height) -| (box_top + box_h);
    const top = if (under > over) box_top + box_h else box_top -| (rows + 2);
    const content = width -| 4;

    const title = try footerOf(f.arena, "", &.{}, &.{preset_title}, content);
    const foot = try footerOf(f.arena, "", preset_keys, &.{}, content);
    const box: Box = .{
        .cols = 1,
        .per = rows,
        .offset = 0,
        .shown = rows,
        .hidden = 0,
        .col = col,
        .top = top,
        .width = width,
        .height = rows + 2,
        .content = content,
        .column = content,
        .list_width = content,
    };
    const blank = try chromeWith(f, box, title, foot, f.win.gwidth(title.text), f.win.gwidth(foot.text), Border.heavy(f.glyphs), f.theme.accent);

    var i: u16 = 0;
    while (i < rows) : (i += 1) {
        const e = v.presets[i];
        const on = i == sel;
        if (on) f.put(top + 1 + i, col + 1, blank[0 .. content + 2], f.theme.cursor_line);
        const bg = if (on) f.theme.cursor_line.bg else null;
        const name = e.name[0..wrap_mod.fitFront(e.name, 10, f.method())];
        f.put(top + 1 + i, col + 2, name, frame_mod.withBg(f.theme.accent, bg));
        const room = content -| 11;
        const shown = e.text[0..wrap_mod.fitFront(e.text, room, f.method())];
        f.put(top + 1 + i, col + 2 + 11, shown, frame_mod.withBg(f.theme.dim, bg));
    }
}

// -- the thread overlay ------------------------------------------------------
//
// One line's conversation, stacked. The wrap and the scroll are the parts that
// are easy to get wrong and impossible to see, so `stackRows` and
// `threadFirstRow` are pure and unit tested.

/// One drawn row of the stack. Flat rather than a message holding its lines,
/// so the scroll is a row index and the box draws a window into a list.
pub const ThreadRow = struct {
    pub const Kind = enum {
        /// A line of the root's code, above the stack.
        code,
        /// `@author  2d ago  (you)`, drawn from the message rather than from
        /// text, because it is three things in three colours.
        head,
        body,
        blank,
    };

    kind: Kind,
    /// Which side of a suggestion this row is, and `prose` for the remark
    /// itself. Only `body` rows carry anything but `prose`.
    side: suggest.Kind = .prose,
    /// The first row of its line. The sign goes here and nowhere else: on a
    /// continuation it would read as a second line of the edit.
    lead: bool = true,
    text: []const u8 = "",
    /// Which message it belongs to, or `no_message` for the code above the
    /// stack and the blank under it.
    msg: usize = no_message,

    pub const no_message = std.math.maxInt(usize);
};

/// Columns a message's body is indented by, so the names head their own text
/// the way a threaded conversation reads everywhere else.
const thread_indent: u16 = 2;

/// The whole stack, wrapped to `content`. Pure: no window, no drawing.
pub fn stackRows(
    arena: Allocator,
    v: frame_mod.ThreadView,
    content: u16,
    m: wrap_mod.Metrics,
) Allocator.Error![]const ThreadRow {
    var out: std.ArrayList(ThreadRow) = .empty;

    if (v.code.len > 0) {
        var lines = std.mem.splitScalar(u8, v.code, '\n');
        while (lines.next()) |line| {
            // Clipped, not wrapped: a wrapped line of code reads as two.
            const kept = wrap_mod.fitFront(line, content, m);
            try out.append(arena, .{ .kind = .code, .text = line[0..kept] });
        }
        try out.append(arena, .{ .kind = .blank });
    }

    for (v.messages, 0..) |msg, i| {
        // The gap between two messages belongs to neither, so the selection
        // wash starts at a name rather than a row above it.
        if (i > 0) try out.append(arena, .{ .kind = .blank });
        try out.append(arena, .{ .kind = .head, .msg = i });
        var any = false;
        if (suggest.has(msg.body)) {
            // The lines it replaces, then the lines it proposes.
            var w = suggest.walk(msg.body, msg.replaced);
            while (w.next()) |line| {
                const inset: u16 = if (line.kind == .prose) 0 else 2;
                var it: wrap_mod.Iterator = .init(line.text, content -| thread_indent -| inset, m, .flush);
                var lead = true;
                while (it.next()) |chunk| {
                    any = true;
                    try out.append(arena, .{
                        .kind = .body,
                        .side = line.kind,
                        .lead = lead,
                        .text = chunk.slice(line.text),
                        .msg = i,
                    });
                    lead = false;
                }
            }
        } else {
            var rows: ComposeRows = .init(msg.body, content -| thread_indent, m);
            while (rows.next()) |chunk| {
                any = true;
                try out.append(arena, .{ .kind = .body, .text = chunk.slice(msg.body), .msg = i });
            }
        }
        // A remark with nothing in it cannot happen through the store, but a
        // message that drew no rows would make the selection unreachable.
        if (!any) try out.append(arena, .{ .kind = .body, .msg = i });
    }
    return out.toOwnedSlice(arena);
}

/// Which stack row the box starts at. `at` is where it was, so only a moved
/// selection pulls the view; a message taller than the box scrolls to its
/// head, which is where reading it starts.
pub fn threadFirstRow(total: u16, head: u16, last: u16, box_rows: u16, at: u16, follow: bool) u16 {
    const max_first = total -| box_rows;
    if (!follow) return @min(at, max_first);
    if (last - head + 1 > box_rows) return @min(head, max_first);
    var first = @min(at, max_first);
    if (head < first) first = head;
    if (last >= first + box_rows) first = @min(last + 1 -| box_rows, max_first);
    return first;
}

/// The first and last stack row of one message.
fn spanOf(rows: []const ThreadRow, msg: usize) struct { head: u16, last: u16 } {
    var head: u16 = 0;
    var last: u16 = 0;
    var found = false;
    for (rows, 0..) |r, i| {
        if (r.msg != msg or r.kind == .blank) continue;
        if (!found) {
            head = @intCast(i);
            found = true;
        }
        last = @intCast(i);
    }
    return .{ .head = head, .last = last };
}

/// Where the box goes. The compose box's width, because both hold prose and a
/// reader should not have to change their eye's span between the two.
fn threadBox(f: Frame, stack: u16, top: u16, height: u16) ?Box {
    if (height < 5 or f.width() < 24) return null;
    const width = @min(f.width() -| 4, @as(u16, 72));
    const content = width -| 4;
    if (content == 0) return null;

    const rows = @max(@as(u16, 1), @min(stack, height -| 4));
    const box_h = rows + 2;
    return .{
        .cols = 1,
        .per = rows,
        .offset = 0,
        .shown = rows,
        .hidden = 0,
        .col = (f.width() -| width) / 2,
        .top = top + (height -| box_h) / 2,
        .width = width,
        .height = box_h,
        .content = content,
        .column = content,
        .list_width = content,
    };
}

pub fn drawThread(f: Frame, v: frame_mod.ThreadView, top: u16, height: u16) Allocator.Error!void {
    // Measured against the width the box will have, which is fixed: the
    // stack cannot change it, so there is no circle to break here.
    const probe = threadBox(f, 1, top, height) orelse return;
    const rows = try stackRows(f.arena, v, probe.content, f.method());
    const box = threadBox(f, @intCast(rows.len), top, height) orelse return;
    const text_rows = box.height - 2;

    const span = spanOf(rows, v.selected);
    const first = threadFirstRow(
        @intCast(rows.len),
        span.head,
        span.last,
        text_rows,
        v.layout.scroll,
        v.layout.follow,
    );
    // Written back for the next keystroke: a page is half of what is on
    // screen, and only this knows what that was.
    v.layout.* = .{ .rows = text_rows, .total = @intCast(rows.len), .scroll = first, .follow = false };

    // The frame arena, for the reason `drawThreadHead` spells out.
    const where = if (v.ask.len > 0) v.ask else try std.fmt.allocPrint(f.arena, "{s}:{d}", .{ v.path, v.line });
    const title = try footerOf(f.arena, "", &.{}, &.{.{
        .keys = "",
        .desc = where[0..wrap_mod.fitFront(where, box.content, f.method())],
    }}, box.content);
    const foot = try footerOf(f.arena, "", try threadKeys(f, v), &.{}, box.content);
    const blank = try chromeWith(
        f,
        box,
        title,
        foot,
        f.win.gwidth(title.text),
        f.win.gwidth(foot.text),
        Border.heavy(f.glyphs),
        f.theme.accent,
    );

    // Loud, over the border line the chrome already laid the text into: the
    // question is what the next keystroke answers, and the accent the title
    // is drawn in is the colour of everything else in this box.
    if (v.ask.len > 0) {
        f.put(box.top, box.col + 2, title.text, f.theme.del_sign);
    }

    // Only while the stack is taller than the box: a conversation the reader
    // can see all of counts itself.
    if (rows.len > text_rows) {
        const count = try std.fmt.allocPrint(f.arena, " {d}/{d} ", .{ v.selected + 1, v.messages.len });
        const wide = f.win.gwidth(count);
        if (wide + 4 <= box.width) f.put(box.top, box.col + box.width - 1 - wide, count, f.theme.dim);
    }

    var r: u16 = 0;
    while (r < text_rows and first + r < rows.len) : (r += 1) {
        const row = rows[first + r];
        const y = box.top + 1 + r;
        // A wash across the message, the way the cursor line marks the diff.
        // No marker column: chrome this narrow costs a word of every line.
        const on = row.msg == v.selected;
        if (on) f.put(y, box.col + 1, blank[0 .. box.content + 2], f.theme.cursor_line);
        const bg = if (on) f.theme.cursor_line.bg else null;
        switch (row.kind) {
            .blank => {},
            .code => f.put(y, box.col + 2, row.text, frame_mod.withBg(codeStyle(f, row.text), bg)),
            .head => try drawThreadHead(f, v.messages[row.msg], y, box, bg),
            .body => {
                const msg = v.messages[row.msg];
                const style = switch (row.side) {
                    .removed => f.theme.del_sign,
                    .added => f.theme.add_sign,
                    .prose => if (msg.stale)
                        f.theme.comment_stale
                    else if (msg.sent)
                        f.theme.comment_sent
                    else
                        f.theme.text,
                };
                const sign: []const u8 = switch (row.side) {
                    .prose => "",
                    .removed => f.glyphs.del,
                    .added => f.glyphs.add,
                };
                const inset: u16 = if (row.side == .prose) 0 else 2;
                const at = box.col + 2 + thread_indent;
                if (row.lead and sign.len > 0) f.put(y, at, sign, frame_mod.withBg(style, bg));
                f.put(y, at + inset, row.text, frame_mod.withBg(style, bg));
            },
        }
    }
}

/// `@author  2d ago` on the left, `(you)` on the right. Three strings in
/// three colours, because the colour is what says whose remark it is.
fn drawThreadHead(
    f: Frame,
    msg: frame_mod.ThreadMessage,
    y: u16,
    box: Box,
    bg: ?vaxis.Color,
) Allocator.Error!void {
    var col = box.col + 2;
    if (msg.author.len > 0) {
        // The frame arena, never a stack buffer: vaxis cells reference the
        // text, and the frame is rendered after this returns.
        const name = try std.fmt.allocPrint(f.arena, "@{s}", .{msg.author});
        const style = if (msg.mine) f.theme.accent else f.theme.comment_author;
        f.put(y, col, name, frame_mod.withBg(style, bg));
        col += f.win.gwidth(name);
    } else {
        // A remark written in this pane has no login on it, and inventing one
        // would name the reader on rows the forge has never heard of.
        const you = i18n.t("you");
        f.put(y, col, you, frame_mod.withBg(f.theme.accent, bg));
        col += f.win.gwidth(you);
    }
    if (msg.when.len > 0) {
        f.put(y, col + 2, msg.when, frame_mod.withBg(f.theme.dim, bg));
    }
    if (msg.author.len > 0 and msg.mine) {
        const tag = i18n.t("(you)");
        const at = box.col + 2 + box.content -| f.win.gwidth(tag);
        if (at > col) f.put(y, at, tag, frame_mod.withBg(f.theme.dim, bg));
    }
}

/// A line of the root's hunk, coloured by its sign and nothing else. The
/// overlay is a reading view, not a second diff.
fn codeStyle(f: Frame, line: []const u8) vaxis.Style {
    if (line.len == 0) return f.theme.dim;
    return switch (line[0]) {
        '+' => f.theme.add_sign,
        '-' => f.theme.del_sign,
        else => f.theme.dim,
    };
}

/// The box's footer, read from the keymap every frame so a remapped key
/// relabels it.
fn threadKeys(f: Frame, v: frame_mod.ThreadView) Allocator.Error![]const keytext.HelpEntry {
    var out: std.ArrayList(keytext.HelpEntry) = .empty;
    inline for (.{
        .{ keymap.Command.list_down, "move" },
        .{ keymap.Command.list_up, "move" },
        .{ keymap.Command.thread_select, "edit" },
        .{ keymap.Command.thread_reply, "reply" },
        .{ keymap.Command.comment_delete, "delete" },
    }) |pair| try add(f, v.bindings, .thread, &out, pair[0], pair[1]);
    return out.toOwnedSlice(f.arena);
}

const preset_title: keytext.HelpEntry = .{ .keys = "", .desc = "insert at the caret" };
const preset_keys: []const keytext.HelpEntry = &.{
    .{ .keys = "j k", .desc = "pick" },
    .{ .keys = "<CR>", .desc = "insert" },
    .{ .keys = "<Esc>", .desc = "back" },
};

test "a thread wraps into a flat stack, and every message keeps its rows" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    var layout: frame_mod.ThreadLayout = .{};
    const v: frame_mod.ThreadView = .{
        .path = "docs/CONFIG.md",
        .line = 26,
        .code = "@@ -20 +20 @@\n-a\n+b",
        .messages = &.{
            .{ .author = "someone", .when = "2d ago", .body = "that's nice if people want multiple shortkeys" },
            .{ .author = "kunkka19xx", .when = "1d ago", .body = "fixed", .mine = true },
        },
        .layout = &layout,
    };

    // Twenty columns of content, two of them the body's indent: the first
    // body wraps, the second does not.
    const rows = try stackRows(arena, v, 20, .{ .method = .unicode });

    // Three lines of code, a blank, then each message as a head and its body,
    // with a blank between the two.
    try testing.expectEqual(ThreadRow.Kind.code, rows[0].kind);
    try testing.expectEqual(ThreadRow.Kind.code, rows[2].kind);
    try testing.expectEqual(ThreadRow.Kind.blank, rows[3].kind);
    try testing.expectEqual(ThreadRow.Kind.head, rows[4].kind);
    try testing.expectEqual(@as(usize, 0), rows[4].msg);

    // The code above the stack belongs to no message, so the selection wash
    // never covers it.
    try testing.expectEqual(ThreadRow.no_message, rows[0].msg);

    var first_body: usize = 0;
    for (rows) |r| {
        if (r.kind == .body and r.msg == 0) first_body += 1;
    }
    // Forty-four characters into eighteen columns is three rows, not one.
    try testing.expectEqual(@as(usize, 3), first_body);

    const second = spanOf(rows, 1);
    try testing.expectEqual(ThreadRow.Kind.head, rows[second.head].kind);
    try testing.expectEqual(ThreadRow.Kind.body, rows[second.last].kind);
    try testing.expectEqualStrings("fixed", rows[second.last].text);
    // The blank before a message belongs to neither, or the wash would start
    // a row above the name it is marking.
    try testing.expectEqual(ThreadRow.Kind.blank, rows[second.head - 1].kind);
    try testing.expectEqual(ThreadRow.no_message, rows[second.head - 1].msg);
}

test "the stack scrolls to the selection, and stays put when the reader scrolls" {
    // A stack of thirty rows in a box of ten.
    // Already on screen: nothing moves.
    try testing.expectEqual(@as(u16, 0), threadFirstRow(30, 2, 5, 10, 0, true));
    // Below the fold: the least scrolling that shows the whole message.
    try testing.expectEqual(@as(u16, 6), threadFirstRow(30, 12, 15, 10, 0, true));
    // Above it: its head, which is where reading starts.
    try testing.expectEqual(@as(u16, 4), threadFirstRow(30, 4, 6, 10, 12, true));
    // Taller than the box: its head rather than its end, because the reader
    // moved to it in order to start reading it.
    try testing.expectEqual(@as(u16, 12), threadFirstRow(30, 12, 27, 10, 0, true));
    // Never past the last window, so the box is never drawn half empty.
    try testing.expectEqual(@as(u16, 20), threadFirstRow(30, 28, 29, 10, 0, true));
    // A stack shorter than the box does not scroll at all.
    try testing.expectEqual(@as(u16, 0), threadFirstRow(6, 4, 5, 10, 3, true));

    // An explicit scroll is the reader saying where to look: the selection
    // stops dragging the view back to itself.
    try testing.expectEqual(@as(u16, 15), threadFirstRow(30, 0, 2, 10, 15, false));
    try testing.expectEqual(@as(u16, 20), threadFirstRow(30, 0, 2, 10, 99, false));
}

test "an empty list and a filtered-out one say different things" {
    // Found by opening `<Space>F` in a directory git knows nothing about: the
    // list was empty because there was nothing to list, and it blamed a filter
    // nobody had typed.
    try testing.expectEqualStrings("nothing to list", emptyWhy(""));
    try testing.expectEqualStrings("no file matches", emptyWhy("zzz"));
}

fn helpBorder(width: u16, height: u16, group: keymap.Group) ![4]u16 {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var screen = try vaxis.Screen.init(testing.allocator, .{ .cols = width, .rows = height, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen };
    const f: Frame = .{ .win = win, .arena = arena, .theme = @import("theme.zig").default, .glyphs = frame_mod.Glyphs.unicode };
    const entries = try keytext.helpEntries(keymap.default_bindings, .normal, group, "", arena);
    try draw(f, .{ .entries = entries, .group = group }, 0, height);

    var corners: [4]u16 = undefined;
    var found: usize = 0;
    for (0..height) |r| for (0..width) |c| {
        const row: u16 = @intCast(r);
        const col: u16 = @intCast(c);
        const cell = screen.readCell(col, row) orelse continue;
        if (std.mem.eql(u8, cell.char.grapheme, f.glyphs.box_tl)) {
            corners[0..2].* = .{ row, col };
            found += 1;
        } else if (std.mem.eql(u8, cell.char.grapheme, f.glyphs.box_br)) {
            corners[2..4].* = .{ row, col };
            found += 1;
        }
    };
    try testing.expectEqual(@as(usize, 2), found);
    return corners;
}

test "help popup border stays put across tabs" {
    for ([_][2]u16{ .{ 100, 30 }, .{ 48, 10 } }) |size| {
        const move = try helpBorder(size[0], size[1], .move);
        const send = try helpBorder(size[0], size[1], .send);
        try testing.expectEqual(move, send);
    }
}

test "help popup bounds a long tab and scrolls to the selected last row" {
    const area: Area = .{ .width = 48, .top = 2, .height = 10 };
    const box = fitHelp(.{ .entries = 40 }, 39, area).?;
    try testing.expect(box.offset > 0);
    try testing.expectEqual(@as(usize, 40), box.offset + box.shown);
    try testing.expect(box.top >= area.top);
    try testing.expect(box.top + box.height <= area.top + area.height);
}

test "help keeps selected rows and the query inside the border" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var screen = try vaxis.Screen.init(testing.allocator, .{ .cols = 69, .rows = 20, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 69, .height = 20, .screen = &screen };
    const f: Frame = .{ .win = win, .arena = arena, .theme = @import("theme.zig").default, .glyphs = frame_mod.Glyphs.unicode };
    const entries = try keytext.helpEntries(keymap.default_bindings, .normal, .move, "", arena);
    const selected = entries.len - 1;
    try draw(f, .{
        .entries = entries,
        .index = selected,
        .group = .move,
        .query = "a long filter prompt that must not write over the border even when it is visible",
    }, 0, win.height);
    const box = fitHelp(.{ .entries = entries.len }, selected, .{ .width = win.width, .top = 0, .height = win.height }).?;
    const right = box.col + box.width - 1;
    var row = box.top + 1;
    while (row < box.top + box.height - 1) : (row += 1) {
        try testing.expectEqualStrings(f.glyphs.box_v, screen.readCell(right, row).?.char.grapheme);
    }
}

test "help never paints the overflow notice on the footer" {
    const entries: []const keytext.HelpEntry = &.{
        .{ .keys = "a", .desc = "move" },
        .{ .keys = "b", .desc = "move" },
        .{ .keys = "c", .desc = "move" },
        .{ .keys = "d", .desc = "move" },
    };
    for ([_]u16{ 4, 6 }) |body_height| {
        var a: std.heap.ArenaAllocator = .init(testing.allocator);
        defer a.deinit();
        var screen = try vaxis.Screen.init(testing.allocator, .{ .cols = 69, .rows = 10, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(testing.allocator);
        const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 69, .height = 10, .screen = &screen };
        const f: Frame = .{ .win = win, .arena = a.allocator(), .theme = @import("theme.zig").default, .glyphs = frame_mod.Glyphs.unicode };
        try draw(f, .{ .entries = entries }, 2, body_height);
        const box = fitHelp(.{ .entries = entries.len }, 0, .{ .width = win.width, .top = 2, .height = body_height }).?;
        const foot_row = box.top + box.height - 1;
        const text_col = box.col + 2;
        try testing.expect(!std.mem.eql(u8, "+", screen.readCell(text_col, foot_row).?.char.grapheme));
        if (body_height == 6) {
            try testing.expectEqualStrings("+", screen.readCell(text_col, foot_row - 1).?.char.grapheme);
        }
    }
}
