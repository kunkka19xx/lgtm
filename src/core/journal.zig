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
    /// The pull request being read, or zero for the working tree.
    pr: u32 = 0,
    text: []const u8 = "",
};

pub fn write(out: *std.ArrayList(u8), gpa: Allocator, e: Event) Allocator.Error!void {
    try out.print(gpa, "{{\"when\":{d},\"kind\":\"{t}\"", .{ @max(e.when_s, 0), e.kind });
    if (e.pr != 0) try out.print(gpa, ",\"pr\":{d}", .{e.pr});
    if (e.turn != 0) try out.print(gpa, ",\"turn\":{d}", .{e.turn});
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

/// Every event at or after `since_s`, oldest first. A line that will not parse
/// is skipped: a torn write must not cost the reader the rest. A remark saved
/// and sent with one key was written twice and reads back once, as the send.
pub fn read(arena: Allocator, bytes: []const u8, since_s: i64) Allocator.Error![]Event {
    var out: std.ArrayList(Event) = .empty;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (!std.mem.endsWith(u8, line, "}")) continue;
        const kind = std.meta.stringToEnum(Kind, json.string(line, "\"kind\":") orelse continue) orelse continue;
        const when = number(i64, line, "\"when\":");
        if (when < since_s) continue;
        const e: Event = .{
            .kind = kind,
            .when_s = when,
            .path = try text(arena, line, "\"path\":"),
            .line = number(u32, line, "\"line\":"),
            .turn = number(u32, line, "\"turn\":"),
            .pr = number(u32, line, "\"pr\":"),
            .text = try text(arena, line, "\"text\":"),
        };
        if (out.items.len > 0 and handedOver(out.getLast(), e)) _ = out.pop();
        try out.append(arena, e);
    }
    return out.items;
}

/// Whether `next` is the remark `e` on its way to the agent.
fn handedOver(e: Event, next: Event) bool {
    if (e.kind != .comment or (next.kind != .sent and next.kind != .copied)) return false;
    if (next.when_s - e.when_s > 2) return false;
    const first = std.mem.sliceTo(e.text, '\n');
    return first.len > 0 and std.mem.indexOf(u8, next.text, first) != null;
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
    const from = bytes.len - max / 2;
    const nl = std.mem.indexOfScalarPos(u8, bytes, from, '\n') orelse return "";
    return bytes[nl + 1 ..];
}

const testing = std.testing;

test "an event reads back as it was written" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const events = [_]Event{
        .{ .kind = .comment, .when_s = 100, .path = "src/a \"b\".zig", .line = 47, .pr = 63, .text = "why?\n\t\"path\":\"x\" \\" },
        .{ .kind = .sent, .when_s = 101, .text = "look at src/a.zig:47" },
        .{ .kind = .restored, .when_s = 102, .path = "src/a.zig", .turn = 3 },
    };
    var out: std.ArrayList(u8) = .empty;
    for (events) |e| try write(&out, arena, e);

    try testing.expectEqualDeep(@as([]const Event, &events), try read(arena, out.items, 0));
    try testing.expectEqual(@as(usize, 2), (try read(arena, out.items, 101)).len);
}

test "a torn or foreign line costs only itself" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try read(arena_state.allocator(),
        \\{"when":1,"kind":"sent","text":"one"}
        \\{"when":2,"kind":"sent","text":"tw
        \\{"when":3,"kind":"from the future"}
        \\not json
        \\{"when":4,"kind":"sent","text":"four"}
        \\
    , 0);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("four", got[1].text);
}

test "a remark saved and sent in one key is one event" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try read(arena_state.allocator(),
        \\{"when":10,"kind":"comment","line":9,"path":"a.zig","text":"never backs off\nat all"}
        \\{"when":11,"kind":"sent","text":"a.zig:9 never backs off at all"}
        \\{"when":20,"kind":"comment","line":3,"path":"a.zig","text":"why?"}
        \\{"when":60,"kind":"sent","text":"why?"}
        \\
    , 0);
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqual(Kind.sent, got[0].kind);
}

test "trimming keeps the newest whole lines" {
    try testing.expectEqual(@as(?[]const u8, null), trimmed("aaa\nbbb\n", 8));
    try testing.expectEqualStrings("ccc\n", trimmed("aaa\nbbb\nccc\n", 10).?);
    try testing.expectEqualStrings("", trimmed("one endless line", 4).?);
}
