// SPDX-License-Identifier: Apache-2.0
//
// The reader's half of a session: what they wrote, sent and put back.
//
// Only that half. What the agent wrote is already in git as snapshots with a
// date on each, and `ui/recap.zig` joins the two by time.
//
// One JSON object per line, append only, so a crash costs at most one line.

const std = @import("std");
const Allocator = std.mem.Allocator;

const json = @import("json.zig");

pub const path = ".lgtm/journal.jsonl";

/// Past this the oldest half goes, at startup.
pub const max_bytes: usize = 256 << 10;

pub const Kind = enum {
    /// A remark written on a line.
    comment,
    /// Text that reached the agent's input box.
    sent,
    /// Text meant for the agent that only got as far as the clipboard.
    copied,
    /// A file put back from a turn, and that undone.
    restored,
    undid,
};

pub const Event = struct {
    kind: Kind,
    /// Seconds since the epoch.
    when_s: i64 = 0,
    path: []const u8 = "",
    line: u32 = 0,
    turn: u32 = 0,
    /// The comment written, or the one a message handed over.
    id: u32 = 0,
    /// The session it belongs to. Empty from a review that has none, such as a
    /// pull request's.
    session: []const u8 = "",
    /// The pull request being read, or zero for the working tree.
    pr: u32 = 0,
    text: []const u8 = "",
};

pub fn write(out: *std.ArrayList(u8), gpa: Allocator, e: Event) Allocator.Error!void {
    try out.print(gpa, "{{\"when\":{d},\"kind\":\"{t}\"", .{ @max(e.when_s, 0), e.kind });
    if (e.pr != 0) try out.print(gpa, ",\"pr\":{d}", .{e.pr});
    if (e.turn != 0) try out.print(gpa, ",\"turn\":{d}", .{e.turn});
    if (e.id != 0) try out.print(gpa, ",\"id\":{d}", .{e.id});
    if (e.session.len > 0) {
        try out.appendSlice(gpa, ",\"session\":");
        try json.quote(out, gpa, e.session);
    }
    if (e.path.len > 0) {
        try out.print(gpa, ",\"line\":{d},\"path\":", .{e.line});
        try json.quote(out, gpa, e.path);
    }
    if (e.text.len > 0) {
        try out.appendSlice(gpa, ",\"text\":");
        try json.quote(out, gpa, e.text);
    }
    try out.appendSlice(gpa, "}\n");
}

/// Which events a session's history takes in.
pub const Scope = struct {
    /// Empty takes everything.
    session: []const u8 = "",
    start_s: i64 = 0,
    /// When the session was last known to be alive.
    last_s: i64 = 0,
    /// Quiet for this long, and what follows is another day's work.
    gap_s: i64 = 0,
};

/// The events in `scope`, oldest first. A line that will not parse is skipped:
/// a torn write must not cost the reader the rest. An event that hands over the
/// one before it replaces it, so one thing said is one event.
pub fn read(arena: Allocator, bytes: []const u8, scope: Scope) Allocator.Error![]Event {
    var out: std.ArrayList(Event) = .empty;
    var alive_s = scope.last_s;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (!std.mem.endsWith(u8, line, "}")) continue;
        const kind = std.meta.stringToEnum(Kind, json.string(line, "\"kind\":") orelse continue) orelse continue;
        const when = std.math.cast(i64, json.number(line, "\"when\":") orelse continue) orelse continue;
        const session = json.string(line, "\"session\":") orelse "";
        if (scope.session.len > 0) {
            if (session.len > 0) {
                if (!std.mem.eql(u8, session, scope.session)) continue;
            } else if (when < scope.start_s or when -| alive_s >= scope.gap_s) continue;
        }
        alive_s = @max(alive_s, when);

        const e: Event = .{
            .kind = kind,
            .when_s = when,
            .path = try text(arena, line, "\"path\":"),
            .line = number(u32, line, "\"line\":"),
            .turn = number(u32, line, "\"turn\":"),
            .id = number(u32, line, "\"id\":"),
            .session = try arena.dupe(u8, session),
            .pr = number(u32, line, "\"pr\":"),
            .text = try text(arena, line, "\"text\":"),
        };
        while (out.items.len > 0 and handedOver(out.getLast(), e)) _ = out.pop();
        try out.append(arena, e);
    }
    return out.items;
}

/// Whether `next` is `e` on its way to the agent: a comment saved and sent with
/// one key, or a copy that then found its pane.
fn handedOver(e: Event, next: Event) bool {
    return switch (e.kind) {
        .comment => (next.kind == .sent or next.kind == .copied) and
            e.id != 0 and e.id == next.id and next.when_s - e.when_s <= 2,
        .copied => next.kind == .sent and next.when_s - e.when_s <= 60 and std.mem.eql(u8, e.text, next.text),
        else => false,
    };
}

fn number(comptime T: type, line: []const u8, key: []const u8) T {
    return std.math.lossyCast(T, json.number(line, key) orelse 0);
}

fn text(arena: Allocator, line: []const u8, key: []const u8) Allocator.Error![]const u8 {
    const raw = json.string(line, key) orelse return "";
    return json.unquote(try arena.alloc(u8, raw.len), raw);
}

/// What to keep of a file past `max`: the newest half, from a line start.
/// Null when it is not past it.
pub fn trimmed(bytes: []const u8, max: usize) ?[]const u8 {
    if (bytes.len <= max) return null;
    const from = bytes.len - max / 2 - 1;
    const nl = std.mem.indexOfScalarPos(u8, bytes, from, '\n') orelse return "";
    return bytes[nl + 1 ..];
}

const testing = std.testing;

test "an event reads back as it was written" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const events = [_]Event{
        .{ .kind = .comment, .when_s = 100, .path = "src/a \"b\".zig", .line = 47, .id = 5, .session = "100-ab", .pr = 63, .text = "why?\n\t\"path\":\"x\" \\" },
        .{ .kind = .sent, .when_s = 101, .text = "look at src/a.zig:47" },
        .{ .kind = .restored, .when_s = 102, .path = "src/a.zig", .turn = 3 },
    };
    var out: std.ArrayList(u8) = .empty;
    for (events) |e| try write(&out, arena, e);

    try testing.expectEqualDeep(@as([]const Event, &events), try read(arena, out.items, .{}));
}

test "a torn or foreign line costs only itself" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try read(arena_state.allocator(),
        \\{"when":1,"kind":"sent","text":"one"}
        \\{"when":2,"kind":"sent","text":"tw
        \\{"when":3,"kind":"from the future"}
        \\not json
        \\{"when":18446744073709551616,"kind":"sent","text":"no such time"}
        \\{"when":4,"kind":"sent","text":"four"}
        \\
    , .{});
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("four", got[1].text);
}

test "one thing said is one event, and two things are two" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try read(arena_state.allocator(),
        \\{"when":10,"kind":"comment","id":1,"line":9,"path":"a.zig","text":"never backs off"}
        \\{"when":11,"kind":"copied","id":1,"text":"a.zig:9 never backs off"}
        \\{"when":15,"kind":"sent","text":"a.zig:9 never backs off"}
        \\{"when":20,"kind":"comment","id":2,"line":3,"path":"a.zig","text":"why?"}
        \\{"when":21,"kind":"sent","text":"why? is the build slow"}
        \\{"when":60,"kind":"sent","id":2,"text":"a.zig:3 why?"}
        \\{"when":70,"kind":"copied","text":"go on"}
        \\{"when":900,"kind":"sent","text":"go on"}
        \\
    , .{});
    try testing.expectEqual(@as(usize, 6), got.len);
    for (got, [_]Kind{ .sent, .comment, .sent, .sent, .copied, .sent }) |e, kind| try testing.expectEqual(kind, e.kind);
}

test "a session keeps its own events, and a later day's review is not one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try read(arena_state.allocator(),
        \\{"when":50,"kind":"sent","text":"before it began"}
        \\{"when":100,"kind":"sent","session":"100-a","text":"in it"}
        \\{"when":150,"kind":"sent","session":"90-b","text":"another pane's"}
        \\{"when":240,"kind":"sent","pr":63,"text":"a pull request, soon after"}
        \\{"when":330,"kind":"sent","pr":63,"text":"and still going"}
        \\{"when":900,"kind":"sent","pr":63,"text":"days later"}
        \\{"when":990,"kind":"sent","session":"100-a","text":"a long quiet session"}
        \\
    , .{ .session = "100-a", .start_s = 100, .last_s = 200, .gap_s = 100 });
    try testing.expectEqual(@as(usize, 4), got.len);
    for (got, [_]i64{ 100, 240, 330, 990 }) |e, when| try testing.expectEqual(when, e.when_s);
}

test "trimming keeps the newest whole lines" {
    try testing.expectEqual(@as(?[]const u8, null), trimmed("aaa\nbbb\n", 8));
    try testing.expectEqualStrings("ccc\n", trimmed("aaa\nbbb\nccc\n", 10).?);
    try testing.expectEqualStrings("", trimmed("one endless line", 4).?);
}
