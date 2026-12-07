// SPDX-License-Identifier: Apache-2.0
//
// The issue list: what is open on the forge, read beside the list, and Enter
// hands one to the agent as a single line. The call itself rides the worker
// `ui/pr.zig` already runs for pull requests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const i18n = @import("../i18n/i18n.zig");

const App = @import("app.zig").App;
const finder_mod = @import("finder.zig");
const pr_mod = @import("pr.zig");
const forge = @import("../core/forge.zig");
const template = @import("../bridge/template.zig");

/// `<Space>li`, `:issues [all]`.
pub fn openList(app: *App, all: bool) void {
    if (app.mode == .finder) return finder_mod.closeFiles(app);
    pr_mod.ask(app, .{ .issues = all });
}

/// `:issues` takes nothing, or `all` for the closed ones too.
pub fn command(app: *App, arg: []const u8) void {
    if (arg.len == 0) return openList(app, false);
    if (std.mem.eql(u8, arg, "all")) return openList(app, true);
    app.notice.set("issues takes all or nothing, not {s}", .{arg});
}

/// What the worker brought back, copied into the pick arena because the job's
/// dies with it.
pub fn adopt(app: *App, rows: []const forge.Issue, all: bool) Allocator.Error!void {
    if (rows.len == 0) {
        if (all) app.notice.set("no issues", .{}) else app.notice.set("no open issues", .{});
        return;
    }
    app.pick_list.clearRetainingCapacity();
    app.issue_rows.clearRetainingCapacity();
    _ = app.pick_arena.reset(.retain_capacity);
    const into = app.pick_arena.allocator();
    try show(app, into, try pr_mod.keepRows(forge.Issue, into, rows), all);
}

pub fn show(app: *App, arena: Allocator, rows: []const forge.Issue, all: bool) Allocator.Error!void {
    app.files_purpose = .issues;

    const lead: pr_mod.Lead = try .of(app, arena, rows);
    const panel = finder_mod.previews(app);
    for (rows, 0..) |r, i| {
        var label: std.ArrayList(u8) = .empty;
        try lead.write(arena, &label, i, r);
        try label.print(arena, "  {s}", .{r.title});

        var detail: std.ArrayList(u8) = .empty;
        try detail.appendSlice(arena, i18n.word(r.status()));
        if (r.author.len > 0) try detail.print(arena, "  {s}", .{r.author});
        if (r.labels.len > 0) try detail.print(arena, "  {s}", .{r.labels});

        try app.issue_rows.append(app.gpa, r);
        try app.pick_list.append(app.gpa, .{
            .path = label.items,
            .added = 0,
            .removed = 0,
            .in_review = false,
            .plain = true,
            // A label and an author find a row even when neither is drawn.
            .filter = try std.fmt.allocPrint(arena, "{s}  {s}  {s}", .{ label.items, r.labels, r.author }),
            .detail = if (panel) detail.items else "",
            .preview = if (panel) (if (r.body.len > 0) r.body else i18n.t("no description")) else "",
            .key = r.number,
        });
    }

    finder_mod.show(app, .{
        .title = if (all) i18n.t(" issues ") else i18n.t(" open issues "),
        .keys = pr_mod.listKeys(app, arena),
        .gutter = false,
    });
}

/// `<CR>` in the list: the issue as one line in the agent's input, which is
/// where the reader says what to do about it.
pub fn pick(app: *App, at: ?u32) Allocator.Error!void {
    const i = at orelse return finder_mod.closeFiles(app);
    if (i >= app.issue_rows.items.len) return finder_mod.closeFiles(app);
    const r = app.issue_rows.items[i];

    var num: [10]u8 = undefined;
    app.outgoing.clearRetainingCapacity();
    try template.render(app.gpa, &app.outgoing, app.templates.ref_issue, &.{
        .{ .name = "number", .value = std.fmt.bufPrint(&num, "{d}", .{r.number}) catch "" },
        .{ .name = "title", .value = r.title },
        .{ .name = "url", .value = r.url },
    });
    app.want_send = .send;
    finder_mod.closeFiles(app);
}

const testing = std.testing;
const app_mod = @import("app.zig");
const event = @import("../core/event.zig");

fn row(number: u32, state: []const u8, author: []const u8, title: []const u8) forge.Issue {
    return .{ .number = number, .state = state, .author = author, .title = title };
}

fn showRows(fx: *app_mod.Fixture, rows: []const forge.Issue, all: bool) !void {
    fx.app.pick_list.clearRetainingCapacity();
    fx.app.issue_rows.clearRetainingCapacity();
    _ = fx.app.pick_arena.reset(.retain_capacity);
    try show(&fx.app, fx.app.pick_arena.allocator(), rows, all);
}

test "an issue row is a number and a title, and columns appear only when rows differ" {
    var fx = try app_mod.Fixture.init(testing.allocator);
    defer fx.deinit();

    var same = [_]forge.Issue{
        row(59, "OPEN", "kunkka19xx", "View issues list"),
        row(3, "OPEN", "kunkka19xx", "Testing"),
    };
    same[0].labels = "enhancement";
    same[0].body = "a body\nof two lines";
    try showRows(fx, &same, false);
    try testing.expectEqual(event.Mode.finder, fx.app.mode);
    try testing.expectEqual(@TypeOf(fx.app.files_purpose).issues, fx.app.files_purpose);
    const items = fx.app.pick_list.items;
    try testing.expectEqualStrings("#59  View issues list", items[0].path);
    try testing.expectEqualStrings("#3   Testing", items[1].path);
    try testing.expectEqual(@as(?u32, 59), items[0].key);
    try testing.expectEqualStrings("open  kunkka19xx  enhancement", items[0].detail);
    try testing.expectEqualStrings("a body\nof two lines", items[0].preview);
    try testing.expectEqualStrings("no description", items[1].preview);
    // A label filters a row that does not draw it.
    try testing.expect(std.mem.indexOf(u8, items[0].filter, "enhancement") != null);

    const mixed = [_]forge.Issue{
        row(59, "OPEN", "kunkka19xx", "View issues list"),
        row(36, "CLOSED", "someone", "Commits as turns"),
    };
    try showRows(fx, &mixed, true);
    try testing.expectEqualStrings("#59  open    kunkka19xx  View issues list", fx.app.pick_list.items[0].path);
    try testing.expectEqualStrings("#36  closed  someone     Commits as turns", fx.app.pick_list.items[1].path);
}

test "picking an issue arms one line for the agent" {
    var fx = try app_mod.Fixture.init(testing.allocator);
    defer fx.deinit();

    var rows = [_]forge.Issue{row(59, "OPEN", "me", "View issues list")};
    rows[0].url = "https://github.com/o/r/issues/59";
    try showRows(fx, &rows, false);

    try pick(&fx.app, 5);
    try testing.expectEqual(event.Mode.normal, fx.app.mode);
    try testing.expect(fx.app.want_send == null);

    try showRows(fx, &rows, false);
    try pick(&fx.app, 0);
    try testing.expectEqual(event.Mode.normal, fx.app.mode);
    try testing.expectEqual(@as(?App.Delivery, .send), fx.app.want_send);
    try testing.expectEqualStrings("issue #59: View issues list", fx.app.outgoing.items);
}

test "the browser key asks for the selected row by number" {
    var fx = try app_mod.Fixture.init(testing.allocator);
    defer fx.deinit();
    const rows = [_]forge.Issue{ row(59, "OPEN", "me", "first"), row(27, "OPEN", "me", "second") };
    try showRows(fx, &rows, false);
    try testing.expectEqualStrings("browser", fx.app.file_list.extra_keys[0].desc);

    pr_mod.browse(&fx.app);
    try testing.expectEqual(@as(u32, 59), fx.app.pr.want.?.browse);
    // Still choosing.
    try testing.expectEqual(event.Mode.finder, fx.app.mode);
}

test "no issues is a notice, not an empty list" {
    var fx = try app_mod.Fixture.init(testing.allocator);
    defer fx.deinit();
    try adopt(&fx.app, &.{}, false);
    try testing.expectEqual(event.Mode.normal, fx.app.mode);
    try testing.expect(std.mem.indexOf(u8, fx.app.notice.text(), "no open issues") != null);
}
