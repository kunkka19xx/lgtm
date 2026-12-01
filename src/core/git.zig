// SPDX-License-Identifier: Apache-2.0
//
// Invokes git and hands the output to the parser. Kept separate from diff.zig
// so parsing stays a pure function that tests can drive without a process.
//
// v0.1 shells out rather than linking libgit2: less linkage, no version skew,
// and it inherits the user's git config and worktree handling for free.

const std = @import("std");
const Allocator = std.mem.Allocator;
const proc = @import("../io/proc.zig");
const fsmod = @import("../io/fs.zig");
pub const diff = @import("diff.zig");
const binary = @import("binary.zig");

/// Enough for a very large diff; beyond this the output is truncated rather
/// than allowed to exhaust memory.
pub const max_diff_bytes = 64 << 20;

pub const Error = proc.RunError || diff.ParseError || error{ GitFailed, NotARepository };

/// Whether there is a repository here at all.
///
/// Asked only when a diff has already failed, so the ordinary run never pays
/// for it. Distinguishing "no repository" from "no commits yet" matters because
/// they want opposite answers: the first has nothing this tool can ever show,
/// the second has everything, all of it new.
fn insideRepo(gpa: Allocator, io: std.Io, repo: ?[]const u8) bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    proc.gitArgv(gpa, &argv, repo) catch return false;
    argv.appendSlice(gpa, &.{ "rev-parse", "--git-dir" }) catch return false;

    const out = proc.run(gpa, io, argv.items, 1 << 12) catch return false;
    defer out.deinit(gpa);
    return out.exit_code == 0;
}

/// The branch, read from the header line `git status --branch --porcelain`
/// prints ahead of the files.
///
/// `## main`, `## main...origin/main [ahead 1]` when it tracks something, and
/// `## HEAD (no branch)` detached. A repository with no commits says
/// `## No commits yet on main`, which names the branch that does not exist
/// yet, and that is still the right answer: it names where the first
/// commit is going to land.
///
/// Detached normalises to `HEAD`, which is what `rev-parse --abbrev-ref` says
/// there too - the watcher reads one and startup reads the other, and a
/// disagreement would read as a branch change on the first poll.
pub fn parseBranch(line: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, line, "## ")) return "";
    var rest = line[3..];
    const no_commits = "No commits yet on ";
    if (std.mem.startsWith(u8, rest, no_commits)) rest = rest[no_commits.len..];
    if (std.mem.indexOf(u8, rest, "...")) |i| rest = rest[0..i];
    if (std.mem.indexOfScalar(u8, rest, ' ')) |i| rest = rest[0..i];
    return rest;
}

/// The branch right now, into `buf`, or empty when git cannot say.
///
/// One subprocess, at startup only: from then on the watcher reads the
/// branch out of the `git status` it was already running, so following a
/// checkout costs nothing per poll.
pub fn currentBranch(gpa: Allocator, io: std.Io, repo: ?[]const u8, buf: []u8) []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    proc.gitArgv(gpa, &argv, repo) catch return "";
    argv.appendSlice(gpa, &.{ "rev-parse", "--abbrev-ref", "HEAD" }) catch return "";

    const out = proc.run(gpa, io, argv.items, 1 << 12) catch return "";
    defer out.deinit(gpa);
    if (out.exit_code != 0) return "";
    const name = std.mem.trim(u8, out.stdout, " \t\r\n");
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    return buf[0..n];
}

/// Diffs the working tree against HEAD, staged and unstaged both.
///
/// One subprocess for every path, never one per file: fork plus exec plus git
/// startup costs 5-20 ms and will dominate the profile long before the diff
/// itself does.
pub fn diffPaths(gpa: Allocator, io: std.Io, paths: []const []const u8) Error!Parsed {
    return diffPathsIn(gpa, io, null, paths, &.{}, "HEAD");
}

/// Files kept out of the review by `[review] ignore`.
///
/// Passed to git as `:(exclude)<pattern>` pathspecs rather than matched here,
/// which buys exact gitignore glob semantics - the syntax the user already
/// knows - for no matching code of our own to get subtly wrong. It also means
/// git never parses the hunks, so a 900-line lockfile costs nothing rather
/// than being parsed and then dropped.
///
/// What it is *for* is the file `.gitignore` cannot help with: the generated
/// ones that are tracked on purpose. A lockfile, a `*.pb.go`, a committed
/// bundle - all real files, none of them decisions, and all of them sitting
/// between two hunks that are.
pub fn excludeSpec(arena: Allocator, pattern: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, ":(exclude){s}", .{pattern});
}

/// As `diffPaths`, against a named repository. Uses `git -C` rather than
/// changing the process working directory, which is shared mutable state.
pub fn diffPathsIn(
    gpa: Allocator,
    io: std.Io,
    repo: ?[]const u8,
    paths: []const []const u8,
    ignore: []const []const u8,
    /// What the working tree is compared against. `HEAD` is the review this
    /// tool is otherwise entirely about; `--base <ref>` makes it a branch, and
    /// nothing above this function notices - the hunks, the change ids, the
    /// syntax and the notes never knew where a diff came from.
    base: []const u8,
) Error!Parsed {
    return diffBase(gpa, io, repo, paths, ignore, base, null);
}

/// The review as it stood at a snapshot, rather than as it stands now.
///
/// `git diff <base> <ref>`, where the base is the *previous turn* rather than
/// HEAD.
///
/// Against HEAD it showed every commit made since the turn was taken: open turn
/// 1 after three commits and 75 files came back, all of them the commits'. What
/// a reader means by "show me that turn" is what the agent did in it, which is
/// the diff from the turn before - and it is then the same number the list's
/// row promised, instead of a different one.
///
/// The baseline is the exception and keeps HEAD as its base: it has no previous
/// turn, and what it means is the uncommitted work that existed before the
/// agent ran at all.
/// That is what makes a turn a *diff source* rather than a second kind of view
/// - hunks, change ids, syntax, search and the gutter all
/// work on it because none of them ever knew where the diff came from.
///
/// No untracked scan. `git diff HEAD` cannot see a new file, so one is
/// synthesised for the working tree; between two trees there is nothing to
/// synthesise, because the right-hand side already contains everything git
/// knew about at that moment.
pub fn diffAt(
    gpa: Allocator,
    io: std.Io,
    repo: ?[]const u8,
    ignore: []const []const u8,
    base: []const u8,
    ref: []const u8,
) Error!Parsed {
    return diffBase(gpa, io, repo, &.{}, ignore, base, ref);
}

fn diffBase(
    gpa: Allocator,
    io: std.Io,
    repo: ?[]const u8,
    paths: []const []const u8,
    ignore: []const []const u8,
    base: []const u8,
    /// The right-hand side, when it is a tree rather than the working tree.
    target: ?[]const u8,
) Error!Parsed {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);

    try proc.gitArgv(gpa, &argv, repo);
    // `HEAD` normally, `--cached` in a repository whose first commit has not
    // happened yet - see the retry below.
    try argv.appendSlice(gpa, &.{ "diff", base });
    if (target) |r| try argv.append(gpa, r);
    try argv.appendSlice(gpa, &.{
        // Stable output regardless of the user's config.
        "--no-color",
        "--no-ext-diff",
        "--find-renames",
        "-U3",
    });
    if (paths.len > 0 or ignore.len > 0) {
        try argv.append(gpa, "--");
        // A pathspec list of only exclusions matches nothing, so `.` has to
        // stand in for "everything" before the exclusions narrow it.
        if (paths.len > 0) try argv.appendSlice(gpa, paths) else if (ignore.len > 0) try argv.append(gpa, ".");
        for (ignore) |pat| try argv.append(gpa, try excludeSpec(gpa, pat));
    }
    defer for (argv.items) |a| {
        if (std.mem.startsWith(u8, a, ":(exclude)")) gpa.free(a);
    };

    const out = try proc.run(gpa, io, argv.items, max_diff_bytes);
    errdefer out.deinit(gpa);

    // git diff exits 0 with no changes and 1 only when --exit-code is set, so
    // any non-zero status here is a real failure - and there are two of them,
    // which used to be one crash.
    //
    // No repository at all is the end of the road: this tool is a reader of
    // `git diff` and there is nothing for it to read. It is still not an error
    // worth dying on - hard rule 8's spirit, and snapshots degrade silently - so it
    // is named rather than lumped in with a real failure, and the caller shows
    // an empty review that says why.
    //
    // A repository whose first commit has not happened yet is the opposite:
    // everything in it is new, which is exactly what a reader wants to see when
    // an agent has just scaffolded a project. `HEAD` does not resolve, but
    // `--cached` diffs against the empty tree, and `untracked` below already
    // synthesises the rest. So the answer is a retry, not a refusal.
    if (out.exit_code != 0) {
        if (!insideRepo(gpa, io, repo)) return error.NotARepository;
        // The unborn-HEAD retry is for the working tree only. Diffing against
        // a snapshot in a repository with no commits is a question with no
        // answer rather than one to rephrase.
        if (target == null and std.mem.eql(u8, base, "HEAD")) {
            out.deinit(gpa);
            return diffBase(gpa, io, repo, paths, ignore, "--cached", null);
        }
        return error.GitFailed;
    }

    var parsed = try diff.parse(gpa, out.stdout);
    errdefer parsed.deinit(gpa);

    // Between two trees there is nothing untracked: the right-hand side is
    // already everything git knew about at that moment.
    if (target != null) return .{ .diff = parsed, .raw = out.stdout, .stderr = out.stderr };

    // Git says only that a tracked binary file differs. What kind, how big and
    // - for an image - how large it now is are on disk, and that is the whole
    // of what the body has to draw for it.
    describeBinaries(io, repo, parsed.files);

    // `git diff HEAD` does not see untracked files, and an agent creating a
    // new file is one of the most common things it does. Without this they
    // would be silently absent from the review.
    var extra = try untracked(gpa, io, repo, paths, ignore);
    defer extra.deinit(gpa);
    if (extra.files.len > 0) {
        var all = try gpa.alloc(diff.FileDiff, parsed.files.len + extra.files.len);
        @memcpy(all[0..parsed.files.len], parsed.files);
        @memcpy(all[parsed.files.len..], extra.files);
        gpa.free(parsed.files);
        gpa.free(extra.files);
        extra.files = &.{};
        parsed.files = all;
    }

    return .{ .diff = parsed, .raw = out.stdout, .stderr = out.stderr, .extra = extra.owned };
}

/// Kind and size for every `.binary` file, read from the working tree.
///
/// A deleted binary file is skipped: there is nothing on disk to describe, and
/// the header row already says it is gone.
fn describeBinaries(io: std.Io, repo: ?[]const u8, files: []diff.FileDiff) void {
    var buf: [binary.head_bytes]u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    for (files) |*f| {
        if (f.status != .binary or f.bin != null) continue;
        const rel = f.path();
        const full = if (repo) |r| std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ r, rel }) catch continue else rel;
        const head = fsmod.readHead(io, full, &buf) orelse {
            // Deleted, not unreadable: git listed it because it is gone, and
            // its name is the only thing left to say about it.
            if (!fsmod.fileExists(io, full)) f.bin = .{ .kind = binary.kindFromExt(rel), .gone = true };
            continue;
        };
        const size = if (fsmod.statFile(io, full)) |m| m.size else head.len;
        f.bin = binary.describe(rel, head, size);
    }
}

/// Owns the raw git output that every text slice in `diff` borrows from, which
/// is why the two are freed together.
pub const Parsed = struct {
    diff: diff.Diff,
    raw: []u8,
    stderr: []u8,
    /// Contents of untracked files, which the synthesised diffs borrow from.
    extra: [][]u8 = &.{},

    pub fn deinit(self: *Parsed, gpa: Allocator) void {
        self.diff.deinit(gpa);
        gpa.free(self.raw);
        gpa.free(self.stderr);
        for (self.extra) |b| gpa.free(b);
        gpa.free(self.extra);
        self.* = undefined;
    }
};

/// A brand new file has no blob to diff against, so its entry is synthesised
/// rather than parsed: every line is an addition.
///
/// Full contents, always, whatever the
/// size. A new file is entirely new code and summarising it would remove the
/// only thing there is to review. The code is the source of truth; a summary is
/// not a substitute for it.
const Untracked = struct {
    files: []diff.FileDiff,
    owned: [][]u8,

    fn deinit(self: *Untracked, gpa: Allocator) void {
        gpa.free(self.files);
        // `owned` is handed to Parsed on success, so it is not freed here.
    }
};

fn untracked(
    gpa: Allocator,
    io: std.Io,
    repo: ?[]const u8,
    paths: []const []const u8,
    ignore: []const []const u8,
) Error!Untracked {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try proc.gitArgv(gpa, &argv, repo);
    try argv.appendSlice(gpa, &.{ "ls-files", "--others", "--exclude-standard" });
    // The same exclusions the tracked side got. A new generated file is still
    // a generated file, and hiding it from one half of the review only would
    // be worse than not hiding it at all.
    if (paths.len > 0 or ignore.len > 0) {
        try argv.append(gpa, "--");
        if (paths.len > 0) try argv.appendSlice(gpa, paths) else try argv.append(gpa, ".");
        for (ignore) |pat| try argv.append(gpa, try excludeSpec(gpa, pat));
    }
    defer for (argv.items) |a| {
        if (std.mem.startsWith(u8, a, ":(exclude)")) gpa.free(a);
    };

    const out = try proc.run(gpa, io, argv.items, max_diff_bytes);
    defer out.deinit(gpa);
    if (out.exit_code != 0) return error.GitFailed;

    var files: std.ArrayList(diff.FileDiff) = .empty;
    errdefer files.deinit(gpa);
    var owned: std.ArrayList([]u8) = .empty;
    errdefer {
        for (owned.items) |b| gpa.free(b);
        owned.deinit(gpa);
    }

    var it = std.mem.splitScalar(u8, out.stdout, '\n');
    while (it.next()) |raw_line| {
        const rel = std.mem.trim(u8, raw_line, " \t\r");
        if (rel.len == 0) continue;

        const full = if (repo) |r| try std.fs.path.join(gpa, &.{ r, rel }) else try gpa.dupe(u8, rel);
        defer gpa.free(full);

        const path_copy = try gpa.dupe(u8, rel);
        try owned.append(gpa, path_copy);

        // Sniff before reading. A new PNG rendered as lines is a screenful of
        // noise with the rest of the review under it, and reading a 40 MB
        // video whole to find that out would be worse than the noise.
        var head_buf: [binary.sniff_bytes]u8 = undefined;
        const head = fsmod.readHead(io, full, &head_buf) orelse continue;
        if (binary.isBinary(head)) {
            const size = if (fsmod.statFile(io, full)) |m| m.size else head.len;
            try files.append(gpa, .{
                .old_path = "/dev/null",
                .new_path = path_copy,
                .status = .binary,
                .bin = binary.describe(path_copy, head, size),
            });
            continue;
        }

        const bytes = fsmod.readFile(io, gpa, full, max_diff_bytes) catch continue;
        try owned.append(gpa, bytes);

        try files.append(gpa, try synthesiseAdd(gpa, path_copy, bytes));
    }

    return .{ .files = try files.toOwnedSlice(gpa), .owned = try owned.toOwnedSlice(gpa) };
}

fn synthesiseAdd(gpa: Allocator, path: []const u8, bytes: []const u8) Allocator.Error!diff.FileDiff {
    var count: u32 = 0;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |_| count += 1;
    if (bytes.len > 0 and bytes[bytes.len - 1] == '\n' and count > 0) count -= 1;

    var out: diff.FileDiff = .{
        .old_path = "/dev/null",
        .new_path = path,
        .status = .added,
        .added = count,
        .removed = 0,
    };
    const kind = try gpa.alloc(diff.hunk.LineKind, count);
    const old_no = try gpa.alloc(u32, count);
    const new_no = try gpa.alloc(u32, count);
    const text = try gpa.alloc([]const u8, count);

    var i: u32 = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (i >= count) break;
        kind[i] = .add;
        old_no[i] = 0;
        new_no[i] = i + 1;
        text[i] = std.mem.trimEnd(u8, line, "\r");
        i += 1;
    }

    out.lines = .{ .kind = kind, .old_no = old_no, .new_no = new_no, .text = text };
    const hunks = try gpa.alloc(diff.hunk.Hunk, 1);
    hunks[0] = .{
        .old_start = 0,
        .old_count = 0,
        .new_start = 1,
        .new_count = count,
        .lo = 0,
        .hi = count,
    };
    hunks[0].hash = diff.hunk.hashHunk(out.lines, 0, count);
    out.hunks = hunks;
    return out;
}

/// Every path the working tree has changed against HEAD, tracked and not.
///
/// What the snapshot store stages. Deliberately *not* the review's file list:
/// `[review] ignore` is a display preference, and a file kept off the screen is
/// still a file the agent can destroy. Staging only what the review shows put
/// HEAD's copy of an ignored file into the snapshot - or, for an untracked one,
/// nothing at all - so restoring a turn reverted or deleted work the reader had
/// never been told was at risk.
///
/// `.gitignore` is still respected, because `--exclude-standard` is git's own
/// answer and hard boundary 5 is about `node_modules`, not about a pattern the
/// reader typed to keep their review tidy.
///
/// Two subprocesses rather than one: `git diff HEAD` cannot see a new file, and
/// a new file is exactly what an agent makes.
pub fn snapshotPaths(gpa: Allocator, io: std.Io) Error![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |p| gpa.free(p);
        list.deinit(gpa);
    }
    try collectPaths(gpa, io, &list, &.{ "git", "--no-optional-locks", "diff", "HEAD", "--name-only" });
    try collectPaths(gpa, io, &list, &.{ "git", "--no-optional-locks", "ls-files", "--others", "--exclude-standard" });
    return list.toOwnedSlice(gpa);
}

/// Which side of the index a file's change sits on.
///
/// The review itself has no use for this: `lgtm` compares the working tree
/// with a base and the index is not on that path. `lgtm status` shadows
/// `git status`, though, and there the index is half of what git would have
/// said - three different states arrive as one `M` without it.
pub const Stage = enum {
    /// Wholly in the index: git's `M `, `A `, `D `, `R `.
    staged,
    /// Wholly outside it: git's ` M`, ` D`.
    unstaged,
    /// Some of each, the case a single letter cannot say at all: git's `MM`.
    /// An unmerged path is reported here too - both sides of it differ, and a
    /// conflict is the one state where that is the whole point.
    both,
    /// Not tracked: git's `??`. Its own answer rather than `staged`, because
    /// an untracked file and one deliberately `git add`ed look identical
    /// otherwise, and they are opposite intentions.
    untracked,
};

/// Every path `git status` has something to say about, and what it said.
///
/// Keyed on the path as git spells it - for a rename, the new one, which is
/// what `FileDiff.path()` returns for the same file.
pub const Stages = struct {
    map: std.StringHashMapUnmanaged(Stage) = .empty,
    arena: std.heap.ArenaAllocator,

    /// `unstaged` for a path git did not mention, which is what a file already
    /// matching the index is. A caller that could not run git at all gets the
    /// same answer for everything, and a table with a uniform mark rather than
    /// no table.
    pub fn get(self: *const Stages, path: []const u8) Stage {
        return self.map.get(path) orelse .unstaged;
    }

    pub fn deinit(self: *Stages) void {
        self.map.deinit(self.arena.child_allocator);
        self.arena.deinit();
    }
};

/// `git status --porcelain`, read for its two status columns only.
///
/// One subprocess, and it carries the untracked list as well, so a caller
/// wanting both does not also need `ls-files --others`.
///
/// `-z` rather than the default: a path with a space, a quote or a newline in
/// it is emitted verbatim between NULs, where the textual form would quote and
/// escape it and every key would have to be unescaped before it matched.
pub fn stages(gpa: Allocator, io: std.Io, repo: ?[]const u8) Error!Stages {
    var out: Stages = .{ .arena = .init(gpa) };
    errdefer out.deinit();

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ "git", "--no-optional-locks" });
    if (repo) |r| try argv.appendSlice(gpa, &.{ "-C", r });
    try argv.appendSlice(gpa, &.{ "status", "--porcelain=v1", "-z", "--untracked-files=all" });

    const res = try proc.run(gpa, io, argv.items, max_diff_bytes);
    defer res.deinit(gpa);
    if (res.exit_code != 0) return error.GitFailed;

    try parseStages(&out, res.stdout);
    return out;
}

/// Split out so the format can be tested without a repository.
fn parseStages(out: *Stages, text: []const u8) Allocator.Error!void {
    const gpa = out.arena.child_allocator;
    const arena = out.arena.allocator();

    var it = std.mem.splitScalar(u8, text, 0);
    while (it.next()) |rec| {
        // `XY <path>`: two status columns, a space, then the path.
        if (rec.len < 4 or rec[2] != ' ') continue;
        const x = rec[0];
        const y = rec[1];
        const path = rec[3..];

        // A rename emits the new path in this record and the old one in the
        // next, which is not a record of its own and must not be read as one.
        if (x == 'R' or x == 'C') _ = it.next();

        try out.map.put(gpa, try arena.dupe(u8, path), classify(x, y));
    }
}

fn classify(x: u8, y: u8) Stage {
    if (x == '?' and y == '?') return .untracked;
    // Unmerged: both sides of a conflict differ, whatever the letters are.
    if (x == 'U' or y == 'U') return .both;
    const in_index = x != ' ' and x != '?';
    const in_tree = y != ' ' and y != '?';
    if (in_index and in_tree) return .both;
    if (in_index) return .staged;
    return .unstaged;
}

/// Lines added and removed, summed over files.
pub const Counts = struct {
    added: u64 = 0,
    removed: u64 = 0,
};

/// The tracked change divided at the index.
///
/// The two do not have to add up to the diff against the base: a line staged
/// and then deleted again is one added on the left, one removed on the right,
/// and nothing at all in the whole.
pub const Split = struct {
    /// Base to index.
    staged: Counts = .{},
    /// Index to working tree. Untracked files are on neither side.
    unstaged: Counts = .{},
};

/// The split in total and per path, keyed like `Stages`.
pub const IndexSplit = struct {
    total: Split = .{},
    files: std.StringHashMapUnmanaged(Split) = .empty,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *IndexSplit) void {
        self.arena.deinit();
    }
};

const Side = std.meta.FieldEnum(Split);

/// Two `--numstat` runs, so git never emits a hunk for either.
///
/// Against HEAD only a partly staged file needs this: a file wholly on one
/// side of the index has the same counts there as it has in the diff.
pub fn indexSplit(
    gpa: Allocator,
    io: std.Io,
    repo: ?[]const u8,
    ignore: []const []const u8,
    base: []const u8,
) Error!IndexSplit {
    var out: IndexSplit = .{ .arena = .init(gpa) };
    errdefer out.deinit();

    numstat(&out, .staged, io, repo, &.{ "--cached", base }, ignore) catch |err| switch (err) {
        // No commit yet: `--cached` alone compares the index with the empty tree.
        error.GitFailed => if (std.mem.eql(u8, base, "HEAD"))
            try numstat(&out, .staged, io, repo, &.{"--cached"}, ignore)
        else
            return err,
        else => return err,
    };
    try numstat(&out, .unstaged, io, repo, &.{}, ignore);
    return out;
}

fn numstat(
    out: *IndexSplit,
    comptime side: Side,
    io: std.Io,
    repo: ?[]const u8,
    sides: []const []const u8,
    ignore: []const []const u8,
) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(out.arena.child_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var argv: std.ArrayList([]const u8) = .empty;
    try proc.gitArgv(arena, &argv, repo);
    try argv.append(arena, "diff");
    try argv.appendSlice(arena, sides);
    try argv.appendSlice(arena, &.{ "--numstat", "-z", "--no-ext-diff", "--find-renames" });
    if (ignore.len > 0) {
        try argv.appendSlice(arena, &.{ "--", "." });
        for (ignore) |pat| try argv.append(arena, try excludeSpec(arena, pat));
    }

    const res = try proc.run(arena, io, argv.items, max_diff_bytes);
    if (res.exit_code != 0) return error.GitFailed;
    try parseNumstat(out, side, res.stdout);
}

/// `added<TAB>removed<TAB>path` between NULs. A rename leaves the path empty
/// and sends the old and new ones as the next two records. A binary file says
/// `-` for both and counts as nothing, the way its row in the table does.
fn parseNumstat(out: *IndexSplit, comptime side: Side, text: []const u8) Allocator.Error!void {
    const arena = out.arena.allocator();
    var it = std.mem.splitScalar(u8, text, 0);
    while (it.next()) |rec| {
        const t1 = std.mem.indexOfScalar(u8, rec, '\t') orelse continue;
        const t2 = std.mem.indexOfScalarPos(u8, rec, t1 + 1, '\t') orelse continue;
        var path = rec[t2 + 1 ..];
        if (path.len == 0) {
            _ = it.next();
            path = it.next() orelse break;
        }
        const added = std.fmt.parseInt(u32, rec[0..t1], 10) catch 0;
        const removed = std.fmt.parseInt(u32, rec[t1 + 1 .. t2], 10) catch 0;

        const gop = try out.files.getOrPut(arena, path);
        if (!gop.found_existing) {
            gop.key_ptr.* = try arena.dupe(u8, path);
            gop.value_ptr.* = .{};
        }
        @field(gop.value_ptr, @tagName(side)) = .{ .added = added, .removed = removed };
        @field(out.total, @tagName(side)).added += added;
        @field(out.total, @tagName(side)).removed += removed;
    }
}

fn collectPaths(
    gpa: Allocator,
    io: std.Io,
    out: *std.ArrayList([]const u8),
    argv: []const []const u8,
) Error!void {
    const res = try proc.run(gpa, io, argv, max_diff_bytes);
    defer res.deinit(gpa);
    if (res.exit_code != 0) return error.GitFailed;

    var it = std.mem.splitScalar(u8, res.stdout, '\n');
    while (it.next()) |line| {
        const p = std.mem.trim(u8, line, " \t\r");
        if (p.len == 0) continue;
        try out.append(gpa, try gpa.dupe(u8, p));
    }
}

/// The directories that contain tracked files, deduplicated, git's own order.
///
/// The set `io/notify.zig` watches, and the reason a native watcher is cheap
/// here rather than a trap. Watching the repository root would mean an event
/// per file of a multi-gigabyte build directory every time anything is built,
/// and filtering those out means matching `.gitignore` - which is git's job
/// and famously not a small one. Asking which directories hold *tracked* files
/// excludes build output by construction, because build output is not tracked.
///
/// Ancestors are included even where they hold no tracked file of their own, so
/// a directory the agent creates is seen: the parent fires when a subdirectory
/// appears under it, and the caller adds the new one.
pub fn trackedDirs(gpa: Allocator, io: std.Io) Error![][]const u8 {
    const out = try proc.run(gpa, io, &.{ "git", "--no-optional-locks", "ls-files" }, max_diff_bytes);
    defer out.deinit(gpa);
    if (out.exit_code != 0) return error.GitFailed;

    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    errdefer for (seen.keys()) |k| gpa.free(k);

    // The repository root, which holds tracked files in every project and is
    // where a new top-level directory appears.
    try seen.put(gpa, try gpa.dupe(u8, "."), {});

    var it = std.mem.splitScalar(u8, out.stdout, '\n');
    while (it.next()) |line| {
        const p = std.mem.trim(u8, line, " \t\r");
        if (p.len == 0) continue;
        var dir = std.fs.path.dirname(p);
        while (dir) |d| : (dir = std.fs.path.dirname(d)) {
            if (d.len == 0) break;
            if (seen.contains(d)) break;
            const owned = try gpa.dupe(u8, d);
            errdefer gpa.free(owned);
            try seen.put(gpa, owned, {});
        }
    }

    const dirs = try gpa.alloc([]const u8, seen.count());
    for (seen.keys(), 0..) |k, i| dirs[i] = k;
    // Ownership of the key strings moves to the caller.
    seen.clearRetainingCapacity();
    return dirs;
}

/// A ceiling on the mention list. At this many paths one filter pass is a few
/// milliseconds against an 8 ms frame budget; past it the box stutters as you
/// type, which is worse than an incomplete list you can still filter.
pub const max_files = 50_000;

/// Every file git knows about and does not ignore: tracked plus untracked,
/// minus everything `.gitignore` covers. Git's own ordering, which is sorted -
/// what the `@` mention list wants underneath the changed files.
///
/// Measured rather than assumed: 10 ms on the largest repository to hand. The
/// cost that matters is not this one but the per-keystroke scan over the
/// result, about 9.5 ms at 200,000 paths, which is what `max_files` is for.
pub fn projectFiles(gpa: Allocator, io: std.Io) Error![][]const u8 {
    const out = try proc.run(gpa, io, &.{
        "git", "--no-optional-locks", "ls-files", "--cached", "--others", "--exclude-standard",
    }, max_diff_bytes);
    defer out.deinit(gpa);
    if (out.exit_code != 0) return error.GitFailed;

    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |p| gpa.free(p);
        list.deinit(gpa);
    }
    var it = std.mem.splitScalar(u8, out.stdout, '\n');
    while (it.next()) |line| {
        const p = std.mem.trim(u8, line, " \t\r");
        if (p.len == 0) continue;
        if (list.items.len >= max_files) break;
        try list.append(gpa, try gpa.dupe(u8, p));
    }
    return list.toOwnedSlice(gpa);
}

/// How many changed files the ignore patterns kept out.
///
/// Asked as the *inverse* pathspec - the patterns as includes rather than
/// excludes - so it counts exactly the files that were hidden, from the same
/// two populations the review is built from. Subtracting one list length from
/// another was the obvious way and the wrong one: `git diff` never sees
/// untracked files, so the two lists were not the same population and the
/// count came out short.
pub fn hiddenCount(gpa: Allocator, io: std.Io, ignore: []const []const u8, base: []const u8) u32 {
    if (ignore.len == 0) return 0;
    return countMatching(gpa, io, &.{ "git", "--no-optional-locks", "diff", base, "--name-only" }, ignore) +
        countMatching(gpa, io, &.{ "git", "--no-optional-locks", "ls-files", "--others", "--exclude-standard" }, ignore);
}

fn countMatching(gpa: Allocator, io: std.Io, base: []const []const u8, pats: []const []const u8) u32 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    argv.appendSlice(gpa, base) catch return 0;
    argv.append(gpa, "--") catch return 0;
    argv.appendSlice(gpa, pats) catch return 0;

    const out = proc.run(gpa, io, argv.items, max_diff_bytes) catch return 0;
    defer out.deinit(gpa);
    if (out.exit_code != 0) return 0;

    var n: u32 = 0;
    var it = std.mem.splitScalar(u8, out.stdout, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len > 0) n += 1;
    }
    return n;
}

/// `git <args>`, run to completion. The caller owns the output.
fn gitRun(gpa: Allocator, io: std.Io, args: []const []const u8, max: usize) Error!proc.Output {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try proc.gitArgv(gpa, &argv, null);
    try argv.appendSlice(gpa, args);

    // Two of these are kept whole and the rest are one failure.
    //
    // A deadline that fired is not a command that answered badly: a caller
    // deciding whether to try something else has to tell them apart. A ref
    // that is not there fails in milliseconds and the next attempt is worth
    // making, while a host that is not answering has already spent the
    // reader's thirty seconds and would spend thirty more.
    //
    // And an allocation that failed is nobody's fallback. `std.process`
    // spawns through the allocator, so `RunError` carries `OutOfMemory`;
    // folded into `GitFailed` it reaches a caller that shrugs a failure off
    // and tries the next thing (`core/gh.zig`) with no memory to do it in.
    const out = proc.run(gpa, io, argv.items, max) catch |err| return switch (err) {
        error.Timeout, error.OutOfMemory => err,
        else => error.GitFailed,
    };
    if (out.exit_code != 0) {
        out.deinit(gpa);
        return error.GitFailed;
    }
    return out;
}

/// The commit two refs diverged from, which is what a pull request is shown
/// against: the base branch's tip would include everything that landed on it
/// since the branch started.
pub fn mergeBase(gpa: Allocator, arena: Allocator, io: std.Io, a: []const u8, b: []const u8) Error![]const u8 {
    const out = try gitRun(gpa, io, &.{ "merge-base", a, b }, 256);
    defer out.deinit(gpa);
    const sha = std.mem.trim(u8, out.stdout, " \t\r\n");
    if (sha.len == 0) return error.GitFailed;
    return arena.dupe(u8, sha);
}

/// Whether a commit is in the object store already.
pub fn hasCommit(gpa: Allocator, io: std.Io, ref: []const u8) bool {
    const spec = std.fmt.allocPrint(gpa, "{s}^{{commit}}", .{ref}) catch return false;
    defer gpa.free(spec);
    const out = gitRun(gpa, io, &.{ "rev-parse", "--verify", "--quiet", spec }, 256) catch return false;
    out.deinit(gpa);
    return true;
}

/// One line of `git remote -v`, which is what tells a remote apart from the
/// repository it points at.
pub const Remote = struct { name: []const u8, url: []const u8 };

/// The remote to fetch a pull request from.
///
/// `want` is the `owner/repo` the request lives on. With a fork, `origin` is
/// the reader's own copy and the request is on `upstream`, so fetching
/// `origin` asks for a ref that repository has never heard of. Null means no
/// preference: `origin`, or the first there is.
pub fn defaultRemote(gpa: Allocator, arena: Allocator, io: std.Io, want: ?[]const u8) Error![]const u8 {
    const out = try gitRun(gpa, io, &.{ "remote", "-v" }, 16 << 10);
    defer out.deinit(gpa);
    return arena.dupe(u8, pickRemote(out.stdout, want) orelse return error.GitFailed);
}

/// `name<tab>url (fetch|push)` per line. Split from the subprocess so the
/// choice has a test that spawns nothing.
///
/// The match is `owner/repo` as a substring, which every URL shape git accepts
/// contains. Looser than parsing each shape, and it cannot pick the wrong
/// remote: two remotes of one repository are the same repository.
pub fn pickRemote(text: []const u8, want: ?[]const u8) ?[]const u8 {
    var first: ?[]const u8 = null;
    var origin: ?[]const u8 = null;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const tab = std.mem.indexOfAny(u8, line, " \t") orelse continue;
        const name = line[0..tab];
        if (name.len == 0) continue;

        if (want) |w| {
            if (w.len > 0 and std.mem.indexOf(u8, line[tab..], w) != null) return name;
        }
        if (origin == null and std.mem.eql(u8, name, "origin")) origin = name;
        if (first == null) first = name;
    }
    return origin orelse first;
}

/// `git fetch <remote> <ref>`, which brings objects and moves nothing else.
/// No refspec, so a bare ref writes `FETCH_HEAD` rather than a local branch:
/// the working tree the reader is standing in is untouched.
pub fn fetchRef(gpa: Allocator, io: std.Io, remote: []const u8, ref: []const u8) Error!void {
    const out = try gitRun(gpa, io, &.{ "fetch", "--no-tags", "--quiet", remote, ref }, 64 << 10);
    out.deinit(gpa);
}

pub const Commit = struct {
    oid: []const u8,
    when_s: i64 = 0,
    subject: []const u8 = "",
    files: u32 = 0,
    added: u32 = 0,
    removed: u32 = 0,
};

/// Oldest first; slices borrow from `text`.
pub const Log = struct {
    text: []u8,
    commits: []Commit,

    pub fn deinit(self: *Log, gpa: Allocator) void {
        gpa.free(self.commits);
        gpa.free(self.text);
        self.* = undefined;
    }
};

pub fn commitLog(gpa: Allocator, io: std.Io, base: []const u8, target: []const u8) Error!Log {
    const range = try std.fmt.allocPrint(gpa, "{s}..{s}", .{ base, target });
    defer gpa.free(range);
    const out = try gitRun(gpa, io, &.{
        "log",                        "--reverse",
        "--diff-merges=first-parent", "--numstat",
        "--format=%x00%H %ct %s",     range,
    }, 8 << 20);
    gpa.free(out.stderr);
    errdefer gpa.free(out.stdout);
    return .{ .text = out.stdout, .commits = try parseLog(gpa, out.stdout) };
}

pub fn parseLog(gpa: Allocator, text: []const u8) Allocator.Error![]Commit {
    var out: std.ArrayList(Commit) = .empty;
    errdefer out.deinit(gpa);
    var records = std.mem.splitScalar(u8, text, 0);
    _ = records.next();
    while (records.next()) |rec| {
        var lines = std.mem.splitScalar(u8, rec, '\n');
        const header = lines.next() orelse continue;
        var head = std.mem.splitScalar(u8, header, ' ');
        const oid = head.next() orelse continue;
        if (oid.len == 0) continue;
        var c: Commit = .{
            .oid = oid,
            .when_s = std.fmt.parseInt(i64, head.next() orelse "", 10) catch 0,
            .subject = std.mem.trim(u8, head.rest(), " \r"),
        };
        while (lines.next()) |line| {
            var it = std.mem.splitScalar(u8, std.mem.trim(u8, line, " \r"), '\t');
            const a = it.next() orelse continue;
            const r = it.next() orelse continue;
            if (it.next() == null) continue;
            c.files += 1;
            c.added +|= std.fmt.parseInt(u32, a, 10) catch 0;
            c.removed +|= std.fmt.parseInt(u32, r, 10) catch 0;
        }
        try out.append(gpa, c);
    }
    return out.toOwnedSlice(gpa);
}

pub fn freePaths(gpa: Allocator, paths: [][]const u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}

const testing = std.testing;

test "a pull request is fetched from the remote that hosts it" {
    // The setup this used to get wrong. `origin` is the reader's fork and the
    // request is on `upstream`, so fetching `origin` asks for a `pull/N/head`
    // that repository has never heard of.
    const forked =
        "origin\thttps://github.com/me/lgtm (fetch)\n" ++
        "origin\thttps://github.com/me/lgtm (push)\n" ++
        "upstream\thttps://github.com/kunkka19xx/lgtm (fetch)\n" ++
        "upstream\thttps://github.com/kunkka19xx/lgtm (push)\n";
    try testing.expectEqualStrings("upstream", pickRemote(forked, "kunkka19xx/lgtm").?);
    // And the reader's own fork is still found when the request is on it.
    try testing.expectEqualStrings("origin", pickRemote(forked, "me/lgtm").?);
}

test "a repository is recognised in every url shape git accepts" {
    const shapes =
        "https\thttps://github.com/o/r.git (fetch)\n" ++
        "scp\tgit@github.com:o/r.git (fetch)\n" ++
        "ssh\tssh://git@github.com/o/r (fetch)\n";
    try testing.expectEqualStrings("https", pickRemote(shapes, "o/r").?);
    try testing.expectEqualStrings("scp", pickRemote("scp\tgit@github.com:o/r.git (fetch)\n", "o/r").?);
    try testing.expectEqualStrings("ssh", pickRemote("ssh\tssh://git@github.com/o/r (fetch)\n", "o/r").?);
}

test "with nothing to match, origin wins and otherwise the first one does" {
    const two =
        "fork\thttps://github.com/me/lgtm (fetch)\n" ++
        "origin\thttps://github.com/them/lgtm (fetch)\n";
    // Listed second and still chosen: the conventional name beats the order.
    try testing.expectEqualStrings("origin", pickRemote(two, null).?);
    // A repository nobody here points at falls back the same way.
    try testing.expectEqualStrings("origin", pickRemote(two, "someone/else").?);

    const no_origin = "fork\thttps://github.com/me/lgtm (fetch)\n";
    try testing.expectEqualStrings("fork", pickRemote(no_origin, null).?);

    // A repository with no remotes has no pull requests to read.
    try testing.expect(pickRemote("", null) == null);
    try testing.expect(pickRemote("\n  \n", "o/r") == null);
}

test "a log reads as commits, oldest first, with their counts" {
    const text = "\x00aaa 100 feat: first one\n\n3\t1\tsrc/a.zig\n-\t-\tlogo.png\n" ++
        "\x00bbb 200 merge main into it\n" ++
        "\x00ccc 300 fix: a subject  with  spaces\n\n0\t4\tsrc/a.zig\n";
    const got = try parseLog(testing.allocator, text);
    defer testing.allocator.free(got);

    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqualStrings("aaa", got[0].oid);
    try testing.expectEqual(@as(i64, 100), got[0].when_s);
    try testing.expectEqualStrings("feat: first one", got[0].subject);
    try testing.expectEqual(@as(u32, 2), got[0].files);
    try testing.expectEqual(@as(u32, 3), got[0].added);
    try testing.expectEqual(@as(u32, 1), got[0].removed);
    try testing.expectEqual(@as(u32, 0), got[1].files);
    try testing.expectEqualStrings("fix: a subject  with  spaces", got[2].subject);
    try testing.expectEqual(@as(u32, 4), got[2].removed);

    const none = try parseLog(testing.allocator, "");
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "porcelain status splits the index side from the working tree" {
    const gpa = std.testing.allocator;
    var st: Stages = .{ .arena = .init(gpa) };
    defer st.deinit();

    // `-z`: NUL after every record, and a rename spends two of them.
    try parseStages(&st, "MM both.txt\x00" ++
        "M  keep.txt\x00" ++
        " M unstaged.txt\x00" ++
        "A  staged_new.txt\x00" ++
        "D  staged_del.txt\x00" ++
        "?? untracked.txt\x00" ++
        "R  new_name.txt\x00old_name.txt\x00");

    try std.testing.expectEqual(Stage.both, st.get("both.txt"));
    try std.testing.expectEqual(Stage.staged, st.get("keep.txt"));
    try std.testing.expectEqual(Stage.unstaged, st.get("unstaged.txt"));
    try std.testing.expectEqual(Stage.staged, st.get("staged_new.txt"));
    try std.testing.expectEqual(Stage.staged, st.get("staged_del.txt"));
    try std.testing.expectEqual(Stage.untracked, st.get("untracked.txt"));

    // A rename is keyed on the new name, which is what `FileDiff.path()`
    // returns for it. The old name is the rename's second field, not a record
    // of its own - read as one it would have become a bogus entry.
    try std.testing.expectEqual(Stage.staged, st.get("new_name.txt"));
    try std.testing.expectEqual(@as(?Stage, null), st.map.get("old_name.txt"));

    // A path nobody mentioned matches the index.
    try std.testing.expectEqual(Stage.unstaged, st.get("never-heard-of.txt"));
}

test "a path with a space keeps its whole name" {
    const gpa = std.testing.allocator;
    var st: Stages = .{ .arena = .init(gpa) };
    defer st.deinit();

    // The reason for `-z`: the textual form would quote and escape this.
    try parseStages(&st, " M src/a file with spaces.zig\x00");
    try std.testing.expectEqual(Stage.unstaged, st.get("src/a file with spaces.zig"));
}

test "an unmerged path is both sides, whatever the letters are" {
    try std.testing.expectEqual(Stage.both, classify('U', 'U'));
    try std.testing.expectEqual(Stage.both, classify('A', 'U'));
    try std.testing.expectEqual(Stage.both, classify('U', 'D'));
}

test "the branch comes out of the status header, whatever shape git gave it" {
    // The plain form, the tracking form, detached, and a repository with no
    // commits. Detached has to come out as `HEAD`, because that is what
    // `rev-parse --abbrev-ref` says at startup - disagreeing would read as a
    // checkout on the first poll and swap the remarks for no reason.
    try std.testing.expectEqualStrings("main", parseBranch("## main"));
    try std.testing.expectEqualStrings("main", parseBranch("## main...origin/main"));
    try std.testing.expectEqualStrings("feat/x", parseBranch("## feat/x...origin/feat/x [ahead 1]"));
    try std.testing.expectEqualStrings("HEAD", parseBranch("## HEAD (no branch)"));
    try std.testing.expectEqualStrings("main", parseBranch("## No commits yet on main"));
    // A file line is not a branch line, so nothing here can be mistaken
    // for one, or the other way round.
    try std.testing.expectEqualStrings("", parseBranch(" M src/ui/app.zig"));
}

test "numstat is kept per path and summed, and a binary file adds nothing" {
    var out: IndexSplit = .{ .arena = .init(testing.allocator) };
    defer out.deinit();
    try parseNumstat(&out, .staged, "12\t4\ta.zig\x00-\t-\tlogo.png\x003\t0\t\x00b.zig\x00c.zig\x00");
    try parseNumstat(&out, .unstaged, "1\t2\ta.zig\x00");

    try testing.expectEqual(Counts{ .added = 15, .removed = 4 }, out.total.staged);
    try testing.expectEqual(Counts{ .added = 1, .removed = 2 }, out.files.get("a.zig").?.unstaged);
    // A rename is keyed on where the file is now.
    try testing.expectEqual(@as(u64, 3), out.files.get("c.zig").?.staged.added);
    try testing.expect(out.files.get("b.zig") == null);
}
