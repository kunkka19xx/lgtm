// SPDX-License-Identifier: Apache-2.0
//
// Owns the terminal handle and the buffered writer handed to the renderer.
// ui/ receives the writer as a parameter and never constructs one.

const std = @import("std");
const builtin = @import("builtin");
const vaxis = @import("vaxis");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// One flush per frame is the budget. Sized so a full
/// repaint with styling never forces an early flush.
pub const default_buffer_bytes = 256 << 10;

pub const Winsize = vaxis.Winsize;

/// Press and release with SGR coordinates. Not `1002` or `1003`: motion
/// reporting is a sequence per cell the pointer crosses, and nothing reads one.
/// tmux forwards the wheel only to a pane that has asked for the mouse.
const mouse_on = "\x1b[?1000;1006h";
const mouse_off = "\x1b[?1000;1006l";

pub fn enableMouse(w: *Io.Writer) !void {
    try w.writeAll(mouse_on);
}

/// Pairs with every `enableMouse`, `$EDITOR` included: a terminal still
/// reporting to a program that does not read it types the sequences into
/// whatever is being edited.
pub fn disableMouse(w: *Io.Writer) !void {
    try w.writeAll(mouse_off);
}

/// Whether stdout is a terminal, for the output that should be plain once it
/// is piped into a file or an issue.
///
/// `File.isTty` rather than `tcgetattr`: on macOS a pipe answers `ENODEV`
/// there, which std maps to `unexpectedErrno` and which prints a stack trace
/// to stderr on its way to the error - under a pipe, which is exactly the
/// case this is asking about.
pub fn stdoutIsTerminal(io: Io) bool {
    return Io.File.stdout().isTty(io) catch false;
}

/// Columns stdout has, or null when it is not a terminal and so has no edge
/// to wrap at. The banner is the only caller: everything else draws into a
/// vaxis window, which knows its own size.
pub fn stdoutColumns() ?u16 {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const err = std.posix.system.ioctl(1, std.posix.T.IOCGWINSZ, @intFromPtr(&ws));
    if (std.posix.errno(err) != .SUCCESS) return null;
    return if (ws.col == 0) null else ws.col;
}

pub const Tty = struct {
    inner: vaxis.tty.Tty,
    buffer: []u8,
    gpa: Allocator,

    pub fn init(gpa: Allocator, io: Io, buffer_bytes: usize) !Tty {
        const buffer = try gpa.alloc(u8, buffer_bytes);
        errdefer gpa.free(buffer);
        return .{
            .inner = try vaxis.tty.Tty.init(io, buffer),
            .buffer = buffer,
            .gpa = gpa,
        };
    }

    pub fn deinit(self: *Tty) void {
        self.inner.deinit();
        self.gpa.free(self.buffer);
        self.* = undefined;
    }

    /// The interface passed to vaxis render(). Callers must flush.
    pub fn writer(self: *Tty) *Io.Writer {
        return self.inner.writer();
    }

    pub fn winsize(self: *Tty) !Winsize {
        return self.inner.getWinsize();
    }

    pub fn read(self: *const Tty, buf: []u8) !usize {
        return self.inner.read(buf);
    }

    /// The raw descriptor, for `poll`. Null where there is nothing pollable -
    /// Windows consoles - and callers fall back to a blocking read there.
    pub fn handle(self: *const Tty) ?std.posix.fd_t {
        if (builtin.os.tag == .windows) {
            return null;
        } else {
            const F = @TypeOf(self.inner.fd);
            // The test tty stores a bare descriptor; the real one wraps it.
            return if (F == std.posix.fd_t) self.inner.fd else self.inner.fd.handle;
        }
    }

    /// Hands the terminal back to the shell's settings, for the duration of a
    /// child process that expects to own it - `e` and `$EDITOR`. Without this
    /// the editor starts in raw mode with no echo, which looks like a hang.
    ///
    /// `resumeRaw` is the other half and must always follow, including on the
    /// error paths: a `lgtm` that exits leaving the terminal raw is a terminal
    /// the user has to `reset`.
    pub fn suspendRaw(self: *Tty) void {
        if (comptime !@hasField(@TypeOf(self.inner), "termios")) return;
        std.posix.tcsetattr(self.inner.fd.handle, .FLUSH, self.inner.termios) catch {};
    }

    pub fn resumeRaw(self: *Tty) void {
        if (comptime !@hasField(@TypeOf(self.inner), "termios")) return;
        _ = vaxis.tty.PosixTty.makeRaw(self.inner.fd.handle) catch {};
    }
};

/// Plain stdout writer for non-TUI output: --help, --version, --profile.
pub const Stdout = struct {
    file_writer: Io.File.Writer,
    buffer: []u8,
    gpa: Allocator,

    pub fn init(gpa: Allocator, io: Io, buffer_bytes: usize) Allocator.Error!Stdout {
        const buffer = try gpa.alloc(u8, buffer_bytes);
        const file = Io.File.stdout();
        return .{
            // The positional writer starts at offset zero, over whatever `>>` was
            // appending to.
            .file_writer = file.writerStreaming(io, buffer),
            .buffer = buffer,
            .gpa = gpa,
        };
    }

    pub fn deinit(self: *Stdout) void {
        self.gpa.free(self.buffer);
        self.* = undefined;
    }

    pub fn writer(self: *Stdout) *Io.Writer {
        return &self.file_writer.interface;
    }
};
