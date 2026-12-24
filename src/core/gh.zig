// SPDX-License-Identifier: Apache-2.0
//
// GitHub, through the `gh` CLI.
//
// The same decision `core/git.zig` makes about libgit2: shell out rather than
// link a client. `gh` owns authentication, enterprise hosts and rate limits,
// and nothing here learns what a token is.
//
// Tab-separated output from `--template`, not JSON, so a title containing a
// quote costs nothing to read back and there is no parser to get it wrong.
// The shape `bridge/tmux.zig` gets from `-F`.
//
// Resolving is all this does: a pull request is two refs, and the existing
// two-tree review reads it from there with no help from GitHub.

const std = @import("std");
const Allocator = std.mem.Allocator;

const comments = @import("comments.zig");
const json = @import("json.zig");
const diff = @import("diff.zig");
const hunk = @import("hunk.zig");
const git = @import("git.zig");
const forge = @import("forge.zig");
const proc = @import("../io/proc.zig");

/// Bounds a `gh` that has gone wrong, not a title that is long.
const view_output_max = 64 << 10;
/// The same, for a page of requests rather than one.
const list_output_max = 256 << 10;

/// How many requests a list asks for. Past this a reader filters by name or
/// types the number; a picker is for choosing, not for browsing a year.
pub const list_limit = 50;

/// The types and errors are the forge-neutral ones: everything below produces
/// them from `gh`'s output, and nothing above `core/` knows which forge it got
/// them from. See `core/forge.zig`.
pub const Error = forge.Error;
pub const ResolveError = forge.ResolveError;
pub const Pr = forge.Pr;
pub const Issue = forge.Issue;
pub const Refs = forge.Refs;
pub const Remark = forge.Remark;
pub const Event = forge.Event;

/// GitHub, as the interface. The one place this file names itself.
pub const github: forge.Forge = .{
    .name = "github",
    .resolve = resolve,
    .refsOf = refsOf,
    .list = list,
    .issues = issues,
    .browse = browse,
    .remarks = remarks,
    .viewer = viewer,
    .post = post,
    .amend = amend,
    .reply = reply,
    .drop = drop,
    .reviewBody = reviewBody,
};

/// Runs `gh` and folds every way it can go wrong into the two errors above,
/// in one place: a deadline that fired and a missing `gh` are different facts.
fn call(gpa: Allocator, io: std.Io, argv: []const []const u8, max_output: usize) Error!proc.Output {
    const out = proc.runWithin(gpa, io, argv, max_output, proc.network_timeout) catch |err| return switch (err) {
        error.Timeout => error.TimedOut,
        else => error.Failed,
    };
    errdefer out.deinit(gpa);
    if (out.exit_code != 0) return error.Failed;
    return out;
}

/// The same, for the calls that hand `gh` a JSON body on stdin.
fn callWithInput(
    gpa: Allocator,
    io: std.Io,
    argv: []const []const u8,
    payload: []const u8,
    max_output: usize,
) Error!proc.Output {
    const out = proc.runWithInputWithin(gpa, io, argv, payload, max_output, proc.network_timeout) catch |err| return switch (err) {
        error.Timeout => error.TimedOut,
        else => error.Failed,
    };
    errdefer out.deinit(gpa);
    if (out.exit_code != 0) return error.Failed;
    return out;
}

const fields = "number,state,baseRefName,baseRefOid,headRefOid,url,isDraft,author,additions,deletions,title";
const row_template = "{{.number}}\t{{.state}}\t{{.baseRefName}}\t{{.baseRefOid}}\t{{.headRefOid}}\t{{.url}}\t{{.isDraft}}\t{{.author.login}}\t{{.additions}}\t{{.deletions}}\t{{.title}}";
const list_template = "{{range .}}" ++ row_template ++ "\n{{end}}";

/// Without a number `gh` answers for the current branch, which is the common
/// case: the branch is checked out because the agent just pushed it.
pub fn viewArgv(arena: Allocator, number: ?u32) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "gh", "pr", "view" });
    if (number) |n| try argv.append(arena, try std.fmt.allocPrint(arena, "{d}", .{n}));
    try argv.appendSlice(arena, &.{ "--json", fields, "--template", row_template });
    return argv.toOwnedSlice(arena);
}

/// `all` takes in merged and closed ones. Open by default: a review is
/// usually of something not merged yet, and the closed ones only ever
/// outnumber them.
///
/// The same fields a single view asks for, so a row the reader picks is
/// already the two refs and needs no second round trip.
pub fn listArgv(arena: Allocator, all: bool) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{
        "gh",                                        "pr",
        "list",                                      "--state",
        if (all) "all" else "open",                  "--limit",
        std.fmt.comptimePrint("{d}", .{list_limit}), "--json",
        fields,                                      "--template",
        list_template,
    });
}

/// One line, six fields. Null when it is not: a `gh` too old to know a field
/// prints the template back unexpanded rather than failing, so the shape is
/// checked and not the exit code alone.
pub fn parseView(text: []const u8) ?Pr {
    const line = std.mem.trimEnd(u8, std.mem.trimEnd(u8, text, "\n"), "\r");
    var it = std.mem.splitScalar(u8, line, '\t');
    const number = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const state = it.next() orelse return null;
    const base_ref = it.next() orelse return null;
    const base_oid = it.next() orelse return null;
    const head_oid = it.next() orelse return null;
    const url = it.next() orelse return null;
    const draft = it.next() orelse return null;
    const author = it.next() orelse return null;
    const added = it.next() orelse return null;
    const removed = it.next() orelse return null;
    if (base_ref.len == 0 or base_oid.len == 0 or head_oid.len == 0) return null;
    // The title takes the rest: it is a person's sentence, tabs and all.
    return .{
        .number = number,
        .state = state,
        .base_ref = base_ref,
        .base_oid = base_oid,
        .head_oid = head_oid,
        .url = url,
        .draft = std.mem.eql(u8, draft, "true"),
        .author = author,
        // A view of one request answers with counts; a template gh cannot
        // expand prints itself back, and a row is still worth listing.
        .added = std.fmt.parseInt(u32, added, 10) catch 0,
        .removed = std.fmt.parseInt(u32, removed, 10) catch 0,
        .title = it.rest(),
    };
}

/// One row per line, and a line that does not parse is skipped rather than
/// failing the list: one malformed request should not hide the rest.
pub fn parseList(arena: Allocator, text: []const u8) Allocator.Error![]Pr {
    var out: std.ArrayList(Pr) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const row = std.mem.trimEnd(u8, line, "\r");
        if (row.len == 0) continue;
        try out.append(arena, parseView(row) orelse continue);
    }
    return out.toOwnedSlice(arena);
}

pub fn view(gpa: Allocator, arena: Allocator, io: std.Io, number: ?u32) Error!Pr {
    const argv = try viewArgv(arena, number);
    const out = try call(gpa, io, argv, view_output_max);
    defer out.deinit(gpa);
    return parseView(try arena.dupe(u8, out.stdout)) orelse error.Failed;
}

/// The two path segments before `/pull/`. Extracts rather than validates: a
/// malformed address matches no remote and the caller falls back to `origin`,
/// so a stricter parse buys nothing.
///
/// Taken from the URL that came back with everything else rather than asked
/// for separately: it is the same round trip, and the alternative is a second
/// call to learn something already on screen.
pub fn ownerRepo(url: []const u8) ?[]const u8 {
    const marker = "/pull/";
    const cut = std.mem.lastIndexOf(u8, url, marker) orelse return null;
    const head = url[0..cut];
    // The two path segments before `/pull/`, whatever host preceded them.
    const repo_at = std.mem.lastIndexOfScalar(u8, head, '/') orelse return null;
    const owner_at = std.mem.lastIndexOfScalar(u8, head[0..repo_at], '/') orelse return null;
    const name = head[owner_at + 1 ..];
    return if (name.len > 1) name else null;
}

/// Where a forge puts a request's head. Spelled here and not in `core/git.zig`
/// because it is a forge's convention, not git's.
///
/// It is on the repository the request is *against*, so a fork never has to
/// become a remote - and it is why this is a fetch rather than
/// `gh pr checkout`, which would move the reader's working tree.
fn pullRef(arena: Allocator, number: u32) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "pull/{d}/head", .{number});
}

pub fn list(gpa: Allocator, arena: Allocator, io: std.Io, all: bool) Error![]Pr {
    const argv = try listArgv(arena, all);
    const out = try call(gpa, io, argv, list_output_max);
    defer out.deinit(gpa);
    return parseList(arena, try arena.dupe(u8, out.stdout));
}

/// Fifty bodies, each cut to `issue_body_chars`, with room for multibyte text.
const issues_output_max = 1 << 20;

/// How much of a body is asked for. The panel beside the list shows about
/// twenty rows of it, and the agent reads the rest from the forge itself.
const issue_body_chars = 2000;

/// `@tsv` for the reason `remark_query` uses it: a body is many lines, and a
/// row has to be one.
const issue_query = ".[] | [(.number|tostring), .state, (.author.login // \"\"), " ++
    "([.labels[].name] | join(\", \")), .url, .title, " ++
    std.fmt.comptimePrint("((.body // \"\")[0:{d}])] | @tsv", .{issue_body_chars});

pub fn issuesArgv(arena: Allocator, all: bool) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{
        "gh",                                        "issue",
        "list",                                      "--state",
        if (all) "all" else "open",                  "--limit",
        std.fmt.comptimePrint("{d}", .{list_limit}), "--json",
        "number,state,author,labels,url,title,body", "--jq",
        issue_query,
    });
}

/// A row that does not parse is skipped, as in `parseList`.
pub fn parseIssues(arena: Allocator, text: []const u8) Allocator.Error![]Issue {
    var out: std.ArrayList(Issue) = .empty;
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |line| {
        const row = std.mem.trimEnd(u8, line, "\r");
        if (row.len == 0) continue;
        var it = std.mem.splitScalar(u8, row, '\t');
        const number = std.fmt.parseInt(u32, it.next() orelse continue, 10) catch continue;
        const state = it.next() orelse continue;
        const author = it.next() orelse continue;
        const labels = it.next() orelse continue;
        const url = it.next() orelse continue;
        const title = try unescapeTsv(arena, it.next() orelse continue);
        try out.append(arena, .{
            .number = number,
            .state = state,
            .author = author,
            .labels = try unescapeTsv(arena, labels),
            .url = url,
            .title = title,
            .body = try unescapeTsv(arena, it.rest()),
        });
    }
    return out.toOwnedSlice(arena);
}

pub fn issues(gpa: Allocator, arena: Allocator, io: std.Io, all: bool) Error![]Issue {
    const argv = try issuesArgv(arena, all);
    const out = try call(gpa, io, argv, issues_output_max);
    defer out.deinit(gpa);
    return parseIssues(arena, try arena.dupe(u8, out.stdout));
}

/// `gh browse` rather than an opener of our own: it knows the host, and which
/// program opens an address on this machine. One number space covers both
/// issues and requests.
pub fn browseArgv(arena: Allocator, number: u32) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "gh", "browse", try std.fmt.allocPrint(arena, "{d}", .{number}) });
}

pub fn browse(gpa: Allocator, arena: Allocator, io: std.Io, number: u32) Error!void {
    const out = try call(gpa, io, try browseArgv(arena, number), view_output_max);
    out.deinit(gpa);
}

/// Number to refs: ask `gh` what the request is, then work the rest out.
pub fn resolve(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    number: ?u32,
) ResolveError!Refs {
    return refsOf(gpa, arena, io, try view(gpa, arena, io, number));
}

/// `git fetch`, with a deadline that fired told apart from a ref that is not
/// there.
///
/// The forge's own `TimedOut` rather than git's `Timeout`, because that is the
/// name the notice is picked by (`ui/pr.zig`): nothing is wrong with the
/// request or the login, and the key is worth pressing again.
fn fetch(gpa: Allocator, io: std.Io, remote: []const u8, ref: []const u8) ResolveError!void {
    git.fetchRef(gpa, io, remote, ref) catch |err| return switch (err) {
        error.Timeout => error.TimedOut,
        else => err,
    };
}

/// A request to the two refs a review reads: make sure the objects are here,
/// then work out the base with git.
///
/// Split from `resolve` because a picked row is already a `Pr`, and asking
/// GitHub again for what is on screen doubles the freeze.
pub fn refsOf(gpa: Allocator, arena: Allocator, io: std.Io, pr: Pr) ResolveError!Refs {
    // Both sides: the base commit is a past tip of its branch, and a stale
    // `origin/main` does not have it.
    //
    // Missing-only is a complete check, not a cheap one: these shas come from
    // GitHub rather than a local ref, so a request that has moved has a head
    // this repository has never seen. An unconditional fetch would catch
    // nothing more.
    const want_head = !git.hasCommit(gpa, io, pr.head_oid);
    const want_base = !git.hasCommit(gpa, io, pr.base_oid);
    if (want_head or want_base) {
        const remote = try git.defaultRemote(gpa, arena, io, ownerRepo(pr.url));
        if (want_head) try fetch(gpa, io, remote, try pullRef(arena, pr.number));
        // The branch first: not every server serves a bare sha. The sha when
        // that fails or misses, which is a stacked request whose base branch
        // was merged and deleted, or force-pushed past the old tip.
        //
        // A deadline is not a missing ref: the second fetch carries a deadline
        // of its own, and a host that is not answering would spend the
        // reader's thirty seconds twice over to reach the same failure.
        if (want_base) {
            fetch(gpa, io, remote, pr.base_ref) catch |err| switch (err) {
                error.OutOfMemory, error.TimedOut => return err,
                else => {},
            };
            if (!git.hasCommit(gpa, io, pr.base_oid)) try fetch(gpa, io, remote, pr.base_oid);
        }
    }

    const base = try git.mergeBase(gpa, arena, io, pr.base_oid, pr.head_oid);

    return .{
        .number = pr.number,
        .repo = ownerRepo(pr.url) orelse "",
        .base = base,
        .target = try arena.dupe(u8, pr.head_oid),
        .label = try std.fmt.allocPrint(arena, "#{d} {s}", .{ pr.number, pr.title }),
    };
}

/// A remark already on the request, by whoever left it.
///
/// The half of a review lgtm could not see. Reading a request without them
/// means writing a remark somebody made yesterday and never knowing.
/// The fields, in the order `parseRemarks` reads them, with the body last so
/// its own tabs stay its own.
///
/// `@tsv` escapes a newline, a tab, a return and a backslash in the field it
/// writes, so a body of any shape survives one line - and `unescapeTsv` puts
/// it back. That is the whole reason the rows can be tab-separated at all.
const remark_query = ".[] | [(.id|tostring), .path, ((.line // .original_line // 0)|tostring), " ++
    "(if .line == null then \"1\" else \"0\" end), .user.login, " ++
    "((.start_line // .original_start_line // 0)|tostring), ((.in_reply_to_id // 0)|tostring), " ++
    "(.created_at // \"\"), (.diff_hunk // \"\"), .body] | @tsv";

/// `gh api repos/{owner}/{repo}/pulls/{n}/comments`
///
/// The inline remarks, not the conversation: these are the ones that carry a
/// path and a line, which is what lets them sit in the gutter beside the
/// reader's own.
pub fn remarksArgv(arena: Allocator, repo: []const u8, number: u32) Allocator.Error![]const []const u8 {
    const path = try std.fmt.allocPrint(arena, "repos/{s}/pulls/{d}/comments", .{ repo, number });
    return arena.dupe([]const u8, &.{ "gh", "api", path, "--paginate", "--jq", remark_query });
}

/// Puts back what `@tsv` escaped. Anything else after a backslash is content:
/// a body full of Zig `\\` lines must survive being read back.
fn unescapeTsv(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\\') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '\\' or i + 1 >= text.len) {
            out.appendAssumeCapacity(text[i]);
            continue;
        }
        i += 1;
        switch (text[i]) {
            'n' => out.appendAssumeCapacity('\n'),
            't' => out.appendAssumeCapacity('\t'),
            // Dropped rather than kept: the forge stores CRLF and every line
            // of every body would otherwise end in a stray return.
            'r' => {},
            '\\' => out.appendAssumeCapacity('\\'),
            else => {
                out.appendAssumeCapacity('\\');
                out.appendAssumeCapacity(text[i]);
            },
        }
    }
    return out.toOwnedSlice(arena);
}

/// `2024-05-01T12:33:21Z` as seconds since the epoch, and zero for anything
/// else - which sorts that remark to the front rather than refusing the
/// import over a date. Seconds rather than text because all anything does
/// with it is compare and subtract.
pub fn parseTime(text: []const u8) i64 {
    if (text.len < 19 or text[4] != '-' or text[7] != '-' or text[10] != 'T') return 0;
    const y = std.fmt.parseInt(i64, text[0..4], 10) catch return 0;
    const mo = std.fmt.parseInt(i64, text[5..7], 10) catch return 0;
    const d = std.fmt.parseInt(i64, text[8..10], 10) catch return 0;
    const h = std.fmt.parseInt(i64, text[11..13], 10) catch return 0;
    const mi = std.fmt.parseInt(i64, text[14..16], 10) catch return 0;
    const sec = std.fmt.parseInt(i64, text[17..19], 10) catch return 0;
    if (mo < 1 or mo > 12 or d < 1 or d > 31) return 0;
    return daysFromCivil(y, mo, d) * std.time.s_per_day + h * 3600 + mi * 60 + sec;
}

/// Days from 1970-01-01 to a civil date, by the shift-the-year-to-March
/// method: the leap day lands at the end, so there is no table and no
/// special case for February.
fn daysFromCivil(y: i64, m: i64, d: i64) i64 {
    const shifted = y - @intFromBool(m <= 2);
    const era = @divFloor(shifted, 400);
    const yoe = shifted - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divTrunc(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub fn parseRemarks(arena: Allocator, text: []const u8) Allocator.Error![]Remark {
    var out: std.ArrayList(Remark) = .empty;
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |row| {
        if (row.len == 0) continue;
        var it = std.mem.splitScalar(u8, row, '\t');
        const id = std.fmt.parseInt(u64, it.next() orelse continue, 10) catch continue;
        const path = it.next() orelse continue;
        const line = std.fmt.parseInt(u32, it.next() orelse continue, 10) catch continue;
        const outdated = std.mem.eql(u8, it.next() orelse continue, "1");
        const author = it.next() orelse continue;
        const start = std.fmt.parseInt(u32, it.next() orelse continue, 10) catch 0;
        const reply_to = std.fmt.parseInt(u64, it.next() orelse continue, 10) catch 0;
        const created = parseTime(it.next() orelse "");
        const code = try unescapeTsv(arena, it.next() orelse "");
        const body = try unescapeTsv(arena, it.rest());
        if (path.len == 0 or body.len == 0) continue;
        try out.append(arena, .{
            .id = id,
            .path = path,
            .line = line,
            // A range only when the forge gave both ends and they agree on
            // which way round they are.
            .span = if (start > 0 and line >= start) line - start + 1 else 1,
            .author = author,
            .body = body,
            .outdated = outdated,
            .reply_to = reply_to,
            .created = created,
            .hunk = code,
        });
    }
    return out.toOwnedSlice(arena);
}

pub fn remarks(gpa: Allocator, arena: Allocator, io: std.Io, repo: []const u8, number: u32) Error![]Remark {
    const argv = try remarksArgv(arena, repo, number);
    const out = try call(gpa, io, argv, list_output_max);
    defer out.deinit(gpa);
    return parseRemarks(arena, try arena.dupe(u8, out.stdout));
}

/// `gh api user --jq .login`
pub fn viewerArgv(arena: Allocator) Allocator.Error![]const []const u8 {
    return arena.dupe([]const u8, &.{ "gh", "api", "user", "--jq", ".login" });
}

/// Who the reader is on the forge. Without it their own remark on the request
/// is indistinguishable from anybody else's, and the two may not do the same
/// things.
pub fn viewer(gpa: Allocator, arena: Allocator, io: std.Io) Error![]const u8 {
    const argv = try viewerArgv(arena);
    const out = try call(gpa, io, argv, view_output_max);
    defer out.deinit(gpa);
    return arena.dupe(u8, std.mem.trim(u8, out.stdout, " \t\r\n"));
}

/// `gh api --method PATCH repos/{owner}/{repo}/pulls/comments/{id} --input -`
pub fn amendArgv(arena: Allocator, repo: []const u8, id: u64) Allocator.Error![]const []const u8 {
    const path = try std.fmt.allocPrint(arena, "repos/{s}/pulls/comments/{d}", .{ repo, id });
    return arena.dupe([]const u8, &.{ "gh", "api", "--method", "PATCH", path, "--input", "-" });
}

/// The new text of a remark the reader already left on the request. The store
/// is not touched until this returns.
pub fn amend(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    repo: []const u8,
    id: u64,
    payload: []const u8,
) Error!void {
    const argv = try amendArgv(arena, repo, id);
    const out = try callWithInput(gpa, io, argv, payload, view_output_max);
    defer out.deinit(gpa);
}

/// `gh api --method DELETE repos/{owner}/{repo}/pulls/comments/{id}`
pub fn dropArgv(arena: Allocator, repo: []const u8, id: u64) Allocator.Error![]const []const u8 {
    const path = try std.fmt.allocPrint(arena, "repos/{s}/pulls/comments/{d}", .{ repo, id });
    return arena.dupe([]const u8, &.{ "gh", "api", "--method", "DELETE", path });
}

/// One remark of the reader's own, off the request. The store keeps it until
/// this returns: a delete that failed must not take the only copy with it.
pub fn drop(gpa: Allocator, arena: Allocator, io: std.Io, repo: []const u8, id: u64) Error!void {
    const argv = try dropArgv(arena, repo, id);
    const out = try call(gpa, io, argv, view_output_max);
    defer out.deinit(gpa);
}

pub fn replyArgv(arena: Allocator, repo: []const u8, number: u32, root: u64) Allocator.Error![]const []const u8 {
    const path = try std.fmt.allocPrint(arena, "repos/{s}/pulls/{d}/comments/{d}/replies", .{ repo, number, root });
    // `--jq` so the answer is the new id and nothing else: it is the only
    // field of the comment the store does not already know.
    return arena.dupe([]const u8, &.{ "gh", "api", "--method", "POST", path, "--input", "-", "--jq", ".id" });
}

/// A message on an existing thread, answering with the id the forge gave it:
/// a reply invisible until the request is reopened reads as one that failed.
pub fn reply(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    repo: []const u8,
    number: u32,
    root: u64,
    payload: []const u8,
) Error!u64 {
    const argv = try replyArgv(arena, repo, number, root);
    const out = try callWithInput(gpa, io, argv, payload, view_output_max);
    defer out.deinit(gpa);
    const text = std.mem.trim(u8, out.stdout, " \t\r\n");
    // Posted by the time this parses, so a surprising answer is a zero -
    // "cannot show it here" - rather than an error.
    return std.fmt.parseInt(u64, text, 10) catch 0;
}

/// Whether a comment can be attached to a line of the diff.
///
/// GitHub takes an inline comment only on a line inside a hunk; anything else
/// is a 422. A remark that cannot be placed is not dropped, it goes into the
/// review body with its file and line, which is hard rule 7 pointed at a
/// second destination.
pub fn inlineable(files: []const diff.FileDiff, path: []const u8, line: u32, span: u32) bool {
    const n = @max(span, 1);
    for (files) |f| {
        if (!std.mem.eql(u8, f.path(), path)) continue;
        // Wholly inside one hunk, not merely touching one: a range across a
        // gap covers lines the diff does not show, and that is a 422.
        for (f.hunks) |h| {
            if (h.overlapsNew(line, n) == n) return true;
        }
        return false;
    }
    return false;
}

/// The review body and its inline comments, as the API wants them.
///
/// One request, so a partial failure cannot happen: either the whole review
/// lands or none of it does.
pub fn reviewBody(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    store: *const comments.Store,
    files: []const diff.FileDiff,
    event: Event,
    note: []const u8,
    /// Filled with the ids that went inline or into the body, so the caller
    /// can mark exactly what was handed over.
    ids: *std.ArrayList(u32),
) Allocator.Error!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    if (note.len > 0) try body.appendSlice(gpa, note);

    var inlines: std.ArrayList(u8) = .empty;
    defer inlines.deinit(gpa);

    for (store.items()) |n| {
        if (n.posted) continue;
        try ids.append(gpa, n.id);

        if (n.state != .stale and inlineable(files, n.path, n.line, n.span)) {
            if (inlines.items.len > 0) try inlines.append(gpa, ',');
            try inlines.appendSlice(gpa, "{\"path\":");
            try json.quote(&inlines, gpa, n.path);
            // Both ends, which is what a multi-line `suggestion` replaces:
            // three lines out needs three lines in.
            if (n.span > 1) try inlines.print(gpa, ",\"start_line\":{d},\"start_side\":\"RIGHT\"", .{n.line});
            // Always the right-hand side. A comment on removed code hangs on
            // the nearest surviving line and no old line number is kept, so
            // `LEFT` has nothing to anchor to; the body below says what it was
            // about instead.
            try inlines.print(gpa, ",\"line\":{d},\"side\":\"RIGHT\",\"body\":", .{n.end()});
            try json.quote(&inlines, gpa, n.body);
            try inlines.append(gpa, '}');
            continue;
        }

        // Not placeable: stale, or anchored outside every hunk.
        if (body.items.len > 0) try body.appendSlice(gpa, "\n\n");
        if (n.span > 1) {
            try body.print(gpa, "**{s}:{d}-{d}**", .{ n.path, n.line, n.end() });
        } else {
            try body.print(gpa, "**{s}:{d}**", .{ n.path, n.line });
        }
        if (n.state == .stale) try body.appendSlice(gpa, " _(the line this was written against has gone)_");
        if (n.about_removed) try body.appendSlice(gpa, " _(about code removed here)_");
        try body.appendSlice(gpa, "\n\n");
        try body.appendSlice(gpa, n.body);
    }

    try out.appendSlice(gpa, "{\"event\":\"");
    try out.appendSlice(gpa, event.wire());
    try out.appendSlice(gpa, "\",\"body\":");
    try json.quote(out, gpa, body.items);
    try out.appendSlice(gpa, ",\"comments\":[");
    try out.appendSlice(gpa, inlines.items);
    try out.appendSlice(gpa, "]}");
}

/// `gh api repos/{owner}/{repo}/pulls/{n}/reviews --input -`
pub fn postArgv(arena: Allocator, repo: []const u8, number: u32) Allocator.Error![]const []const u8 {
    const path = try std.fmt.allocPrint(arena, "repos/{s}/pulls/{d}/reviews", .{ repo, number });
    return arena.dupe([]const u8, &.{ "gh", "api", "--method", "POST", path, "--input", "-" });
}

pub fn post(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    repo: []const u8,
    number: u32,
    payload: []const u8,
) Error!void {
    const argv = try postArgv(arena, repo, number);
    const out = try callWithInput(gpa, io, argv, payload, view_output_max);
    defer out.deinit(gpa);
}

const testing = std.testing;

test "a delete names the one comment and the method that removes it" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();

    const argv = try dropArgv(a.allocator(), "o/r", 4242);
    try testing.expectEqualStrings("DELETE", argv[3]);
    // The comment's own endpoint, not the request's collection: the number
    // the reader sees is the request, and this is keyed on the remark.
    try testing.expectEqualStrings("repos/o/r/pulls/comments/4242", argv[4]);
}

test "a resolve names the pull request or the current branch's" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    const numbered = try viewArgv(arena, 13);
    try testing.expectEqualStrings("13", numbered[3]);
    try testing.expectEqualStrings("--json", numbered[4]);

    // Without one, `gh` answers for the branch that is checked out.
    const bare = try viewArgv(arena, null);
    try testing.expectEqualStrings("--json", bare[3]);
}

test "a view parses into two refs and a title" {
    const pr = parseView("13\tMERGED\tmain\tbe94b77\tc7143ba\thttps://github.com/o/r/pull/13\tfalse\tkunkka19xx\t112\t11\tfeat: syntax highlight for json\n").?;
    try testing.expectEqual(@as(u32, 13), pr.number);
    try testing.expectEqualStrings("MERGED", pr.state);
    try testing.expectEqualStrings("main", pr.base_ref);
    // A commit, not a branch name: see `Pr.base_oid`.
    try testing.expectEqualStrings("be94b77", pr.base_oid);
    try testing.expectEqualStrings("c7143ba", pr.head_oid);
    try testing.expectEqualStrings("kunkka19xx", pr.author);
    try testing.expect(!pr.draft);
    try testing.expectEqualStrings("feat: syntax highlight for json", pr.title);

    // A title is a person's sentence: a tab in it is theirs, not a field.
    const tabbed = parseView("1\tOPEN\tmain\tdef\tabc\thttps://github.com/o/r/pull/1\tfalse\tme\t1\t0\tfix:\tthe thing").?;
    try testing.expectEqualStrings("fix:\tthe thing", tabbed.title);
}

test "a list is rows of the same shape, and a bad one costs only itself" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    const rows = try parseList(arena, "19\tOPEN\tmain\t054ef14\t13623ca\thttps://github.com/o/r/pull/19\ttrue\tkunkka19xx\t112\t11\tfeat: posting\n" ++
        "\n" ++
        "nonsense\n" ++
        "17\tMERGED\tmain\t4c5c96e\ta82d63c\thttps://github.com/o/r/pull/17\tfalse\tsomeone\t9\t3\tfeat: PR review\n");
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqual(@as(u32, 19), rows[0].number);
    // A draft is open to the forge and its own state to a reader.
    try testing.expectEqualStrings("draft", rows[0].status());
    try testing.expectEqualStrings("merged", rows[1].status());
    // The refs come with the row, so picking one asks GitHub nothing more.
    try testing.expectEqualStrings("13623ca", rows[0].head_oid);
    // How big the read is, drawn as the file list draws a file's.
    try testing.expectEqual(@as(u32, 112), rows[0].added);
}

test "issues come back one per row, body and all" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        "59\tOPEN\tkunkka19xx\tbug, help wanted\thttps://github.com/o/r/issues/59\tView issues list\tA few things\\r\\n\\n- one\\tand a tab\n" ++
        "not a row\n" ++
        "3\tCLOSED\tsomeone\t\thttps://github.com/o/r/issues/3\tNo body\t\n";
    const rows = try parseIssues(arena, text);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqual(@as(u32, 59), rows[0].number);
    try testing.expectEqualStrings("open", rows[0].status());
    try testing.expectEqualStrings("bug, help wanted", rows[0].labels);
    try testing.expectEqualStrings("View issues list", rows[0].title);
    try testing.expectEqualStrings("A few things\n\n- one\tand a tab", rows[0].body);
    try testing.expectEqualStrings("closed", rows[1].status());
    try testing.expectEqualStrings("", rows[1].labels);
    try testing.expectEqualStrings("", rows[1].body);
}

test "an issue list asks for open ones unless told otherwise" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const open = try issuesArgv(arena, false);
    try testing.expectEqualStrings("issue", open[1]);
    try testing.expectEqualStrings("open", open[4]);
    try testing.expectEqualStrings("all", (try issuesArgv(arena, true))[4]);
    try testing.expect(std.mem.endsWith(u8, open[open.len - 1], "@tsv"));
    try testing.expectEqualStrings("59", (try browseArgv(arena, 59))[2]);
}

test "a list asks for open requests unless told otherwise" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    try testing.expectEqualStrings("open", (try listArgv(arena, false))[4]);
    try testing.expectEqualStrings("all", (try listArgv(arena, true))[4]);
    // The same fields a single view asks for: a picked row is already refs.
    const argv = try listArgv(arena, false);
    try testing.expectEqualStrings(fields, argv[argv.len - 3]);
}

test "the owning repository is read out of the address, not asked for again" {
    try testing.expectEqualStrings("kunkka19xx/lgtm", ownerRepo("https://github.com/kunkka19xx/lgtm/pull/13").?);
    // An enterprise host is two segments before `/pull/` like any other.
    try testing.expectEqualStrings("team/app", ownerRepo("https://git.example.com/team/app/pull/7").?);
    // A repository whose name contains the marker still cuts at the last one.
    try testing.expectEqualStrings("o/pull", ownerRepo("https://github.com/o/pull/pull/1").?);

    try testing.expect(ownerRepo("") == null);
    try testing.expect(ownerRepo("not a url") == null);

    // It extracts rather than validates: an address with only one segment
    // before `/pull/` yields the host and that segment. Nothing checks the
    // answer is a repository because nothing has to - it is matched against
    // the remotes, and one that matches none falls back to `origin`.
    try testing.expectEqualStrings("github.com/lgtm", ownerRepo("https://github.com/lgtm/pull/13").?);
}

fn oneFile(path: []const u8, hunks: []hunk.Hunk) diff.FileDiff {
    return .{ .old_path = path, .new_path = path, .status = .modified, .hunks = hunks };
}

test "a review carries what can be placed inline and says the rest in its body" {
    const gpa = testing.allocator;
    var store: comments.Store = .init(gpa);
    defer store.deinit();

    _ = try store.add("a.zig", 47, "the retry loop never backs off");
    _ = try store.add("a.zig", 900, "nowhere near a hunk");
    const gone = try store.add("a.zig", 12, "this line is gone");
    store.find(gone).?.state = .stale;

    var hunks = [_]hunk.Hunk{.{ .old_start = 40, .old_count = 10, .new_start = 40, .new_count = 10, .lo = 0, .hi = 0 }};
    var files = [_]diff.FileDiff{oneFile("a.zig", &hunks)};

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    try reviewBody(&out, gpa, &store, &files, .request_changes, "two things", &ids);

    try testing.expect(std.mem.indexOf(u8, out.items, "\"event\":\"REQUEST_CHANGES\"") != null);
    // Inside a hunk: an inline comment on the right-hand side.
    try testing.expect(std.mem.indexOf(u8, out.items, "\"line\":47,\"side\":\"RIGHT\"") != null);
    // Outside every hunk, and stale: both in the body with their line, never
    // dropped. GitHub would reject them inline with a 422.
    try testing.expect(std.mem.indexOf(u8, out.items, "a.zig:900") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "a.zig:12") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "has gone") != null);
    // The covering note leads.
    try testing.expect(std.mem.indexOf(u8, out.items, "two things") != null);
    // Every remark is accounted for, so the caller marks exactly what went.
    try testing.expectEqual(@as(usize, 3), ids.items.len);
}

test "a range is anchored at both ends, and only inside one hunk" {
    const gpa = testing.allocator;
    var store: comments.Store = .init(gpa);
    defer store.deinit();

    const three = try store.addFull("a.zig", 44, "```suggestion\nnew\n```", "", false, 3);
    _ = three;
    // Straddles the gap between two hunks, so no range can hold it.
    _ = try store.addFull("a.zig", 48, "spans a gap", "", false, 10);

    var hunks = [_]hunk.Hunk{
        .{ .old_start = 44, .old_count = 6, .new_start = 44, .new_count = 6, .lo = 0, .hi = 0 },
        .{ .old_start = 90, .old_count = 4, .new_start = 90, .new_count = 4, .lo = 0, .hi = 0 },
    };
    var files = [_]diff.FileDiff{oneFile("a.zig", &hunks)};

    // Whole range inside one hunk, or not at all: a range over lines the diff
    // does not show is a 422.
    try testing.expect(inlineable(&files, "a.zig", 44, 3));
    try testing.expect(!inlineable(&files, "a.zig", 48, 10));

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    try reviewBody(&out, gpa, &store, &files, .comment, "", &ids);

    // Both ends, and `line` is the last of them: the suggestion replaces 44
    // through 46.
    try testing.expect(std.mem.indexOf(u8, out.items, "\"start_line\":44,\"start_side\":\"RIGHT\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"line\":46,\"side\":\"RIGHT\"") != null);
    // The one that cannot be placed says its whole range in the body.
    try testing.expect(std.mem.indexOf(u8, out.items, "a.zig:48-57") != null);
}

test "a single-line remark still sends one anchor" {
    const gpa = testing.allocator;
    var store: comments.Store = .init(gpa);
    defer store.deinit();
    _ = try store.add("a.zig", 44, "just here");

    var hunks = [_]hunk.Hunk{.{ .old_start = 44, .old_count = 6, .new_start = 44, .new_count = 6, .lo = 0, .hi = 0 }};
    var files = [_]diff.FileDiff{oneFile("a.zig", &hunks)};

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    try reviewBody(&out, gpa, &store, &files, .comment, "", &ids);
    try testing.expect(std.mem.indexOf(u8, out.items, "start_line") == null);
    try testing.expect(std.mem.indexOf(u8, out.items, "\"line\":44") != null);
}

test "a remark already posted is not posted twice" {
    const gpa = testing.allocator;
    var store: comments.Store = .init(gpa);
    defer store.deinit();

    const id = try store.add("a.zig", 47, "said once");
    var hunks = [_]hunk.Hunk{.{ .old_start = 40, .old_count = 10, .new_start = 40, .new_count = 10, .lo = 0, .hi = 0 }};
    var files = [_]diff.FileDiff{oneFile("a.zig", &hunks)};

    store.markPosted(&.{id});
    // `posted` is its own fact: handing a remark to the agent must not stop it
    // reaching the author, or the reverse.
    store.find(id).?.state = .sent;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(gpa);
    try reviewBody(&out, gpa, &store, &files, .comment, "", &ids);
    try testing.expectEqual(@as(usize, 0), ids.items.len);
    try testing.expect(std.mem.indexOf(u8, out.items, "said once") == null);
}

test "the remarks already on a request come back with their lines" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    // id, path, line, outdated, author, start, in_reply_to, created, hunk, body.
    const rows = try parseRemarks(arena, "9001\tsrc/toml.zig\t221\t1\tkunkka19xx\t216\t0\t2024-05-01T12:33:21Z\t@@ -1 +1 @@\tthe list body is read as settings\n" ++
        "9002\tdocs/CONFIG.md\t26\t0\tsomeone\t0\t9001\t2024-05-02T12:33:21Z\t\tline one\\nline two\ttabbed\n" ++
        "\n" ++
        "9003\tsrc/config.zig\t8\t0\tme\t0\t0\t\t\tsafe to delete\n");
    try testing.expectEqual(@as(usize, 3), rows.len);

    // The id comes with it, because that is what an edit names.
    try testing.expectEqual(@as(u64, 9001), rows[0].id);
    try testing.expectEqual(@as(u64, 9003), rows[2].id);

    // A range, from the two ends the forge gave.
    try testing.expectEqual(@as(u32, 6), rows[0].span);
    // `null` for the line means the code it was written against has gone, and
    // the original is where it was. Same fact as a stale comment.
    try testing.expect(rows[0].outdated);
    try testing.expectEqual(@as(u32, 221), rows[0].line);

    // A body is one row however many lines it has: `@tsv` escapes the
    // newlines and the tabs, and this puts them back.
    try testing.expectEqualStrings("line one\nline two\ttabbed", rows[1].body);
    try testing.expectEqualStrings("someone", rows[1].author);
    try testing.expect(!rows[1].outdated);
    try testing.expectEqual(@as(u32, 1), rows[1].span);

    // A reply knows what it answers and when it was written.
    try testing.expectEqual(@as(u64, 0), rows[0].reply_to);
    try testing.expectEqual(@as(u64, 9001), rows[1].reply_to);
    try testing.expect(rows[1].created > rows[0].created);
    // The forge's own copy of the code, which is all there is to show for a
    // remark whose line has since gone.
    try testing.expectEqualStrings("@@ -1 +1 @@", rows[0].hunk);
    try testing.expectEqualStrings("", rows[1].hunk);
    // A date the forge did not give is zero rather than a refused import.
    try testing.expectEqual(@as(i64, 0), rows[2].created);
}

test "a forge timestamp reads as seconds since the epoch" {
    // The epoch itself, a leap day, and the turn of a century that is not a
    // leap year - the three the shifted-year arithmetic exists to get right.
    try testing.expectEqual(@as(i64, 0), parseTime("1970-01-01T00:00:00Z"));
    try testing.expectEqual(@as(i64, 1), parseTime("1970-01-01T00:00:01Z"));
    try testing.expectEqual(@as(i64, 1714566801), parseTime("2024-05-01T12:33:21Z"));
    try testing.expectEqual(@as(i64, 1709164800), parseTime("2024-02-29T00:00:00Z"));
    try testing.expectEqual(@as(i64, 951868800), parseTime("2000-03-01T00:00:00Z"));

    // Anything that is not that shape is zero, which orders a remark to the
    // front of its thread rather than failing the import over a date.
    try testing.expectEqual(@as(i64, 0), parseTime(""));
    try testing.expectEqual(@as(i64, 0), parseTime("yesterday"));
    try testing.expectEqual(@as(i64, 0), parseTime("2024-13-01T00:00:00Z"));
}

test "the query asks for the fields a thread is made of, body last" {
    // Body last is load-bearing: `it.rest()` is what lets it keep its own
    // tabs, and it can only be the rest if nothing follows it.
    try testing.expect(std.mem.indexOf(u8, remark_query, ".in_reply_to_id") != null);
    try testing.expect(std.mem.indexOf(u8, remark_query, ".created_at") != null);
    try testing.expect(std.mem.indexOf(u8, remark_query, ".diff_hunk") != null);
    try testing.expect(std.mem.endsWith(u8, remark_query, ".body] | @tsv"));
}

test "a remark full of backslashes survives the round trip" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    // A suggestion block of Zig multi-line strings, which is the shape of a
    // real review remark on this codebase. Only the four escapes `@tsv`
    // writes are escapes; everything else after a backslash is content.
    const rows = try parseRemarks(arena, "77\ta.zig\t1\t0\tme\t0\t0\t\t\t```suggestion\\n    \\\\\\\\ a doc line\\n```\n");
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("```suggestion\n    \\\\ a doc line\n```", rows[0].body);
}

test "the remarks call asks the request that is being read" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const argv = try remarksArgv(a.allocator(), "kunkka19xx/lgtm", 16);
    try testing.expectEqualStrings("repos/kunkka19xx/lgtm/pulls/16/comments", argv[2]);
    // Every page: a long review runs past the first.
    try testing.expectEqualStrings("--paginate", argv[3]);
}

test "posting goes to the repository the request is on" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const argv = try postArgv(a.allocator(), "kunkka19xx/lgtm", 13);
    try testing.expectEqualStrings("repos/kunkka19xx/lgtm/pulls/13/reviews", argv[4]);
    try testing.expectEqualStrings("--input", argv[5]);
    try testing.expectEqualStrings("-", argv[6]);
}

test "a head is fetched from the ref the forge puts it at" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    try testing.expectEqualStrings("pull/13/head", try pullRef(a.allocator(), 13));
}

test "a pull request names a branch to fetch and a commit to diff against" {
    // Two different things, and using one for the other is the bug each was
    // added for: the branch moves, so it cannot be the base of the diff; the
    // commit may be absent, so it cannot be what is fetched.
    const pr = parseView("13\tOPEN\tmain\tbe94b77\tc7143ba\thttps://github.com/o/r/pull/13\tfalse\tme\t0\t0\tfeat: json").?;
    try testing.expectEqualStrings("main", pr.base_ref);
    try testing.expectEqualStrings("be94b77", pr.base_oid);
    try testing.expect(!std.mem.eql(u8, pr.base_ref, pr.base_oid));
}

test "a merged pull request still has a base that is not its own head" {
    // The failure this guards: `merge-base <branch> <head>` is the head once
    // the branch contains it, and the review comes back empty. `baseRefOid`
    // is the branch as it was, which does not move under a merged request.
    const pr = parseView("12\tMERGED\tmain\tbe94b77\te721393\thttps://github.com/o/r/pull/12\tfalse\tme\t0\t0\tfeat: v0.1.3").?;
    try testing.expect(!std.mem.eql(u8, pr.base_oid, pr.head_oid));
}

test "anything that is not a pull request is not guessed at" {
    // A `gh` too old to know a field prints the template back rather than
    // failing, so the shape is what says whether the answer is usable.
    try testing.expect(parseView("{{.number}}\t{{.state}}\n") == null);
    try testing.expect(parseView("") == null);
    try testing.expect(parseView("13\tOPEN\n") == null);
    // Present but empty is no answer either.
    try testing.expect(parseView("13\tOPEN\tmain\t\t\turl\tfalse\tme\t0\t0\ttitle") == null);
}

test "an edit names the one comment and the method that changes it" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();

    const argv = try amendArgv(a.allocator(), "kunkka19xx/lgtm", 2468);
    try testing.expectEqualStrings("--method", argv[2]);
    try testing.expectEqualStrings("PATCH", argv[3]);
    // The comment endpoint, not the request's: no number appears in it.
    try testing.expectEqualStrings("repos/kunkka19xx/lgtm/pulls/comments/2468", argv[4]);
    try testing.expectEqualStrings("-", argv[6]);

    // Who the reader is, which is what says a remark is theirs.
    const who = try viewerArgv(a.allocator());
    try testing.expectEqualStrings("user", who[2]);
    try testing.expectEqualStrings(".login", who[4]);
}

test "a reply is keyed on the thread's root, and asks for the new id alone" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const argv = try replyArgv(a.allocator(), "o/r", 16, 900);

    try testing.expectEqualStrings("POST", argv[3]);
    // The root's id, not the pull request's comments collection: a POST to
    // that one starts a thread rather than joining this one.
    try testing.expectEqualStrings("repos/o/r/pulls/16/comments/900/replies", argv[4]);
    // The body arrives on stdin, so a remark containing anything a shell
    // would read never reaches one.
    try testing.expectEqualStrings("--input", argv[5]);
    try testing.expectEqualStrings("-", argv[6]);
    try testing.expectEqualStrings("--jq", argv[7]);
    try testing.expectEqualStrings(".id", argv[8]);
}
