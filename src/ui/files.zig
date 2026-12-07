// SPDX-License-Identifier: Apache-2.0
//
// The `F` overlay: every changed file in the review, narrowed as you type,
// `Enter` to jump to one.
//
// The same shape as `help.zig`, deliberately: a filter, a selection, and the
// grid the last frame drew. Two overlays that behave differently would be two
// things to learn, and there is nothing about a list of files that wants
// different rules from a list of keys.
//
// It is *not* the three-scope fuzzy finder on `f` - that one also reaches the
// `look` index for the whole machine, and needs a SQLite reader to do it. Two
// of its three scopes are here: `<Space>f` lists the changed files, because
// jumping to an unchanged one means nothing in a review, and `@` inside the
// compose box lists every file git knows about, because mentioning one does.
//
// The list is `frame.FileEntry` rather than `diff.FileDiff` for exactly that
// reason: a mentionable file has a path and no hunks, and a widget that
// insisted on hunks could not show one.

const std = @import("std");
const Allocator = std.mem.Allocator;

const diff = @import("../core/diff.zig");
const event = @import("../core/event.zig");
const frame = @import("frame.zig");
const fuzzy = @import("fuzzy.zig");
const keytext = @import("keytext.zig");
const keymap = @import("keymap.zig");
const prompt_mod = @import("prompt.zig");

/// What a key did to the overlay, for the caller that owns `Mode`.
pub const Fed = enum { stay, close, open };

pub const Files = struct {
    filter: prompt_mod.Prompt = .{},
    /// An index into the *filtered* list, reset by every narrowing for the
    /// same reason the help popup resets it: index 3 of a shorter list is a
    /// different row than the one the reader was looking at.
    index: usize = 0,
    layout: frame.HelpLayout = .{},
    /// What the box says it is listing. Set by whoever opened it.
    title: []const u8 = " files ",
    /// Keys this list adds to the shared footer.
    extra_keys: []const keytext.HelpEntry = &.{},
    /// Whether the rows keep the two columns before them for the "you are
    /// here" mark and the two after for a filetype icon. A list of panes has
    /// neither, and they were four blank columns on every row. Set by whoever
    /// opens the list rather than derived from the rows, so it cannot change
    /// while the reader filters.
    gutter: bool = true,
    /// The most of the pane this list's box may take, as a percentage.
    max_share: u8 = 100,
    /// `[ui] fixed_list`. Set by the config, not by an opener, so `open`
    /// leaves it alone.
    fixed: bool = false,
    /// The whole change, for the top border. Set by the caller that knows
    /// which list this is: a project browse or a comment list has no total
    /// worth drawing, and `null` is how they say so.
    totals: ?frame.Totals = null,

    /// Opens on the file the review is already showing, so the list answers
    /// "where am I" before it answers "where else could I be".
    pub fn open(self: *Files, at: usize) void {
        self.filter.start(.help_filter);
        self.index = at;
        // Restored here, not set by each opener: the seventh opener would
        // inherit whatever the last one left. A list wanting neither says so
        // after opening.
        self.gutter = true;
        self.max_share = 100;
    }

    pub fn close(self: *Files) void {
        self.filter.close();
    }

    pub fn feed(self: *Files, key: event.Key) Fed {
        return switch (self.filter.feed(key)) {
            .typing => blk: {
                self.index = 0;
                break :blk .stay;
            },
            // Completion is the `:` line's alone. In an overlay `<Tab>` is
            // the list's own key and reaches the keymap before this, so the
            // only way here is a chord the list does not bind: stay put.
            .complete, .complete_back => .stay,
            .submit => .open,
            .cancel => .close,
        };
    }

    /// One row, counted against the list as filtered, so the
    /// selection can never sit past the end of what is on screen.
    pub fn move(self: *Files, files: []const frame.FileEntry, delta: i32) void {
        const n = count(files, self.filter.text());
        if (n == 0) {
            self.index = 0;
            return;
        }
        // Wraps at both ends. A list you step through with Tab should come
        // back round rather than stop dead, and the review's own `]h`/`[h`
        // already read that way.
        const len: i64 = @intCast(n);
        // `@mod`, not `%`: the result must be non-negative so a step up from
        // the first row lands on the last.
        self.index = @intCast(@mod(@as(i64, @intCast(self.index)) + delta, len));
    }

    /// The same step, stopping at the ends. What a page wants: wrapping a
    /// screenful lands nowhere the eye was looking.
    fn moveClamped(self: *Files, files: []const frame.FileEntry, delta: i32) void {
        const n = count(files, self.filter.text());
        if (n == 0) {
            self.index = 0;
            return;
        }
        const i = @as(i64, @intCast(self.index)) + delta;
        self.index = if (i < 0) 0 else if (i >= @as(i64, @intCast(n))) n - 1 else @intCast(i);
    }

    /// One screenful sideways is one column, and the file list has exactly
    /// one - so this is a page, which is the useful reading of `H`/`L` in a
    /// single-column list rather than a key that does nothing.
    pub fn movePage(self: *Files, files: []const frame.FileEntry, delta: i32) void {
        const per: i32 = @intCast(@min(@max(self.layout.per, 1), 1000));
        self.moveClamped(files, delta * per);
    }

    /// Which file the selection points at, as an index into the review's own
    /// file list - which is what the caller needs, since the overlay's indexes
    /// are into a filtered view of it.
    pub fn selected(self: *const Files, files: []const frame.FileEntry) ?u32 {
        const query = self.filter.text();
        const numeric = byNumber(files, query);
        var shown: usize = 0;
        for (files, 0..) |f, i| {
            if (!keeps(f, query, numeric)) continue;
            if (shown == self.index) return @intCast(i);
            shown += 1;
        }
        return null;
    }

    pub fn view(
        self: *Files,
        mode: event.Mode,
        files: []const frame.FileEntry,
        current: u32,
        bindings: []const keymap.Binding,
        ask: []const u8,
        arena: Allocator,
    ) Allocator.Error!?frame.FilesView {
        if (mode != .finder) return null;
        const filter = self.filter.text();
        return .{
            .ask = ask,
            .totals = self.totals,
            .entries = try entries(files, current, filter, arena),
            .title = self.title,
            .extra_keys = self.extra_keys,
            .gutter = self.gutter,
            .max_share = self.max_share,
            .fixed = self.fixed,
            .query = filter,
            .index = self.index,
            .keys = try navKeys(bindings, arena),
            .layout = &self.layout,
        };
    }
};

/// The list's own keys for the footer, without the ones that move the cursor.
///
/// `J K` and `H L` are the first thing a vim reader tries and the last thing
/// they need told, and in a list with actions on it they were half the footer:
/// `J K move  H L page  <C-s> send  <C-x> send all  <C-p> post  <C-d> del`
/// does not fit a split pane, and the half worth keeping is the half nobody
/// can guess. `?` still lists all of them.
fn navKeys(bindings: []const keymap.Binding, arena: Allocator) Allocator.Error![]const keytext.HelpEntry {
    const all = try keytext.helpEntries(bindings, .finder, null, "", arena);
    var out: std.ArrayList(keytext.HelpEntry) = .empty;
    for (all) |e| {
        if (std.mem.eql(u8, e.desc, "move") or std.mem.eql(u8, e.desc, "page")) continue;
        try out.append(arena, e);
    }
    return out.toOwnedSlice(arena);
}

/// The rows, in review order, narrowed by `query`. Order is the review's, not
/// a ranking: a reader who knows the change knows roughly where a file sits in
/// it, and re-sorting on every keystroke takes that away. The tiers still
/// matter for *which* rows survive, not for where they land.
/// What a row is matched against: its own text unless it named something else.
fn matchText(f: frame.FileEntry) []const u8 {
    return if (f.filter.len > 0) f.filter else f.path;
}

/// Whether a query is nothing but digits, and so is asking for a `key`.
///
/// Only when some row has one: in the file list `2` should still fuzzy-match a
/// path, because there is no other number a reader could mean.
fn byNumber(files: []const frame.FileEntry, query: []const u8) bool {
    if (query.len == 0) return false;
    for (query) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    for (files) |f| {
        if (f.key != null) return true;
    }
    return false;
}

/// Whether `f` answers a digits-only query.
///
/// Prefix, not equality: typing `1` on the way to `12` should narrow rather
/// than blink empty and come back.
fn keyMatches(f: frame.FileEntry, query: []const u8) bool {
    const k = f.key orelse return false;
    var buf: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{k}) catch return false;
    return std.mem.startsWith(u8, text, query);
}

/// The one rule for which rows survive a query. Drawing, counting and
/// picking all ask it, or Enter opens a row that is not the one highlighted.
fn keeps(f: frame.FileEntry, query: []const u8, numeric: bool) bool {
    return if (numeric) keyMatches(f, query) else fuzzy.match(matchText(f), query) != null;
}

pub fn entries(
    files: []const frame.FileEntry,
    current: u32,
    query: []const u8,
    arena: Allocator,
) Allocator.Error![]const frame.FileEntry {
    const numeric = byNumber(files, query);
    var out: std.ArrayList(frame.FileEntry) = .empty;
    for (files, 0..) |f, i| {
        if (!keeps(f, query, numeric)) continue;
        var e = f;
        e.current = i == current;
        try out.append(arena, e);
    }
    return out.toOwnedSlice(arena);
}

/// How many rows survive `query`. Lets the selection be clamped without
/// building the list first.
pub fn count(files: []const frame.FileEntry, query: []const u8) usize {
    const numeric = byNumber(files, query);
    var n: usize = 0;
    for (files) |f| {
        if (keeps(f, query, numeric)) n += 1;
    }
    return n;
}

/// Where the current file sits in the unfiltered list, which is where the
/// overlay opens.
pub fn rowOf(files: []const frame.FileEntry, current: u32) usize {
    return if (current < files.len) current else 0;
}

const testing = std.testing;

/// Paths and counts are all these tests need; the rest of a `FileDiff` is
/// what the body draws, not what the list does.
fn fixture() [4]frame.FileEntry {
    return .{
        .{ .path = "src/ui/app.zig", .status = .modified, .added = 12, .removed = 4 },
        .{ .path = "src/core/diff.zig", .status = .modified, .added = 1, .removed = 0 },
        .{ .path = "README.md", .status = .modified, .added = 30, .removed = 2 },
        .{ .path = "src/ui/app_old.zig", .status = .deleted, .added = 0, .removed = 99 },
    };
}

test "the list is every changed file, in the review's own order" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const files = fixture();

    const rows = try entries(&files, 1, "", a.allocator());
    try testing.expectEqual(@as(usize, 4), rows.len);
    // Review order, not alphabetical and not by size: a reader who knows the
    // change knows roughly where a file sits in it.
    try testing.expectEqualStrings("src/ui/app.zig", rows[0].path);
    try testing.expectEqualStrings("README.md", rows[2].path);
    try testing.expectEqual(@as(u32, 30), rows[2].added);

    // Exactly one row is marked as the one the review is on.
    var marked: usize = 0;
    for (rows) |r| {
        if (r.current) marked += 1;
    }
    try testing.expectEqual(@as(usize, 1), marked);
    try testing.expect(rows[1].current);

    // Status rides along, because a deleted file looks like every other row
    // without it - `+0 −99` is a hint, not a statement.
    try testing.expectEqual(diff.Status.deleted, rows[3].status);
    try testing.expectEqual(diff.Status.modified, rows[0].status);
}

test "typing narrows the list, and the count agrees with it" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const files = fixture();

    // A run of the query as typed.
    try testing.expectEqual(@as(usize, 3), count(&files, "src/"));
    // And scattered letters, which is what makes a path worth typing three
    // characters of: `uiap` finds `src/ui/app.zig`.
    try testing.expectEqual(@as(usize, 2), count(&files, "uiap"));
    try testing.expectEqual(@as(usize, 0), count(&files, "zzz"));

    // Whatever the filter, the list and the count are the same list.
    for ([_][]const u8{ "", "src/", "uiap", "zzz" }) |q| {
        const rows = try entries(&files, 0, q, a.allocator());
        try testing.expectEqual(count(&files, q), rows.len);
    }
}

test "a selection points at a file in the review, not in the filtered view" {
    // The index the overlay moves is into the *filtered* list; what the caller
    // needs is which file that is. Getting this wrong opens the wrong file
    // whenever a filter is in play, which is most of the time.
    const files = fixture();
    var fl: Files = .{};
    fl.open(0);

    try testing.expectEqual(@as(u32, 0), fl.selected(&files).?);
    fl.move(&files, 2);
    try testing.expectEqual(@as(u32, 2), fl.selected(&files).?);

    // With a filter that drops the first two, row 0 is the third file.
    fl.filter.start(.help_filter);
    for ("README") |ch| _ = fl.filter.feed(.{ .codepoint = ch, .mods = .{} });
    fl.index = 0;
    try testing.expectEqual(@as(u32, 2), fl.selected(&files).?);

    // A filter that matches nothing points at no file rather than at file 0.
    for ("zzz") |ch| _ = fl.filter.feed(.{ .codepoint = ch, .mods = .{} });
    try testing.expect(fl.selected(&files) == null);
}

test "the selection wraps, a page clamps, and a filter resets it" {
    const files = fixture();
    var fl: Files = .{};
    fl.open(0);

    // A step wraps at both ends; a page stops.
    fl.move(&files, -1);
    try testing.expectEqual(@as(usize, 3), fl.index);
    fl.move(&files, 1);
    try testing.expectEqual(@as(usize, 0), fl.index);
    fl.movePage(&files, -1);
    try testing.expectEqual(@as(usize, 0), fl.index);
    fl.movePage(&files, 1000);
    try testing.expectEqual(@as(usize, 3), fl.index);

    // Narrowing resets the selection, so it cannot survive into a shorter
    // list and point at a different row than the reader was looking at.
    _ = fl.feed(.{ .codepoint = 'R', .mods = .{} });
    try testing.expectEqual(@as(usize, 0), fl.index);
    fl.movePage(&files, 1000);
    try testing.expectEqual(count(&files, fl.filter.text()) - 1, fl.index);
}

test "the overlay opens on the file the reader is already on" {
    const files = fixture();
    var fl: Files = .{};
    fl.open(rowOf(&files, 2));
    try testing.expectEqual(@as(u32, 2), fl.selected(&files).?);

    // A file index past the end - a review that shrank under the cursor -
    // opens at the top rather than at nothing.
    fl.open(rowOf(&files, 99));
    try testing.expectEqual(@as(u32, 0), fl.selected(&files).?);
}

test "Enter opens, Escape closes, and typing does neither" {
    var fl: Files = .{};
    fl.open(0);
    try testing.expectEqual(Fed.stay, fl.feed(.{ .codepoint = 'a', .mods = .{} }));
    try testing.expectEqual(Fed.open, fl.feed(.{ .codepoint = event.code.enter, .mods = .{} }));
    try testing.expectEqual(Fed.close, fl.feed(.{ .codepoint = event.code.escape, .mods = .{} }));

    // Backspacing out of an empty filter closes it, the way it does in the
    // `?` overlay and in every prompt.
    fl.open(0);
    try testing.expectEqual(Fed.close, fl.feed(.{ .codepoint = event.code.backspace, .mods = .{} }));
}

test "a number in the turn list means a turn" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    // Labels as the turn list builds them: the age and the counts are full of
    // digits, which is what made `2` match seven rows out of eight.
    const turns = [_]frame.FileEntry{
        .{ .path = "│ 9   src/core/testrisk.zig  27m ago  1 file", .added = 0, .removed = 0, .key = 9 },
        .{ .path = "│ 3   src/ui/app.zig  35m ago  2 files", .added = 0, .removed = 0, .key = 3 },
        .{ .path = "│ 2   src/ui/render.zig  36m ago  1 file", .added = 0, .removed = 0, .key = 2 },
        .{ .path = "│ 12  src/ui/files.zig  40m ago  1 file", .added = 0, .removed = 0, .key = 12 },
    };

    // `2` is turn 2 and nothing else. Against the old label match it found
    // seven rows: `27m`, `+23`, `-2`, `36m`.
    const two = try entries(&turns, 0, "2", arena);
    try testing.expectEqual(@as(usize, 1), two.len);
    try testing.expectEqual(@as(u32, 2), two[0].key.?);
    try testing.expectEqual(@as(usize, 1), count(&turns, "2"));

    // A prefix, so `1` narrows to the turns that begin with it rather than
    // blinking empty on the way to a second digit.
    const ones = try entries(&turns, 0, "1", arena);
    try testing.expectEqual(@as(usize, 1), ones.len);
    try testing.expectEqual(@as(u32, 12), ones[0].key.?);

    const twelve = try entries(&turns, 0, "12", arena);
    try testing.expectEqual(@as(usize, 1), twelve.len);
    try testing.expectEqual(@as(u32, 12), twelve[0].key.?);

    // A word still searches the label, which is how you find the turn that
    // touched a file without knowing its number.
    const named = try entries(&turns, 0, "render", arena);
    try testing.expectEqual(@as(usize, 1), named.len);
    try testing.expectEqual(@as(u32, 2), named[0].key.?);
}

test "a number picks the row it shows, not an earlier one that mentions it" {
    const rows = [_]frame.FileEntry{
        .{ .path = "#60  Fix 59 tests", .added = 0, .removed = 0, .key = 60 },
        .{ .path = "#59  View issues list", .added = 0, .removed = 0, .key = 59 },
    };
    var list: Files = .{};
    for ("59") |ch| _ = list.feed(.{ .codepoint = ch, .mods = .{} });
    try testing.expectEqual(@as(usize, 1), count(&rows, list.filter.text()));
    try testing.expectEqual(@as(?u32, 1), list.selected(&rows));
}

test "a number in the file list still searches the path" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    // No row carries a key, so there is no other number a reader could mean -
    // `2` has to go on matching `utf8.zig` and `v2/handler.go`.
    const files = [_]frame.FileEntry{
        .{ .path = "src/base32.zig", .added = 0, .removed = 0 },
        .{ .path = "api/v2/handler.go", .added = 0, .removed = 0 },
        .{ .path = "src/main.zig", .added = 0, .removed = 0 },
    };
    const hits = try entries(&files, 0, "2", arena);
    try testing.expectEqual(@as(usize, 2), hits.len);
}
