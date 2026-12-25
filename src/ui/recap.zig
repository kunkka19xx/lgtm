// SPDX-License-Identifier: Apache-2.0
//
// `lgtm recap`: what happened this session, the agent's turns and the reader's
// remarks on one timeline. Oldest first, so the newest is beside the prompt.
//
// Recording is here too, so what is written and what is read sit together.

const std = @import("std");
const Allocator = std.mem.Allocator;

const journal = @import("../core/journal.zig");
const fs = @import("../io/fs.zig");
const i18n = @import("../i18n/i18n.zig");
const snapshot = @import("../snapshot/snapshot.zig");
const timeline = @import("../snapshot/timeline.zig");
const App = @import("app.zig").App;
const notes = @import("notes.zig");
const path_mod = @import("path.zig");
const paint = @import("preview.zig").paint;
const theme_mod = @import("theme.zig");
const thread = @import("thread.zig");
const wrap = @import("wrap.zig");

const metrics: wrap.Metrics = .{ .method = .unicode };
const gap = 2;

/// Appends one event, stamped with the time and the review on screen.
/// Best effort: a history that cannot be written must not stop a review.
pub fn record(app: *App, event: journal.Event) void {
    if (!app.persist) return;
    var e = event;
    e.when_s = std.Io.Timestamp.now(app.io, .real).toSeconds();
    e.pr = app.pr.number;
    var buf: notes.PathBuf = undefined;
    if (e.id != 0) e.store = notes.commentsPath(app, &buf);
    if (app.snap) |*s| e.session = s.state.name();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(app.gpa);
    journal.write(&out, app.gpa, e) catch return;
    fs.appendStateLine(app.io, journal.path, out.items) catch {};
}

/// Drops the oldest half of a journal that has outgrown its limit.
pub fn trim(gpa: Allocator, io: std.Io) void {
    fs.trimStateFile(io, gpa, journal.path, journal.max_bytes, journal.trimmed) catch {};
}

pub const Options = struct {
    theme: theme_mod.Theme,
    glyphs: theme_mod.Glyphs,
    colour: bool,
    /// What stdout has to draw in, or null for a pipe, where nothing is cut.
    cols: ?u16 = null,
    now: i64 = 0,
};

pub const Error = Allocator.Error || std.Io.Writer.Error;

const Row = union(enum) {
    turn: timeline.Turn,
    event: journal.Event,

    fn when(self: Row) i64 {
        return switch (self) {
            inline else => |x| x.when_s,
        };
    }
};

pub fn run(gpa: Allocator, io: std.Io, w: *std.Io.Writer, opts_in: Options) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var opts = opts_in;
    opts.now = std.Io.Timestamp.now(io, .real).toSeconds();

    // The state file rather than `Store.open`, which starts a new session when
    // the last one is hours old - and that one is what a recap is for.
    const state: snapshot.State = if (fs.readFile(io, arena, snapshot.state_path, 1 << 16)) |bytes|
        snapshot.parse(bytes)
    else |_|
        .{};
    const turns: []const timeline.Turn = if (state.latest_turn == 0)
        &.{}
    else if (timeline.read(arena, io, state.name(), state.latest_turn, &.{})) |got| got.turns else |_| &.{};
    const events = try history(arena, io, &state);

    try draw(arena, w, try merge(arena, turns, events), opts);
}

/// What the reader did in this session, oldest first.
pub fn history(arena: Allocator, io: std.Io, state: *const snapshot.State) Allocator.Error![]const journal.Event {
    const bytes = fs.readFile(io, arena, journal.path, 64 << 20) catch return &.{};
    return journal.read(arena, bytes, .{
        .session = state.name(),
        .start_s = startOf(state.name()),
        .last_s = @divFloor(state.last_ms, std.time.ms_per_s),
        .gap_s = @divFloor(snapshot.session_gap_ms, std.time.ms_per_s),
    });
}

/// A session id opens with the second it began.
fn startOf(session: []const u8) i64 {
    const dash = std.mem.indexOfScalar(u8, session, '-') orelse return 0;
    return std.fmt.parseInt(i64, session[0..dash], 10) catch 0;
}

/// `turns` newest first and `events` oldest first, as one list oldest first.
/// On a tie the turn leads: a restore snapshots before it writes.
fn merge(arena: Allocator, turns: []const timeline.Turn, events: []const journal.Event) Allocator.Error![]Row {
    var out: std.ArrayList(Row) = .empty;
    var left = turns;
    for (events) |e| {
        left = try addTurns(&out, arena, left, e.when_s);
        try out.append(arena, .{ .event = e });
    }
    _ = try addTurns(&out, arena, left, std.math.maxInt(i64));
    return out.items;
}

/// Moves the turns up to `until` over, and returns the rest. The baseline is
/// not a turn, and one that changed nothing is a mark, so neither gets a row.
fn addTurns(out: *std.ArrayList(Row), arena: Allocator, turns: []const timeline.Turn, until: i64) Allocator.Error![]const timeline.Turn {
    var left = turns;
    while (left.len > 0 and left[left.len - 1].when_s <= until) : (left.len -= 1) {
        const t = left[left.len - 1];
        if (t.number != 0 and t.files != 0) try out.append(arena, .{ .turn = t });
    }
    return left;
}

fn draw(arena: Allocator, w: *std.Io.Writer, rows: []const Row, opts: Options) Error!void {
    const t = opts.theme;
    const cols = opts.cols orelse std.math.maxInt(u16);
    try w.writeByte('\n');
    if (rows.len == 0) {
        try w.writeByte(' ');
        try paint(w, opts.colour, t.dim, try fit(arena, i18n.t("nothing to recap yet: turns and messages show up here"), cols -| 1, opts));
        return w.writeAll("\n\n");
    }

    var age_w: u16 = 0;
    var label_w: u16 = 0;
    const ages = try arena.alloc([]const u8, rows.len);
    const labels = try arena.alloc([]const u8, rows.len);
    for (rows, ages, labels) |r, *age, *label| {
        age.* = thread.ago(try arena.alloc(u8, 32), opts.now - r.when());
        label.* = try labelOf(arena, r);
        age_w = @max(age_w, wrap.columns(age.*, metrics));
        label_w = @max(label_w, wrap.columns(label.*, metrics));
    }

    label_w = @min(label_w, cols -| (1 + age_w + gap));
    const room = cols -| (1 + age_w + gap + label_w + gap);
    var turn_count: u32 = 0;
    for (rows, ages, labels) |r, age, full| {
        const label = try fit(arena, full, label_w, opts);
        try w.splatByteAll(' ', 1 + age_w - wrap.columns(age, metrics));
        try paint(w, opts.colour, t.dim, age);
        try w.splatByteAll(' ', gap);
        try paint(w, opts.colour, if (r == .turn) t.dim else t.accent, label);
        if (room > 0) try w.splatByteAll(' ', label_w - wrap.columns(label, metrics) + gap);
        switch (r) {
            .turn => |x| {
                turn_count += 1;
                try drawTurn(arena, w, x, room, opts);
            },
            .event => |e| try drawEvent(arena, w, e, room, opts),
        }
        try w.writeByte('\n');
    }

    try w.writeAll("\n ");
    const total = try i18n.allocPrint(arena, "turns: {d}, from you: {d}", .{ turn_count, rows.len - turn_count });
    try paint(w, opts.colour, t.dim, try fit(arena, total, cols -| 1, opts));
    try w.writeAll("\n\n");
}

fn fit(arena: Allocator, text: []const u8, max: u16, opts: Options) Allocator.Error![]const u8 {
    return path_mod.clip(arena, text, max, opts.glyphs.ellipsis, metrics);
}

fn labelOf(arena: Allocator, r: Row) Allocator.Error![]const u8 {
    return switch (r) {
        .turn => |x| i18n.allocPrint(arena, "turn {d}", .{x.number}),
        .event => |e| verb(e.kind),
    };
}

fn drawTurn(arena: Allocator, w: *std.Io.Writer, x: timeline.Turn, room: u16, opts: Options) Error!void {
    const t = opts.theme;
    const added = try std.fmt.allocPrint(arena, "+{d}", .{x.added});
    const removed = try std.fmt.allocPrint(arena, "{s}{d}", .{ opts.glyphs.del, x.removed });
    const counts = gap + wrap.columns(added, metrics) + 1 + wrap.columns(removed, metrics);

    // The revert is the news and the file count is not, so it goes last.
    var tail: []const u8 = "";
    if (x.reverted) {
        const mark = try std.fmt.allocPrint(arena, "  {s} {d}", .{ opts.glyphs.revert_mark, x.reverted_to });
        if (counts + wrap.columns(mark, metrics) <= room) tail = mark;
    }
    if (x.files > 1) {
        const both = try std.fmt.allocPrint(arena, "{s}{s}", .{ try i18n.allocPrint(arena, "  in {d} files", .{x.files}), tail });
        if (counts + wrap.columns(both, metrics) <= room) tail = both;
    }
    if (counts > room) return paint(w, opts.colour, t.path, try path_mod.elideFront(arena, x.path, room, opts.glyphs.ellipsis, metrics));
    const fixed = counts + wrap.columns(tail, metrics);
    try paint(w, opts.colour, t.path, try path_mod.elideFront(arena, x.path, room -| fixed, opts.glyphs.ellipsis, metrics));
    try w.splatByteAll(' ', gap);
    try paint(w, opts.colour, t.added_count, added);
    try w.writeByte(' ');
    try paint(w, opts.colour, t.removed_count, removed);
    try paint(w, opts.colour, t.dim, tail);
}

pub fn verb(kind: journal.Kind) []const u8 {
    return switch (kind) {
        .comment, .edited => i18n.t("comment"),
        .sent => i18n.t("sent"),
        .copied => i18n.t("copied"),
        .restored => i18n.t("restored"),
        .undid => i18n.t("undid restore"),
    };
}

/// Where an event happened, or nothing for a message.
pub fn place(arena: Allocator, e: journal.Event) Allocator.Error![]const u8 {
    var where: []const u8 = e.path;
    if (e.line > 0) where = try std.fmt.allocPrint(arena, "{s}:{d}", .{ where, e.line });
    if (e.pr > 0) where = try std.fmt.allocPrint(arena, "#{d}{s}{s}", .{ e.pr, if (where.len > 0) " " else "", where });
    return where;
}

/// What an event says, on one line.
pub fn said(arena: Allocator, e: journal.Event) Allocator.Error![]const u8 {
    if (e.kind == .restored) return i18n.allocPrint(arena, "from turn {d}", .{e.turn});
    return oneLine(arena, e.text);
}

fn drawEvent(arena: Allocator, w: *std.Io.Writer, e: journal.Event, room: u16, opts: Options) Error!void {
    const where = try place(arena, e);
    const body = try said(arena, e);
    const at = try fit(arena, where, room, opts);
    try paint(w, opts.colour, opts.theme.path, at);
    var left = room - wrap.columns(at, metrics);
    if (at.len > 0 and body.len > 0) {
        if (left <= gap) return;
        try w.splatByteAll(' ', gap);
        left -= gap;
    }
    try paint(w, opts.colour, opts.theme.text, try fit(arena, body, left, opts));
}

/// Control bytes as spaces: this goes straight to a terminal.
fn oneLine(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, text);
    for (out) |*c| {
        if (std.ascii.isControl(c.*)) c.* = ' ';
    }
    return out;
}

const testing = std.testing;

const test_opts: Options = .{
    .theme = theme_mod.default,
    .glyphs = theme_mod.Glyphs.ascii,
    .colour = false,
    .cols = 80,
    .now = 10_000,
};

const test_turns: []const timeline.Turn = &.{
    .{ .number = 3, .when_s = 9_700, .files = 1, .added = 4, .removed = 1, .path = "src/auth.zig", .reverted = true, .reverted_to = 1 },
    .{ .number = 2, .when_s = 9_000, .files = 0 },
    .{ .number = 1, .when_s = 8_000, .files = 3, .added = 31, .removed = 8, .path = "src/auth.zig" },
    .{ .number = 0, .when_s = 7_000, .files = 2 },
};

const test_events: []const journal.Event = &.{
    .{ .kind = .comment, .when_s = 8_500, .path = "src/auth.zig", .line = 47, .text = "why drop\nthe \x1b[31mnull check?" },
    .{ .kind = .sent, .when_s = 8_601, .text = "src/net.zig:9 never backs off" },
    .{ .kind = .restored, .when_s = 9_700, .path = "src/auth_test.zig", .turn = 1 },
};

fn drawn(arena: Allocator, turns: []const timeline.Turn, events: []const journal.Event, opts: Options) ![]const u8 {
    var w: std.Io.Writer = .fixed(try arena.alloc(u8, 8 << 10));
    try draw(arena, &w, try merge(arena, turns, events), opts);
    return w.buffered();
}

test "turns and remarks share one timeline, oldest first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\
        \\ 33m ago  turn 1    src/auth.zig  +31 -8  in 3 files
        \\ 25m ago  comment   src/auth.zig:47  why drop the  [31mnull check?
        \\ 23m ago  sent      src/net.zig:9 never backs off
        \\  5m ago  turn 3    src/auth.zig  +4 -1  <- 1
        \\  5m ago  restored  src/auth_test.zig  from turn 1
        \\
        \\ turns: 2, from you: 3
        \\
        \\
    , try drawn(arena.allocator(), test_turns, test_events, test_opts));
}

test "no line is wider than the terminal, and a pipe gets every word" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const long = "a remark that goes on for a good deal longer than any pane " ** 4;
    const events: []const journal.Event = &.{
        .{ .kind = .comment, .when_s = 9_000, .path = "src/a/very/deep/directory/tree/auth.zig", .line = 1200, .pr = 63, .text = long },
        .{ .kind = .sent, .when_s = 9_500, .text = long },
    };
    defer i18n.lang = .en;
    for ([_]@TypeOf(i18n.lang){ .en, .ja, .zh }) |lang| {
        i18n.lang = lang;
        var opts = test_opts;
        for (16..101) |cols| {
            opts.cols = @intCast(cols);
            for ([_][]const u8{
                try drawn(arena.allocator(), test_turns, events, opts),
                try drawn(arena.allocator(), &.{}, &.{}, opts),
            }) |out| {
                var lines = std.mem.splitScalar(u8, out, '\n');
                while (lines.next()) |line| try testing.expect(wrap.columns(line, metrics) <= cols);
            }
        }
    }
    i18n.lang = .en;
    var piped = test_opts;
    piped.cols = null;
    const out = try drawn(arena.allocator(), &.{}, events, piped);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, long));
}

test "a turn that undid an earlier one says so before it counts files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const turns: []const timeline.Turn = &.{
        .{ .number = 3, .when_s = 9_700, .files = 3, .added = 4, .removed = 1, .path = "src/auth.zig", .reverted = true, .reverted_to = 1 },
    };
    var opts = test_opts;
    opts.cols = 40;
    const narrow = try drawn(arena.allocator(), turns, &.{}, opts);
    try testing.expect(std.mem.indexOf(u8, narrow, "+4 -1  <- 1\n") != null);
    opts.cols = 80;
    const wide = try drawn(arena.allocator(), turns, &.{}, opts);
    try testing.expect(std.mem.indexOf(u8, wide, "+4 -1  in 3 files  <- 1\n") != null);
}

test "a session with nothing in it says so" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try drawn(arena.allocator(), &.{}, &.{}, test_opts);
    try testing.expect(std.mem.indexOf(u8, out, "nothing to recap yet") != null);
}

test "a session begins at the second its id opens with" {
    try testing.expectEqual(@as(i64, 1766588400), startOf("1766588400-1a2b"));
    try testing.expectEqual(@as(i64, 0), startOf(""));
}
