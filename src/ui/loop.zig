// SPDX-License-Identifier: Apache-2.0
//
// The run loop, and everything that owns the terminal: the vaxis screen, the
// input and watch threads, one frame per drained batch, and the handover to
// `$EDITOR`. `ui/app.zig` holds the state and decides what a key means; this
// file is what a key means *to a terminal*.
//
// Splitting them is what makes the state testable without one. Nothing here
// has a unit test, by construction - it is threads, a tty and a child process
// - and nothing in `app.zig` needs a tty, which is where the tests are.

const std = @import("std");
const Allocator = std.mem.Allocator;
const vaxis = @import("vaxis");
const i18n = @import("../i18n/i18n.zig");

const event = @import("../core/event.zig");
const fs = @import("../io/fs.zig");
const input = @import("../io/input.zig");
const metrics = @import("../io/metrics.zig");
const proc = @import("../io/proc.zig");
const tty_mod = @import("../io/tty.zig");
const tired = @import("tired.zig");
const watch = @import("../io/watch.zig");
const git = @import("../core/git.zig");

const bridge = @import("../bridge/bridge.zig");

const config = @import("../config.zig");
const forge_mod = @import("../core/forge.zig");
const app_mod = @import("app.zig");
const thread_mod = @import("thread.zig");
const turns_mod = @import("turns.zig");
const pr_mod = @import("pr.zig");
const recap = @import("recap.zig");
const finder_mod = @import("finder.zig");
const App = app_mod.App;
const outgoing = @import("outgoing.zig");
const notes = @import("notes.zig");
const editor = @import("editor.zig");
const keytext = @import("keytext.zig");
const render = @import("render.zig");
const snapshot = @import("../snapshot/snapshot.zig");
const splash = @import("splash.zig");
const theme_mod = @import("theme.zig");

/// One animation frame. 60 Hz is smooth and is what the terminal can flush;
/// asking for more would spend bandwidth on frames a pane cannot show.
const frame_ms: i64 = 16;

/// What `:tired` paces at once the screen is down.
const resting_ms: i64 = 250;

pub const Options = struct {
    /// Render one frame and exit. What CI and a screenshot need, and the only
    /// way to exercise the render path without a human at a keyboard.
    once: bool = false,
    /// Everything the config file decided. Defaults throughout when there is
    /// no file, which is the case this has to stay fast for.
    cfg: config.Config = .{},
    /// The one line of the config's complaints the status row has space for,
    /// or null when it had none. Shown as a notice on the first frame: a
    /// config error belongs in the status line, never in a refusal to start.
    problems: ?[]const u8 = null,
    /// `--config <path>`, verbatim. Kept so `:config reload` can re-run the
    /// same load the startup did: a reload that quietly went back to the
    /// global file would be reading a file the user said not to read.
    config_path: ?[]const u8 = null,
    /// `--pane <id>`: the multiplexer pane the agent is running in. Beats both
    /// the saved target and the inference, and replaces the saved one, because
    /// it was typed just now and the inference was a guess.
    pane: ?[]const u8 = null,
    /// `--base <ref>`: what the review is *against*. Null is `HEAD`, which is
    /// the working-tree review this tool is otherwise entirely about.
    base: ?[]const u8 = null,
    /// `--target <ref>`: what the review is *of*. Null is the working tree.
    /// Setting it makes the review static, and the three things that watch the
    /// working tree turn themselves off.
    target: ?[]const u8 = null,
    /// The pull request being reviewed, or zero for the working tree. Decides
    /// which comment store the review's remarks belong to.
    pr: u32 = 0,
    /// `owner/repo` for the pull request, so posting needs no second lookup.
    repo: []const u8 = "",
    /// What to call the review in the status row, when two shas would say
    /// nothing. `#13 feat: syntax highlight for json` for a pull request.
    label: []const u8 = "",
};

/// Runs the review UI until the user quits.
pub fn run(gpa: Allocator, io: std.Io, environ: *std.process.Environ.Map, opts: Options) !void {
    var term = try tty_mod.Tty.init(gpa, io, tty_mod.default_buffer_bytes);
    defer term.deinit();
    const w = term.writer();

    var vx = try vaxis.Vaxis.init(io, gpa, environ, .{ .kitty_keyboard_flags = .{} });
    defer vx.deinit(gpa, w);

    try vx.enterAltScreen(w);
    // Nothing vaxis believes is on the screen is: the buffer we just switched
    // to holds whatever the last program to use it left there, and a render
    // that writes only changed cells would leave every one of them showing
    // through wherever this frame is blank.
    vx.queueRefresh();
    // `--once` renders one frame and never reads a key.
    const wheel = opts.cfg.ui.scroll_lines > 0 and !opts.once;
    if (wheel) try tty_mod.enableMouse(w);
    try w.flush();
    // Mouse only. Leaving the alt screen is `vx.deinit`'s job, which runs
    // after this and takes the alt-screen path only while vaxis still believes
    // it is on one: calling `exitAltScreen` here cleared that belief, and the
    // reset then reverse-indexed and erased its way up the *shell's* screen.
    defer {
        if (wheel) tty_mod.disableMouse(w) catch {};
        w.flush() catch {};
    }

    var queue = event.Queue.init(gpa, io);
    defer queue.deinit();

    var app = App.init(gpa, io, &queue);
    defer app.deinit();
    // What `:config reload` loaded last, or null while the app is still on
    // the one `main` opened. Its arena owns the keys, presets, templates and
    // ignore list the app points at, so it outlives every frame drawn from it.
    var live_cfg: ?config.Loader = null;
    defer if (live_cfg) |*l| l.deinit();
    applyConfig(&app, opts.cfg);
    if (opts.base) |b| app.review.base = b;
    app.review.target = opts.target;
    app.review.setLabel(opts.label);
    // Said once, on the first frame, and cleared by the first keystroke like
    // any other notice - long enough to read, and not a modal the user has to
    // dismiss before reviewing anything.
    if (opts.problems) |p| app.notice.set("config: {s}", .{p});

    // Detection is env vars and cannot fail; the target is the part that can,
    // and it resolves lazily on the first send so a pane opened after lgtm
    // started is still reachable.
    var br = bridge.detectIn(gpa, io, environ);
    var saved: SavedTarget = .{};
    // Every multiplexer, not only tmux: `--pane` and the remembered target are
    // about "which pane is the agent in", which is the same question whichever
    // of the three is answering it.
    if (br.panes()) |panes| {
        var saved_buf: [bridge.max_pane_id]u8 = undefined;
        if (bridge.loadTarget(io, gpa, &saved_buf)) |p| {
            panes.setPane(p);
            saved.set(p);
        }
        // Typed just now, so it beats what a previous run inferred. Not
        // recorded as saved: the first send that works is what persists it.
        if (opts.pane) |p| panes.setPane(p);
    }

    var reader = input.Reader.init(&term, &queue);
    reader.wheel_lines = opts.cfg.ui.scroll_lines;
    var winsize: input.WinsizeNotifier = .{ .tty = &term, .queue = &queue };
    // The reader services SIGWINCH on its own wake, because the handler is
    // only allowed to set a flag - see `io/input.zig`.
    reader.winsize = &winsize;
    // One forge call at a time, with one arena for what it is handed and what
    // it brings back.
    var job: ?*Job = null;
    var prep: std.heap.ArenaAllocator = .init(gpa);
    // Quitting joins the worker, so a call still running holds the exit until
    // it ends. Bounded rather than unbounded now that every subprocess has a
    // deadline; cancelling outright would mean detaching the thread rather
    // than joining it, and detaching means the arena below cannot be freed.
    defer {
        if (job) |running| running.finish();
        prep.deinit();
    }

    // The directories git tracks, for the doorbell. Asked once: a new one
    // appearing is caught by its parent, which is why the ancestors are in the
    // set too. A failure here is not one - `notify.open` is handed nothing and
    // the watcher polls, which is what it did before there was a doorbell.
    const watch_dirs: [][]const u8 = git.trackedDirs(gpa, io) catch &.{};
    defer if (watch_dirs.len > 0) git.freePaths(gpa, @constCast(watch_dirs));
    var watcher = watch.Watcher.init(gpa, io, &queue, .{
        .quiet_ms = watch.default_quiet_ms,
        .watch_dirs = watch_dirs,
    });
    // A static review has nothing to watch: both sides are trees, and a
    // watcher on a working tree the reader cannot see would re-diff away the
    // thing they came to read.
    const live = opts.target == null;
    var phone: PhoneWatch = .{ .io = io, .queue = &queue };
    if (!opts.once) {
        winsize.register() catch {};
        // How wide every row is measured, before the thread that reads and the
        // first frame - `io/input.zig` says why. `caps` as well as the screen,
        // because a resize copies the one into the other.
        if (reader.clusters(w)) {
            vx.caps.unicode = .unicode;
            vx.screen.width_method = .unicode;
        }
        try reader.start();
        if (live) watcher.start() catch {};
        phone.start();
    }
    defer if (!opts.once) phone.stop();
    defer {
        if (!opts.once) {
            // Before the reader stops, so the last thing to touch the flag is
            // gone by the time this frame is.
            winsize.unregister();
            reader.stop();
        }
        // `deinit`, not `stop`: stopping only joins the thread. The poller
        // still holds a duped path per watched file in `prev` and `pending`,
        // and those are what a leak check sees on exit. Unconditional because
        // deinit of a watcher that never started is a no-op.
        watcher.deinit();
    }

    // Sized once here and again only when a resize event says so. Calling
    // `vx.resize` per frame reallocates both screen buffers and throws away
    // `screen_last` - which is the damage-tracking baseline - so every
    // keystroke repainted every cell. That is what a flickering terminal is.
    var ws = term.winsize() catch tty_mod.Winsize{ .cols = 80, .rows = 26, .x_pixel = 0, .y_pixel = 0 };
    try vx.resize(gpa, w, ws);
    // Resize events keep this in step from here on; the app needs the width
    // because a wrapped row is more screen rows than one (`ui/wrap.zig`).
    app.vp.cols = ws.cols;

    // Before the first diff, so lgtm's own state never appears in it. Repairs
    // a `.lgtm/` left behind by a version that did not write the ignore; a no-op
    // in a repo lgtm has never written to.
    fs.ensureSelfIgnore(io);
    recap.trim(gpa, io);
    // Notes outlive the process: the whole point of `.lgtm/` is that killing
    // the pane costs scroll position and nothing else.
    app.pr.number = opts.pr;
    app.pr.repo_len = @intCast(@min(opts.repo.len, app.pr.repo.len));
    @memcpy(app.pr.repo[0..app.pr.repo_len], opts.repo[0..app.pr.repo_len]);
    // Before the comments are read, because the branch is what says which
    // file they are in. One subprocess, here only: from here the watcher
    // reads the branch out of the `git status` it was running anyway.
    var branch_buf: [256]u8 = undefined;
    app.setBranch(git.currentBranch(gpa, io, null, &branch_buf));
    notes.loadComments(&app);
    notes.loadPhone(&app);
    // The store needs an environment to run git in, which only this layer has.
    // Opened before the first diff so `.lgtm/state.json` is read once, and the
    // mark picked up after it, when there are files to attach it to.
    // Off for a static review, along with the mark below. Both are about the
    // working tree changing, and in a two-tree review nothing does: a turn
    // snapshotted while the reader is looking at two commits would record work
    // that has no relationship to what is on their screen, and a mark would
    // say "since I last looked" about a tree they are not looking at.
    if (live) {
        app.snap = snapshot.Store.open(gpa, io, environ);
        // After `open`, which builds the store: the cap is policy the config
        // owns and the store only applies.
        if (app.snap) |*store| store.keep = opts.cfg.snapshot.keep;
    }

    try app.rediff();
    if (live) turns_mod.restoreMark(&app);
    // After the first diff, because the path list is what it needs, and before
    // the agent has had a chance to write anything - which is the whole point.
    turns_mod.takeBaseline(&app);

    while (!app.quit) {
        // A SIGWINCH that never reached the queue leaves the screen wider
        // than the pane, and the terminal then wraps every row vaxis writes:
        // one rule becomes two, one line of code becomes two. The reader
        // services the flag on its own wake, so this only catches the pane
        // with no pollable descriptor - but there it is the difference
        // between correcting on the next event and staying wrong all session.
        if (term.winsize()) |now| {
            if (now.cols != ws.cols or now.rows != ws.rows) {
                ws = now;
                try vx.resize(gpa, w, ws);
                try app.handle(
                    .{ .resize = .{ .cols = ws.cols, .rows = ws.rows } },
                    render.bodyHeight(ws.rows, app.vp.zen),
                );
            }
        } else |_| {}

        // Once for the iteration: every use below is the same answer, and a
        // resize inside `applyEvents` is picked up by the next pass.
        const body = render.bodyHeight(ws.rows, app.vp.zen);
        app.clampScroll(body);

        try drawFrame(&app, &vx, w, body);
        if (opts.once) break;

        // After the frame, deliberately. The call blocks on the network for
        // about a second, and a reader who pressed a key and saw nothing
        // assumes the key missed. Armed by the command, performed here, so the
        // notice saying it is happening is already on screen.
        // Started after the frame that says it is happening, on a worker so
        // the spinner keeps turning, and collected on a later pass.
        if (job == null) {
            // A read and a post go the same way: the same second, the same
            // answer owed.
            const want: ?pr_mod.Want = if (app.pr.want) |armed| blk: {
                app.pr.want = null;
                break :blk armed;
            } else if (app.pr.pending) |req| blk: {
                app.pr.pending = null;
                break :blk pr_mod.prepare(&app, prep.allocator(), req);
            } else null;

            if (want) |asking| {
                job = Job.start(app.forge, gpa, io, prep.allocator(), asking) catch blk: {
                    app.busy = null;
                    app.notice.set("could not start that", .{});
                    break :blk null;
                };
            } else if (app.busy != null and app.pr.want == null and app.pr.pending == null) {
                // Preparing refused and said why, so the spinner must go.
                app.busy = null;
            }
        }
        if (job) |running| {
            if (running.done.load(.acquire)) {
                try pr_mod.apply(&app, running.want, running.got);
                running.finish();
                job = null;
                _ = prep.reset(.retain_capacity);
                continue;
            }
        }

        // Two ways to wait. Settled, the loop blocks - a review pane is idle
        // almost all of the time and should cost nothing while it is. With the
        // viewport still catching up it paces itself instead, and goes back to
        // blocking the moment it arrives.
        if (app.animating(body)) {
            const events = try queue.tryDrain(gpa);
            defer gpa.free(events);
            if (events.len == 0) {
                app.stepAnim(pace(io, &queue, frame_ms), body);
            } else {
                // Whether this cancels what is in flight is the command's
                // decision, not the loop's: another jump adds to it and the
                // two travel together, anything else arrives at once. See
                // `App.run`.
                try applyEvents(&app, &vx, w, gpa, &ws, events);
            }
        } else {
            const events = try queue.drain(gpa);
            defer gpa.free(events);
            if (events.len == 0) break; // queue closed
            try applyEvents(&app, &vx, w, gpa, &ws, events);
        }

        // Before the send, because the point of picking a pane is to send to
        // it: the picker sets both in one keystroke.
        if (app.finder_state.want_target) |id| {
            app.finder_state.want_target = null;
            if (br.panes()) |p| {
                p.setPane(id);
                // Inference has been overruled by a person, so it must not run
                // again and quietly disagree.
                p.tried = true;
            }
        }

        if (app.finder_state.want_panes) {
            app.finder_state.want_panes = false;
            const cx: bridge.Ctx = .{ .gpa = app.gpa, .io = app.io, .w = w };
            if (!offerPanes(&app, &br, cx, null)) {
                app.notice.set("no other {s} to send to", .{i18n.word(br.unit())});
            } else {
                app.notice.set("pick the {s} sends go to", .{i18n.word(br.unit())});
            }
        }

        if (app.want_send) |how| {
            app.want_send = null;
            try deliver(&app, &br, w, how, &saved);
        }

        if (app.want_tired) {
            app.want_tired = false;
            try playTired(&app, &vx, w, io, &queue);
        }

        if (app.want_editor) {
            app.want_editor = false;
            _ = try openEditor(&app, &vx, &term, w, environ, &reader, opts, app.editTarget());
            // The screen belongs to the editor until it exits; nothing vaxis
            // drew is still on it, so the damage baseline is a lie.
            vx.queueRefresh();
        }

        if (app.want_config) |what| {
            app.want_config = null;
            switch (what) {
                .reload => reloadConfig(&app, gpa, io, environ, opts, &live_cfg),
                .edit => |scope| {
                    var scratch: std.heap.ArenaAllocator = .init(gpa);
                    defer scratch.deinit();
                    if (configTarget(&app, scratch.allocator(), environ, io, opts, scope)) |path| {
                        const ran = try openEditor(&app, &vx, &term, w, environ, &reader, opts, .{
                            .path = path,
                            .line = 0,
                        });
                        vx.queueRefresh();
                        // The point of the command: save, quit, keys are live.
                        // Only where one ran, or the reload's notice would sit
                        // on top of the one saying why none did.
                        if (ran) reloadConfig(&app, gpa, io, environ, opts, &live_cfg);
                    }
                },
            }
        }
    }
}

/// The file `:config edit` opens, written out as the starter first if it is
/// not there - so the reader is uncommenting rather than remembering section
/// names. Null when there is nowhere to write or the write failed, both said
/// on the status line rather than by opening an editor on nothing.
fn configTarget(
    app: *App,
    arena: Allocator,
    environ: *const std.process.Environ.Map,
    io: std.Io,
    opts: Options,
    scope: config.Scope,
) ?[]const u8 {
    const path = config.pathFor(arena, environ, opts.config_path, scope) orelse {
        app.notice.set("no config path - set $XDG_CONFIG_HOME or $HOME", .{});
        return null;
    };
    if (fs.fileExists(io, path)) return path;

    // The state-dir writer is what puts the `.lgtm/.gitignore` beside it, and
    // that ignore is what keeps the config shared. Both create parents.
    const wrote = if (std.mem.eql(u8, path, config.repo_path))
        fs.writeStateFile(io, path, config.starter)
    else
        fs.writeFile(io, path, config.starter);
    wrote catch |err| {
        app.notice.set("cannot write {s}: {t}", .{ path, err });
        return null;
    };
    return path;
}

/// The pane id currently on disk. A target that changes mid-session - the
/// agent's pane died and its replacement was inferred - is persisted, and one
/// that has not changed is not rewritten on every send.
const SavedTarget = struct {
    buf: [bridge.max_pane_id]u8 = undefined,
    len: usize = 0,

    fn matches(self: *const SavedTarget, id: []const u8) bool {
        return std.mem.eql(u8, self.buf[0..self.len], id);
    }

    fn set(self: *SavedTarget, id: []const u8) void {
        self.len = @min(id.len, self.buf.len);
        @memcpy(self.buf[0..self.len], id[0..self.len]);
    }
};

/// Performs a composed payload. Which bridge, and whether it degraded, is the
/// bridge's business; what the status line says about it is this file's.
/// Opens the pane picker over what inference would not choose between.
///
/// Returns false when there is nothing to offer - no multiplexer, a listing
/// that failed, or a session holding no pane but ours - and the caller falls
/// back to saying so. Best effort on the way in as well: a picker that could
/// not be built is not worth an error, because the text is already safe on the
/// clipboard by the time this runs.
fn offerPanes(app: *App, br: *bridge.Bridge, cx: bridge.Ctx, text: ?[]const u8) bool {
    var scratch: std.heap.ArenaAllocator = .init(app.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const found = br.candidates(cx, arena) catch return false;
    if (found.len == 0) return false;

    // Where sends go now, so the picker can mark it and open on it. Read
    // before the rows are built because it is the only thing here the bridge
    // knows and the list does not.
    const current = if (br.panes()) |p| p.pane() else null;

    var rows: std.ArrayList(finder_mod.PaneRow) = .empty;
    for (found) |c| {
        // Everything the backend knew, handed over as parts: what the row
        // ends up looking like, and in what order, is the picker's decision.
        rows.append(arena, .{
            .id = c.id,
            .where = c.where,
            .command = c.command,
            .title = c.title,
            .session = c.session,
            .here = c.same_session,
            .agent = bridge.Bridge.looksLikeAgent(c.command),
            .target = if (current) |t| std.mem.eql(u8, c.id, t) else false,
            .preview = c.preview,
        }) catch continue;
    }
    if (rows.items.len == 0) return false;

    finder_mod.openPanePicker(app, rows.items, text) catch return false;
    return true;
}

fn deliver(
    app: *App,
    br: *bridge.Bridge,
    w: *std.Io.Writer,
    how: App.Delivery,
    saved: *SavedTarget,
) !void {
    var from = app.outgoing_from;
    app.outgoing_from = .{};
    const text = outgoing.payload(app);
    if (text.len == 0) return;

    const cx: bridge.Ctx = .{ .gpa = app.gpa, .io = app.io, .w = w };
    const res = switch (how) {
        .send => br.sendText(cx, text),
        .copy => br.copyText(cx, text),
    } catch |err| {
        switch (err) {
            // The one case the user can act on, so it says what to do rather
            // than what went wrong. Inference has already declined: the window
            // holds more than the two panes it can be sure about.
            // Both halves follow the terminal the reader is in: kitty calls
            // its splits windows, and `%3` is not an id anywhere but tmux. A
            // message using another terminal's vocabulary sends someone
            // looking through documentation for a word it does not contain.
            // Inference has already declined: there is more than the one
            // other pane it can be sure of. Declining is the right answer for
            // a machine and the wrong one for a person, who can see their own
            // screen - so the list it refused to choose from is offered.
            //
            // The clipboard first, always. Whatever happens to the picker, the
            // reader's text must not be the thing that goes missing.
            error.NoTarget => {
                if (br.copyText(cx, text)) |_| {
                    if (how == .send) {
                        recap.record(app, .{ .kind = .copied, .id = from.id, .replaces = from.replaces, .text = text });
                        from.replaces = .copied;
                    }
                } else |_| {}
                if (offerPanes(app, br, cx, text)) {
                    app.finder_state.pending_from = from;
                    app.notice.set("no {s} found - copied, and pick one below", .{i18n.word(br.unit())});
                    return;
                }
                app.notice.set("no agent {s}: copied - restart with --pane {s}", .{
                    i18n.word(br.unit()),
                    switch (br.*) {
                        .tmux => "%N",
                        .herdr => "w1:p1",
                        else => "N",
                    },
                });
            },
            error.Multiline => app.notice.set("refusing to send a multi-line payload", .{}),
            else => app.notice.set("bridge: {t}", .{err}),
        }
        return;
    };

    switch (res) {
        .sent => |pane| {
            // Only a target that has actually worked is persisted: writing a
            // guess down would make the next run inherit a wrong pane and
            // start by sending the user's first reference to the clipboard.
            if (!saved.matches(pane)) {
                bridge.saveTarget(app.io, pane);
                saved.set(pane);
            }
            app.notice.set("sent to {s}", .{pane});
            recap.record(app, .{ .kind = .sent, .id = from.id, .replaces = from.replaces, .text = text });
        },
        .copied => |why| {
            if (why) |reason|
                app.notice.set("{s}: copied to the clipboard instead", .{i18n.word(reason)})
            else
                app.notice.set("copied to the clipboard", .{});
            if (how == .send) recap.record(app, .{ .kind = .copied, .id = from.id, .replaces = from.replaces, .text = text });
        },
    }
}

/// A forge call in flight, one at a time.
///
/// The worker touches nothing the main thread can see: arguments by value, and
/// the answer published with a release store the loop acquires. The same shape
/// `io/watch.zig` has used to run `git status` off this thread since v0.2.
const Job = struct {
    thread: std.Thread,
    done: std.atomic.Value(bool),
    /// Which forge to ask. Copied by value like every other argument: the
    /// worker must touch nothing the main thread can still change.
    forge: forge_mod.Forge,
    want: pr_mod.Want,
    got: pr_mod.Got,
    gpa: Allocator,
    /// The loop's, not this job's. One job at a time and the main thread
    /// leaves it alone while that runs, which is what makes one arena enough.
    arena: Allocator,
    io: std.Io,

    fn start(f: forge_mod.Forge, gpa: Allocator, io: std.Io, arena: Allocator, want: pr_mod.Want) !*Job {
        const self = try gpa.create(Job);
        self.* = .{
            .thread = undefined,
            .done = .init(false),
            .forge = f,
            .want = want,
            .got = .{ .failed = .failed },
            .gpa = gpa,
            .arena = arena,
            .io = io,
        };
        self.thread = std.Thread.spawn(.{}, work, .{self}) catch |err| {
            gpa.destroy(self);
            return err;
        };
        return self;
    }

    fn work(self: *Job) void {
        self.got = pr_mod.fetch(self.forge, self.gpa, self.arena, self.io, self.want);
        self.done.store(true, .release);
    }

    fn finish(self: *Job) void {
        self.thread.join();
        self.gpa.destroy(self);
    }
};

/// One animation frame's worth of waiting, and the real time it took.
///
/// Slept in slices with the queue checked between, for the same reason
/// `io/watch.zig` slices its interval - a keystroke arriving mid-animation
/// should wait a slice, not a whole frame.
fn pace(io: std.Io, queue: *event.Queue, ms: i64) f32 {
    const slice: i64 = 4;
    const start: std.Io.Timestamp = .now(io, .awake);
    var slept: i64 = 0;
    while (slept < ms) : (slept += slice) {
        std.Io.sleep(io, .fromMilliseconds(@min(slice, ms - slept)), .awake) catch break;
        if (queue.pending()) break;
    }
    return since(io, start);
}

/// The same wait, uninterrupted: for an animation that is already the answer
/// to what is on the queue.
fn tick(io: std.Io, ms: i64) f32 {
    const start: std.Io.Timestamp = .now(io, .awake);
    std.Io.sleep(io, .fromMilliseconds(ms), .awake) catch {};
    return since(io, start);
}

/// Measured rather than assumed: a terminal slow to flush would otherwise
/// stretch every animation out behind it.
fn since(io: std.Io, start: std.Io.Timestamp) f32 {
    const ns = start.durationTo(.now(io, .awake)).nanoseconds;
    return @as(f32, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// A drained batch, applied. Shared by the two waits above so that pacing an
/// animation cannot drift from blocking on a keystroke.
fn applyEvents(
    app: *App,
    vx: *vaxis.Vaxis,
    w: *std.Io.Writer,
    gpa: Allocator,
    ws: *tty_mod.Winsize,
    events: []const event.Event,
) !void {
    for (events) |ev| {
        if (ev == .resize) {
            ws.* = .{ .cols = ev.resize.cols, .rows = ev.resize.rows, .x_pixel = 0, .y_pixel = 0 };
            try vx.resize(gpa, w, ws.*);
        }
        try app.handle(ev, render.bodyHeight(ws.rows, app.vp.zen));
    }
}

/// Everything the config file decides, poured into the app.
///
/// A function rather than a run of assignments in `run` because `:config
/// reload` calls it again, and a setting that lands in only one of the two
/// places is a setting that silently needs a restart.
///
/// Not here: mouse reporting and `wheel_lines`, negotiated with the terminal
/// once at startup. `reloadConfig` names `scroll_lines` as skipped instead.
fn applyConfig(app: *App, cfg: config.Config) void {
    // A process global, set here anyway: it is read at render time.
    i18n.lang = cfg.ui.language;
    app.nav = cfg.nav;
    app.wrap = cfg.ui.wrap;
    app.list_preview = cfg.ui.preview;
    app.file_list.fixed = cfg.ui.fixed_list;
    app.layout = cfg.diff.layout;
    app.split_min_width = cfg.diff.split_min_width;
    app.expand_lines = cfg.diff.expand_lines;
    app.highlight = switch (cfg.diff.highlight) {
        .gutter => .gutter,
        .line => .line,
    };
    app.vp.metrics.tab = cfg.ui.tab_width;
    app.vp.scroll_anim.budget_ms = cfg.ui.scroll_ms;
    app.vp.cursor_anim.budget_ms = cfg.ui.cursor_ms;
    app.km.bindings = cfg.keys;
    app.presets_cfg = cfg.presets;
    app.comments_inline = cfg.ui.comments == .inline_;
    app.compose_at = switch (cfg.ui.compose) {
        .bottom => .bottom,
        .top => .top,
        .centre => .centre,
    };
    app.templates = cfg.templates;
    app.review.ignore = cfg.ignore;
    app.theme = cfg.theme;
    app.theme_name = cfg.theme_name;
    app.glyphs = switch (cfg.ui.icons) {
        .unicode => theme_mod.Glyphs.unicode,
        .ascii => theme_mod.Glyphs.ascii,
        .nerd => theme_mod.Glyphs.nerd,
    };
}

/// `:config reload`, and what `:config edit` runs on the way back.
///
/// A re-run of what startup does, which is the design: merge order, override
/// rules and problem reporting stay one code path, so a reload and a restart
/// cannot drift. It is a restart, not an undo - a `[keys]` entry that now
/// conflicts falls back to that command's default, not to what the session had.
///
/// `live` holds the loader whose arena the app's slices point into. The new
/// one is applied before the old is freed: until `applyConfig` returns, the
/// app is still reading the old arena.
fn reloadConfig(
    app: *App,
    gpa: Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    opts: Options,
    live: *?config.Loader,
) void {
    const next = config.load(gpa, io, environ, opts.config_path);
    applyConfig(app, next.cfg);
    if (live.*) |*old| old.deinit();
    live.* = next;
    const now = &live.*.?;

    // The rows were built from the old bindings, tab width and wrap.
    app.rediff() catch {};

    var buf: [192]u8 = undefined;
    if (now.summary(&buf)) |p| return app.notice.set("config: {s}", .{p});
    // Named: a reader who just changed it and saw "config reloaded" would
    // conclude the setting does nothing.
    if (now.cfg.ui.scroll_lines != opts.cfg.ui.scroll_lines) {
        return app.notice.set("config reloaded - scroll_lines needs a restart", .{});
    }
    app.notice.set("config reloaded", .{});
}

/// Hands the terminal to `$EDITOR` and takes it back.
///
/// Order matters in both directions and every step has a failure that looks
/// like a hang if it is skipped: stop reading input (or the reader and the
/// editor race for keystrokes), leave the alt screen (or the editor draws over
/// the diff), restore the shell's termios (or the editor starts with no echo).
/// Coming back is the same list reversed, and it runs even when the spawn
/// failed - a `lgtm` that returns to a raw terminal is one the user has to
/// `reset`.
///
/// The target is handed in rather than taken from the cursor, because
/// `:config edit` opens a file that has nothing to do with the diff. Returns
/// whether an editor actually ran, which is what tells that caller apart from
/// one that has an error notice to leave on screen.
fn openEditor(
    app: *App,
    vx: *vaxis.Vaxis,
    term: *tty_mod.Tty,
    w: *std.Io.Writer,
    environ: *std.process.Environ.Map,
    reader: *input.Reader,
    opts: Options,
    want: ?App.EditTarget,
) !bool {
    const target = want orelse {
        app.notice.set("nothing here to open", .{});
        return false;
    };

    var scratch: std.heap.ArenaAllocator = .init(app.gpa);
    defer scratch.deinit();
    const spec = editor.specFrom(environ);
    const argv = try editor.argv(scratch.allocator(), spec, target.path, target.line) orelse {
        app.notice.set("$EDITOR is empty", .{});
        return false;
    };

    // Where the read cannot be interrupted, the reader would keep the tty and
    // eat the editor's input. Refusing is the honest outcome; silently opening
    // an editor that ignores half the keystrokes is not.
    if (!opts.once and !reader.pollable) {
        app.notice.set("cannot suspend input on this terminal", .{});
        return false;
    }

    if (!opts.once) reader.stop();
    // The editor is about to own the terminal, and does not read the wheel.
    const wheel = opts.cfg.ui.scroll_lines > 0 and !opts.once;
    if (wheel) tty_mod.disableMouse(w) catch {};
    vx.exitAltScreen(w) catch {};
    w.flush() catch {};
    term.suspendRaw();

    // A failed spawn still walks the restore below, or the reader is left on
    // a raw terminal - so it is recorded rather than returned from here.
    var ran = true;
    const code = proc.runInherit(app.io, argv) catch |err| blk: {
        app.notice.set("{s}: {t}", .{ spec, err });
        ran = false;
        break :blk @as(u8, 0);
    };

    term.resumeRaw();
    vx.enterAltScreen(w) catch {};
    // The editor owned the screen; none of what is on it is ours.
    vx.queueRefresh();
    if (wheel) tty_mod.enableMouse(w) catch {};
    w.flush() catch {};
    if (!opts.once) try reader.start();

    if (code != 0 and app.notice.len == 0) {
        app.notice.set("{s} exited with {d}", .{ spec, code });
    }
    // The user very likely changed the file, and the watcher may or may not
    // have seen it while we were not draining events.
    try app.rediff();
    return ran;
}

/// `:tired`. The last drawn screen falls to the floor and stays down until an
/// event sends it back up. Drawn here rather than in `App` for the reason
/// `$EDITOR` is handed the terminal here: the loop owns the screen.
///
/// Nothing times out. A break that ends itself is not a break.
fn playTired(
    app: *App,
    vx: *vaxis.Vaxis,
    w: *std.Io.Writer,
    io: std.Io,
    queue: *event.Queue,
) !void {
    const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
    var fall = try tired.capture(app.gpa, &vx.screen, @intCast(@mod(now, 1_000_000_007)));
    defer fall.deinit(app.gpa);

    const win = vx.window();
    while (!fall.back()) {
        // The event stays on the queue: this is the answer to it, not instead
        // of it.
        if (queue.pending()) fall.rise();

        win.clear();
        win.hideCursor();
        fall.draw(win);
        // Down, only the clock moves, so the frames slow to what a seconds
        // counter needs. Rising, the queue is not watched at all: it is
        // already pending, and every sleep would return at once.
        const dt = switch (fall.phase) {
            .rise => tick(io, frame_ms),
            .fall => blk: {
                if (!fall.quiet()) break :blk pace(io, queue, frame_ms);
                fall.plaque(win, app.theme, app.glyphs);
                break :blk pace(io, queue, resting_ms);
            },
        };
        try vx.render(w);
        try w.flush();
        fall.step(dt);
    }
    // Nothing vaxis believes is on the screen still is.
    vx.queueRefresh();
}

fn frameOf(app: *App, win: vaxis.Window, arena: Allocator) render.Frame {
    return .{ .win = win, .arena = arena, .theme = app.theme, .glyphs = app.glyphs, .tab = app.vp.metrics.tab };
}

fn drawFrame(app: *App, vx: *vaxis.Vaxis, w: *std.Io.Writer, body: u16) !void {
    const frame = metrics.span(.frame);
    defer frame.end();

    const arena = app.frame_arena.allocator();
    const win = vx.window();
    // Only known once the terminal has answered the capability query, so it is
    // read per frame rather than captured at startup.
    app.vp.metrics.method = vx.screen.width_method;

    if (app.view(body)) |v| {
        var shown = v;
        var hint_buf: [256]u8 = undefined;
        shown.hints = try arena.dupe(u8, keytext.hints(app.km.bindings, app.mode, &hint_buf));
        shown.bindings = app.km.bindings;
        shown.help = try app.help.view(app.mode, app.km.bindings, arena);
        shown.thread = try thread_mod.view(app, arena);
        shown.files = try app.file_list.view(app.mode, app.pick_list.items, finder_mod.listCurrent(app), app.km.bindings, try pr_mod.askText(app, arena), arena);
        try render.draw(frameOf(app, win, arena), shown);
    } else {
        win.clear();
        // Told there is no repository, the first thing worth knowing is which
        // directory is meant - a reader in the wrong one finds out instantly,
        // and a reader in the right one draws the other conclusion themselves.
        var cwd_buf: [4096]u8 = undefined;
        const where: ?[]const u8 = if (app.review.no_repo) fs.cwdPath(app.io, &cwd_buf) else null;
        try splash.draw(
            frameOf(app, win, arena),
            app.km.bindings,
            if (app.review.no_repo) splash.no_repo else splash.clean,
            where,
            if (app.review.no_repo) splash.no_repo_hint else null,
        );
        // An empty review is exactly when a reader is most likely to want the
        // key list - there is nothing on screen to learn the keys from.
        // Both overlays float over the empty screen too: a review with nothing
        // in it is exactly when a reader wants to know what the keys are, and
        // an empty file list still has to say that it is empty.
        if (try app.help.view(app.mode, app.km.bindings, arena)) |hv| {
            try render.drawHelpPopup(frameOf(app, win, arena), hv, 0, win.height);
        }
        // And the thread, for the same reason: a comment outlives the change
        // it was written against, so a review with nothing in it can still
        // have a conversation to read.
        if (try thread_mod.view(app, arena)) |tv| {
            try render.drawThread(frameOf(app, win, arena), tv, 0, win.height);
        }
        // The compose box floats here too: with nothing to review there is
        // still an agent to talk to, and the box opens empty rather than
        // refusing. Drawn *before* the overlays it opens, the same order the
        // diff path uses - drawing it last painted it over the file list it
        // had just summoned.
        var room_top: u16 = 0;
        var room = win.height;
        if (app.compose.open) {
            const cv = outgoing.composeView(app, arena);
            try render.drawCompose(frameOf(app, win, arena), cv, 0, win.height);
            if (render.composeBox(frameOf(app, win, arena), cv, 0, win.height)) |box| {
                room_top = box.roomTop(0, win.height);
                room = box.room(0, win.height);
            }
        }
        if (try app.file_list.view(app.mode, app.pick_list.items, finder_mod.listCurrent(app), app.km.bindings, try pr_mod.askText(app, arena), arena)) |fv| {
            try render.drawFileList(frameOf(app, win, arena), fv, room_top, room);
        }
        // The bottom row is the prompt when one is open, and whatever the last
        // keystroke had to say otherwise. Without it `:q` is typed blind: the
        // splash owns the whole window, so a line with nowhere to go is a line
        // the reader never sees.
        if (win.height > 0) {
            const f = frameOf(app, win, arena);
            if (app.prompt.open) {
                render.drawPromptLine(f, .{
                    .prefix = app.prompt.kind.prefix(),
                    .text = app.prompt.text(),
                }, win.height - 1);
            } else if (app.notice.text().len > 0) {
                f.put(win.height - 1, 1, app.notice.text(), f.theme.notice);
            }
        }
    }

    const render_span = metrics.span(.render);
    try vx.render(w);
    render_span.end();
    try w.flush();

    // After render and flush, never before: the cells above point into this
    // arena.
    _ = app.frame_arena.reset(.retain_capacity);
}

// The modules only the loop reaches. See the note in `app.zig`: a module whose
// tests nothing references is a module whose tests never run.
test {
    _ = bridge;
    _ = editor;
    _ = splash;
    _ = tired;
    _ = @import("path.zig");
}

/// `lgtm serve`'s files in `.lgtm/`, which git ignores and so the watcher never reports.
const PhoneWatch = struct {
    io: std.Io,
    queue: *event.Queue,
    running: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(self: *PhoneWatch) void {
        self.running.store(true, .release);
        self.thread = std.Thread.spawn(.{}, poll, .{self}) catch null;
    }

    fn stop(self: *PhoneWatch) void {
        self.running.store(false, .release);
        if (self.thread) |t| t.join();
    }

    /// Whether a phone is attached, not every heartbeat, so the screen redraws only on a change.
    fn poll(self: *PhoneWatch) void {
        var last = self.state();
        while (self.running.load(.acquire)) {
            std.Io.sleep(self.io, .fromMilliseconds(1000), .awake) catch return;
            const now = self.state();
            if (!std.meta.eql(now, last)) self.queue.push(.phone) catch {};
            last = now;
        }
    }

    fn state(self: *PhoneWatch) struct { bool, ?fs.Meta } {
        return .{ notes.phoneFresh(self.io), fs.statFile(self.io, ".lgtm/phone.jsonl") };
    }
};
