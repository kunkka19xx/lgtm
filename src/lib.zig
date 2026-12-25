// SPDX-License-Identifier: Apache-2.0
//
// The headless library surface. Rooted at src/ so that modules spanning core/
// and io/ resolve, and so harness executables can depend on one module rather
// than assembling a graph each time.
//
// Terminal-facing modules (io/tty.zig, ui/) are deliberately absent: they pull
// in vaxis, and the parts the build order calls headless-testable must not
// drag a TUI dependency into a harness.

pub const fs = @import("io/fs.zig");
pub const proc = @import("io/proc.zig");
pub const forge = @import("core/forge.zig");
pub const gh = @import("core/gh.zig");
pub const metrics = @import("io/metrics.zig");
pub const watch = @import("io/watch.zig");

pub const buffer = @import("text/buffer.zig");
pub const edit = @import("text/edit.zig");

pub const anchor = @import("core/anchor.zig");
pub const checkpoint = @import("core/checkpoint.zig");
pub const gitobj = @import("snapshot/gitobj.zig");
pub const snapshot = @import("snapshot/snapshot.zig");
pub const timeline = @import("snapshot/timeline.zig");
pub const comments = @import("core/comments.zig");
pub const journal = @import("core/journal.zig");
pub const json = @import("core/json.zig");
pub const review = @import("core/review.zig");
pub const event = @import("core/event.zig");
pub const binary = @import("core/binary.zig");
pub const diff = @import("core/diff.zig");
pub const expand = @import("core/expand.zig");
pub const git = @import("core/git.zig");
pub const hunk = @import("core/hunk.zig");
pub const source = @import("core/source.zig");
pub const suggest = @import("core/suggest.zig");
pub const testrisk = @import("core/testrisk.zig");

pub const lexer = @import("syntax/lexer.zig");
pub const highlight = @import("syntax/highlight.zig");

pub const i18n = @import("i18n/i18n.zig");

test {
    _ = fs;
    _ = proc;
    _ = metrics;
    _ = watch;
    _ = buffer;
    _ = edit;
    _ = anchor;
    _ = checkpoint;
    _ = gitobj;
    _ = snapshot;
    _ = timeline;
    _ = comments;
    _ = journal;
    _ = json;
    _ = review;
    _ = event;
    _ = binary;
    _ = diff;
    _ = expand;
    _ = git;
    _ = hunk;
    _ = source;
    _ = testrisk;
    _ = lexer;
    _ = highlight;
    _ = i18n;
}
