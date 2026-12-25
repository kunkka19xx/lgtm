// SPDX-License-Identifier: Apache-2.0
//
// The little JSON the `.lgtm/` files need: one flat object per line, written
// and read by this tool alone. A key is passed quoted and with its colon, as
// `"path":`, which cannot occur inside a value because the quotes there are
// escaped.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Appends `text` as a string literal.
pub fn quote(out: *std.ArrayList(u8), gpa: Allocator, text: []const u8) Allocator.Error!void {
    try out.append(gpa, '"');
    for (text) |ch| switch (ch) {
        '"' => try out.appendSlice(gpa, "\\\""),
        '\\' => try out.appendSlice(gpa, "\\\\"),
        '\n' => try out.appendSlice(gpa, "\\n"),
        '\r' => try out.appendSlice(gpa, "\\r"),
        '\t' => try out.appendSlice(gpa, "\\t"),
        else => try out.append(gpa, ch),
    };
    try out.append(gpa, '"');
}

/// The raw, still-escaped bytes between the quotes after `key`.
pub fn string(line: []const u8, key: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, line, key) orelse return null;
    var i = at + key.len;
    if (i >= line.len or line[i] != '"') return null;
    i += 1;
    const from = i;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\') {
            i += 1;
            continue;
        }
        if (line[i] == '"') return line[from..i];
    }
    return null;
}

/// What `string` found, unescaped into `buf`. No longer than `text`.
pub fn unquote(buf: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < buf.len) : (i += 1) {
        if (text[i] != '\\' or i + 1 >= text.len) {
            buf[n] = text[i];
            n += 1;
            continue;
        }
        i += 1;
        buf[n] = switch (text[i]) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            else => text[i],
        };
        n += 1;
    }
    return buf[0..n];
}

/// The unsigned number after `key`, or null when it does not fit.
pub fn number(line: []const u8, key: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, line, key) orelse return null;
    var i = at + key.len;
    var v: u64 = 0;
    var any = false;
    while (i < line.len and line[i] >= '0' and line[i] <= '9') : (i += 1) {
        v = std.math.mul(u64, v, 10) catch return null;
        v = std.math.add(u64, v, line[i] - '0') catch return null;
        any = true;
    }
    return if (any) v else null;
}

const testing = std.testing;

test "a string survives the trip, and cannot pose as a key" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const value = "a \"line\":7 \\ and\n\ttwo";
    try out.appendSlice(testing.allocator, "{\"text\":");
    try quote(&out, testing.allocator, value);
    try out.appendSlice(testing.allocator, ",\"line\":47}");

    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(value, unquote(&buf, string(out.items, "\"text\":").?));
    try testing.expectEqual(@as(?u64, 47), number(out.items, "\"line\":"));
    try testing.expectEqual(@as(?u64, null), number(out.items, "\"span\":"));
    try testing.expectEqual(@as(?u64, std.math.maxInt(u64)), number("18446744073709551615", ""));
    try testing.expectEqual(@as(?u64, null), number("18446744073709551616", ""));
}
