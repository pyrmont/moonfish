//! The pseudo-terminal the user's shell runs on, the detaching of the
//! server, and the locks on the files that record running sessions.
//!
//! `pty/spawn` opens a pseudo-terminal and starts a program on it as the
//! leader of a new session, with the terminal as its controlling terminal.
//! The server keeps the master side: `pty/read` waits for the program's
//! output, `pty/write` sends it input and `pty/resize` changes the window
//! size, which signals the program with SIGWINCH.
//!
//! Wattle's event loop cannot watch a descriptor for a module, so `pty/read`
//! reads on a thread of its own and posts the result back to the loop, as
//! Wattle's `res/examples/native-events` does. The thread polls with a short
//! timeout so it can be told to stop. The master is non-blocking, so a
//! program that stops reading its input cannot stall the server:
//! `pty/write` writes what fits and returns how much that was.
//!
//! The child between `fork` and `execve` calls only async-signal-safe
//! functions, because the server may already be running other threads.
//!
//! The libc functions are declared here with C types, and the constants
//! that differ between Linux and macOS are in `sys`.

const std = @import("std");
const builtin = @import("builtin");
const wattle = @import("wattle");

const allocator = std.heap.smp_allocator;

// ==========================================================================
// libc
// ==========================================================================

const pid_t = c_int;

const Winsize = extern struct {
    rows: u16,
    cols: u16,
    xpixel: u16 = 0,
    ypixel: u16 = 0,
};

const PollFd = extern struct {
    fd: c_int,
    events: c_short,
    revents: c_short = 0,
};

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
extern "c" fn fork() pid_t;
extern "c" fn setsid() pid_t;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, n: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
extern "c" fn dup2(old: c_int, new: c_int) c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn waitpid(pid: pid_t, status: *c_int, options: c_int) pid_t;
extern "c" fn kill(pid: pid_t, sig: c_int) c_int;
extern "c" fn poll(fds: [*]PollFd, n: c_uint, timeout: c_int) c_int;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern "c" fn signal(sig: c_int, handler: ?*const anyopaque) ?*const anyopaque;
extern "c" fn sigprocmask(how: c_int, set: ?*const anyopaque, old: ?*anyopaque) c_int;
extern "c" fn _exit(status: c_int) noreturn;
extern "c" fn getuid() c_uint;
extern "c" fn flock(fd: c_int, operation: c_int) c_int;
extern "c" fn _NSGetExecutablePath(buf: [*]u8, size: *u32) c_int;
extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]const u8;

/// The constants that differ between Linux and macOS.
const sys = switch (builtin.os.tag) {
    .linux => struct {
        const O_CREAT = 0o100;
        const O_NOCTTY = 0o400;
        const O_NONBLOCK = 0o4000;
        const TIOCSWINSZ = 0x5414;
        const TIOCSCTTY = 0x540E;
        const SIG_SETMASK = 2;
        const EAGAIN = 11;
    },
    .macos => struct {
        const O_CREAT = 0x200;
        const O_NOCTTY = 0x20000;
        const O_NONBLOCK = 0x4;
        const TIOCSWINSZ = 0x80087467;
        const TIOCSCTTY = 0x20007461;
        const SIG_SETMASK = 3;
        const EAGAIN = 35;
    },
    else => @compileError("pty supports Linux and macOS"),
};

const O_RDWR = 2;
const F_SETFD = 2;
const F_GETFL = 3;
const F_SETFL = 4;
const FD_CLOEXEC = 1;
const POLLIN = 0x1;
const WNOHANG = 1;
const X_OK = 1;
const EINTR = 4;
const SIGHUP = 1;
const LOCK_EX = 2;
const LOCK_NB = 4;

fn errno() c_int {
    return std.c._errno().*;
}

/// Returns the name of the error `e`, for messages.
fn errName(e: c_int) []const u8 {
    return switch (e) {
        1 => "EPERM",
        2 => "ENOENT",
        4 => "EINTR",
        5 => "EIO",
        25 => "ENOTTY",
        9 => "EBADF",
        12 => "ENOMEM",
        13 => "EACCES",
        22 => "EINVAL",
        else => if (e == sys.EAGAIN) "EAGAIN" else "error",
    };
}

fn fail(comptime what: []const u8) wattle.Error {
    const e = errno();
    return wattle.panicFormat(what ++ ": {s} ({d})", .{ errName(e), e });
}

// ==========================================================================
// The pty abstract type
// ==========================================================================

/// A program running on a pseudo-terminal.
const Pty = struct {
    /// The master side, or -1 once closed.
    master: c_int,
    /// The program's process ID.
    pid: pid_t,
    /// The program's exit status once `pty/wait` has collected it.
    status: ?c_int,
    /// The read in flight, if any. Only one read runs at a time.
    reading: ?*Read,
};

/// Stops a read still in flight and closes the master. Implements the `gc`
/// callback.
///
/// A pty is rooted while a read is in flight, so this runs with one only at
/// teardown. This function cannot raise.
fn ptyGc(self: *Pty, _: usize) void {
    if (self.reading) |r| {
        r.cancel.store(true, .release);
        if (r.thread) |t| t.join();
        r.thread = null;
    }
    if (self.master >= 0) _ = close(self.master);
    self.master = -1;
}

const pty_type = wattle.define(Pty, .{
    .name = "pty/pty",
    .gc = ptyGc,
});

fn getPty(argv: []const wattle.Value) wattle.Error!*Pty {
    return wattle.getAbstract(Pty, argv, 0, &pty_type);
}

fn openPty(p: *Pty) wattle.Error!c_int {
    if (p.master < 0) return wattle.panic("the pty is closed");
    return p.master;
}

// ==========================================================================
// Spawning
// ==========================================================================

/// Returns a null-terminated copy of the strings in the indexed value at
/// `argv[n]`, allocated with `arena`.
fn cStrings(arena: std.mem.Allocator, argv: []const wattle.Value, n: i32) wattle.Error![:null]?[*:0]const u8 {
    var items = try wattle.getIndexed(argv, n);
    const out = arena.allocSentinel(?[*:0]const u8, items.len, null) catch return wattle.panic("out of memory");
    var i: usize = 0;
    while (try items.next()) |v| : (i += 1) {
        const bytes = wattle.bytesView(v) orelse return wattle.panic("expected strings");
        out[i] = (arena.dupeSentinel(u8, bytes, 0) catch return wattle.panic("out of memory")).ptr;
    }
    return out;
}

/// Returns the path of `name`: itself if it holds a slash, and otherwise
/// the first executable file of that name in a directory of `path`, the
/// value of PATH. Returns null if there is none.
fn resolve(arena: std.mem.Allocator, name: []const u8, path: []const u8) ?[:0]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null)
        return arena.dupeSentinel(u8, name, 0) catch null;
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        const full = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ if (dir.len == 0) "." else dir, name }, 0) catch return null;
        if (access(full.ptr, X_OK) == 0) return full;
    }
    return null;
}

/// Returns the value of `name` in `env`, a list of NAME=VALUE strings.
fn envValue(env: [:null]?[*:0]const u8, name: []const u8) ?[]const u8 {
    for (env) |entry| {
        const s = std.mem.span(entry.?);
        if (s.len > name.len and s[name.len] == '=' and std.mem.startsWith(u8, s, name))
            return s[name.len + 1 ..];
    }
    return null;
}

/// Starts a program on a new pseudo-terminal. Implements
/// `(pty/spawn file args env cols rows)`.
///
/// `file` is the program, searched for in the PATH of `env` if it has no
/// slash. `args` is its argument vector, the first being the name it runs
/// as. `env` is its environment, a list of NAME=VALUE strings.
///
/// This function raises if the arguments are wrong, if `file` is not found,
/// or if the terminal or the process cannot be made.
fn spawn(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 5);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const name = try wattle.getBytes(argv, 0);
    const args = try cStrings(arena, argv, 1);
    const env = try cStrings(arena, argv, 2);
    const cols = try wattle.getUInteger(argv, 3);
    const rows = try wattle.getUInteger(argv, 4);
    if (cols == 0 or rows == 0 or cols > 0xffff or rows > 0xffff)
        return wattle.panicFormat("invalid window size {d}x{d}", .{ cols, rows });
    const file = resolve(arena, name, envValue(env, "PATH") orelse "/usr/bin:/bin") orelse
        return wattle.panicFormat("cannot find {s}", .{name});

    const master = posix_openpt(O_RDWR | sys.O_NOCTTY);
    if (master < 0) return fail("cannot open a pseudo-terminal");
    errdefer _ = close(master);
    if (grantpt(master) != 0 or unlockpt(master) != 0) return fail("cannot unlock the pseudo-terminal");
    const slave_name = ptsname(master) orelse return fail("cannot name the pseudo-terminal");
    // ptsname's result is in static storage, so copy it before anything else
    // can call it.
    const slave_path = arena.dupeSentinel(u8, std.mem.span(slave_name), 0) catch return wattle.panic("out of memory");
    // The size is set on the slave in the child: macOS refuses it on a
    // master whose slave has not been opened.
    var size: Winsize = .{ .rows = @intCast(rows), .cols = @intCast(cols) };
    _ = fcntl(master, F_SETFD, @as(c_int, FD_CLOEXEC));

    const empty_set = std.mem.zeroes([128]u8);
    const pid = fork();
    if (pid < 0) return fail("cannot fork");
    if (pid == 0) {
        // The child. Only async-signal-safe calls from here to execve.
        _ = close(master);
        if (setsid() < 0) _exit(126);
        const slave = open(slave_path.ptr, O_RDWR);
        if (slave < 0) _exit(126);
        // Linux makes the terminal controlling on open; macOS needs the ioctl.
        _ = ioctl(slave, sys.TIOCSCTTY, @as(c_int, 0));
        if (ioctl(slave, sys.TIOCSWINSZ, &size) != 0) _exit(126);
        _ = dup2(slave, 0);
        _ = dup2(slave, 1);
        _ = dup2(slave, 2);
        if (slave > 2) _ = close(slave);
        // An ignored signal stays ignored across execve, and the program
        // should start with the defaults and nothing blocked.
        var sig: c_int = 1;
        while (sig < 32) : (sig += 1) _ = signal(sig, null);
        _ = sigprocmask(sys.SIG_SETMASK, &empty_set, null);
        _ = execve(file.ptr, args.ptr, env.ptr);
        _exit(127);
    }

    // The parent: the master is non-blocking so neither side can stall the
    // server.
    const flags = fcntl(master, F_GETFL);
    _ = fcntl(master, F_SETFL, flags | sys.O_NONBLOCK);
    const p = wattle.new(Pty, &pty_type, null);
    p.* = .{ .master = master, .pid = pid, .status = null, .reading = null };
    return wattle.abstract(p);
}

// ==========================================================================
// Reading
// ==========================================================================

/// One read in flight.
const Read = struct {
    thread: ?std.Thread,
    loop: *wattle.Loop,
    fiber: wattle.Value,
    /// The pty, rooted so the master stays open for the read.
    owner: wattle.Value,
    pty: *Pty,
    fd: c_int,
    cancel: std.atomic.Value(bool),
    /// The bytes read, or 0 at the end of the program's output.
    n: usize,
    buf: [16 * 1024]u8,
};

/// Stops the thread if `readDone` has not joined it. Implements the `gc`
/// callback. This function cannot raise.
fn readGc(self: *Read, _: usize) void {
    self.cancel.store(true, .release);
    if (self.thread) |t| t.join();
    self.thread = null;
}

const read_type = wattle.define(Read, .{
    .name = "pty/read",
    .gc = readGc,
});

/// Waits for the master to be readable and reads it, then posts `readDone`.
///
/// This function runs on a thread that is not running Wattle.
fn readOnThread(job: *Read) void {
    job.n = 0;
    while (!job.cancel.load(.acquire)) {
        var fds = [_]PollFd{.{ .fd = job.fd, .events = POLLIN }};
        const ready = poll(&fds, 1, 100);
        if (ready < 0 and errno() != EINTR) break;
        if (ready <= 0) continue;
        const got = read(job.fd, &job.buf, job.buf.len);
        if (got > 0) {
            job.n = @intCast(got);
            break;
        }
        if (got < 0 and (errno() == sys.EAGAIN or errno() == EINTR)) continue;
        // 0 or an error such as EIO: the slave side has closed.
        break;
    }
    wattle.post(job.loop, &readDone, job);
}

/// Joins the thread and wakes the fiber with the bytes read, or nil at the
/// end of the output. This function runs on the loop thread and cannot
/// raise.
fn readDone(w: *wattle.Wake, raw: *anyopaque) callconv(.c) void {
    const job: *Read = @ptrCast(@alignCast(raw));
    if (job.thread) |t| t.join();
    job.thread = null;
    job.pty.reading = null;
    const result = if (job.n > 0) wattle.string(job.buf[0..job.n]) else wattle.nil();
    _ = wattle.wake(w, job.fiber, result);
    _ = wattle.gcunroot(job.owner);
    _ = wattle.gcunroot(job.fiber);
    _ = wattle.gcunroot(wattle.abstract(job));
}

/// Returns the next output of the program as a string, waiting for it
/// without blocking other fibers, or nil once the program has closed the
/// terminal. Implements `(pty/read pty)`.
///
/// This function raises if the pty is closed, if a read is already in
/// flight, or if the thread cannot be started.
fn readPty(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const p = try getPty(argv);
    const fd = try openPty(p);
    if (p.reading != null) return wattle.panic("a read is already in flight");
    const l = try wattle.loop();
    const fiber = try wattle.rootFiber();
    const job = wattle.new(Read, &read_type, null);
    job.* = .{
        .thread = null,
        .loop = l,
        .fiber = fiber,
        .owner = argv[0],
        .pty = p,
        .fd = fd,
        .cancel = .init(false),
        .n = 0,
        .buf = undefined,
    };
    wattle.gcroot(job.fiber);
    wattle.gcroot(job.owner);
    wattle.gcroot(wattle.abstract(job));
    job.thread = std.Thread.spawn(.{}, readOnThread, .{job}) catch {
        _ = wattle.gcunroot(job.owner);
        _ = wattle.gcunroot(job.fiber);
        _ = wattle.gcunroot(wattle.abstract(job));
        return wattle.panic("could not start a thread to read the pty on");
    };
    p.reading = job;
    return wattle.await();
}

// ==========================================================================
// Writing, resizing, waiting and closing
// ==========================================================================

/// Writes as much of `bytes` as the terminal takes now and returns how many
/// bytes that was. Implements `(pty/write pty bytes)`.
///
/// This function raises if the pty is closed or the write fails for a
/// reason other than a full terminal.
fn writePty(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 2);
    const p = try getPty(argv);
    const fd = try openPty(p);
    const bytes = try wattle.getBytes(argv, 1);
    var done: usize = 0;
    while (done < bytes.len) {
        const n = write(fd, bytes.ptr + done, bytes.len - done);
        if (n > 0) {
            done += @intCast(n);
        } else if (n < 0 and errno() == EINTR) {
            continue;
        } else if (n < 0 and errno() == sys.EAGAIN) {
            break;
        } else {
            return fail("cannot write to the pty");
        }
    }
    return wattle.number(@floatFromInt(done));
}

/// Sets the window size. Implements `(pty/resize pty cols rows)`.
///
/// This function raises if the pty is closed or the size is invalid.
fn resize(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 3);
    const p = try getPty(argv);
    const fd = try openPty(p);
    const cols = try wattle.getUInteger(argv, 1);
    const rows = try wattle.getUInteger(argv, 2);
    if (cols == 0 or rows == 0 or cols > 0xffff or rows > 0xffff)
        return wattle.panicFormat("invalid window size {d}x{d}", .{ cols, rows });
    var size: Winsize = .{ .rows = @intCast(rows), .cols = @intCast(cols) };
    if (ioctl(fd, sys.TIOCSWINSZ, &size) != 0) return fail("cannot set the window size");
    return wattle.nil();
}

/// Returns the program's exit status if it has exited, and nil if it is
/// still running. A program killed by a signal has the status 128 plus the
/// signal's number. Implements `(pty/wait pty)`.
///
/// This function does not block. It cannot raise but for its arguments.
fn wait(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const p = try getPty(argv);
    if (p.status == null) {
        var status: c_int = 0;
        const r = waitpid(p.pid, &status, WNOHANG);
        if (r == p.pid) {
            const s: u32 = @bitCast(status);
            p.status = if (s & 0x7f == 0) @intCast((s >> 8) & 0xff) else @intCast(128 + (s & 0x7f));
        } else if (r < 0) {
            // Already collected elsewhere: report it as ended.
            p.status = 0;
        }
    }
    return if (p.status) |s| wattle.number(@floatFromInt(s)) else wattle.nil();
}

/// Sends SIGHUP to the program's process group, as closing a terminal does.
/// Implements `(pty/hangup pty)`. It cannot raise but for its arguments.
fn hangup(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const p = try getPty(argv);
    if (p.status == null) _ = kill(-p.pid, SIGHUP);
    return wattle.nil();
}

/// Closes the master side. A read in flight then ends with nil. Implements
/// `(pty/close pty)`. It cannot raise but for its arguments.
fn closePty(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const p = try getPty(argv);
    if (p.reading) |r| r.cancel.store(true, .release);
    if (p.master >= 0 and p.reading == null) {
        _ = close(p.master);
        p.master = -1;
    }
    return wattle.nil();
}

/// Returns the program's process ID. Implements `(pty/pid pty)`.
fn pidOf(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const p = try getPty(argv);
    return wattle.number(@floatFromInt(p.pid));
}

// ==========================================================================
// The server process
// ==========================================================================

/// Detaches the server from the session that started it: starts a new
/// session, so it has no controlling terminal and gets no SIGHUP when the
/// SSH session ends, and points standard input, output and error at
/// /dev/null. Implements `(pty/detach)`.
///
/// It does not fork. Wattle's event loop does not survive a fork on macOS,
/// where a kqueue is not inherited, so the server is started as a process
/// of its own instead, and detaches itself once it has reported its port.
///
/// This function raises if the process leads a process group already, as
/// setsid then fails.
fn detach(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 0);
    if (setsid() < 0) return fail("cannot start a new session");
    const null_fd = open("/dev/null", O_RDWR);
    if (null_fd < 0) return fail("cannot open /dev/null");
    _ = dup2(null_fd, 0);
    _ = dup2(null_fd, 1);
    _ = dup2(null_fd, 2);
    if (null_fd > 2) _ = close(null_fd);
    return wattle.nil();
}

/// Returns the absolute path of the running executable. Implements
/// `(pty/executable)`.
///
/// This function raises if the path cannot be found.
fn executable(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 0);
    var buf: [4096]u8 = undefined;
    switch (builtin.os.tag) {
        .linux => {
            const n = std.c.readlink("/proc/self/exe", &buf, buf.len);
            if (n < 0 or @as(usize, @intCast(n)) >= buf.len) return fail("cannot find the executable");
            return wattle.string(buf[0..@intCast(n)]);
        },
        .macos => {
            var size: u32 = buf.len;
            if (_NSGetExecutablePath(&buf, &size) != 0) return wattle.panic("cannot find the executable");
            var real: [4096]u8 = undefined;
            const path = realpath(@ptrCast(&buf), &real) orelse return fail("cannot find the executable");
            return wattle.string(std.mem.span(path));
        },
        else => @compileError("pty supports Linux and macOS"),
    }
}

/// Returns the login shell of the user running the server, or nil if the
/// password database has none. Implements `(pty/user-shell)`.
fn userShell(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 0);
    const pw = std.c.getpwuid(getuid()) orelse return wattle.nil();
    const shell = pw.shell orelse return wattle.nil();
    const s = std.mem.span(shell);
    return if (s.len == 0) wattle.nil() else wattle.string(s);
}

// ==========================================================================
// File locks
// ==========================================================================

/// An exclusive lock on a file, held while the descriptor is open.
const Lock = struct {
    /// The locked file, or -1 once unlocked.
    fd: c_int,
};

/// Releases the lock. Implements the `gc` callback. This function cannot
/// raise.
fn lockGc(self: *Lock, _: usize) void {
    if (self.fd >= 0) _ = close(self.fd);
    self.fd = -1;
}

const lock_type = wattle.define(Lock, .{
    .name = "pty/lock",
    .gc = lockGc,
});

/// Locks a file, creating it if it does not exist, and returns the lock, or
/// nil if another descriptor has it locked. Implements `(pty/lock path)`.
///
/// The lock is released when it is unlocked or collected, or when the
/// process ends for any reason. Programs that `pty/spawn` starts do not
/// inherit it.
///
/// This function raises if the file cannot be opened or locked.
fn lockFile(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const bytes = try wattle.getBytes(argv, 0);
    const path = allocator.dupeSentinel(u8, bytes, 0) catch return wattle.panic("out of memory");
    defer allocator.free(path);
    const fd = open(path.ptr, O_RDWR | sys.O_CREAT, @as(c_int, 0o600));
    if (fd < 0) return fail("cannot open the file to lock");
    _ = fcntl(fd, F_SETFD, @as(c_int, FD_CLOEXEC));
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        defer _ = close(fd);
        if (errno() == sys.EAGAIN) return wattle.nil();
        return fail("cannot lock the file");
    }
    const l = wattle.new(Lock, &lock_type, null);
    l.* = .{ .fd = fd };
    return wattle.abstract(l);
}

/// Releases a lock, or does nothing if it is already released. Implements
/// `(pty/unlock lock)`. It cannot raise but for its arguments.
fn unlockFile(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    lockGc(try wattle.getAbstract(Lock, argv, 0, &lock_type), 0);
    return wattle.nil();
}

// ==========================================================================
// The module entry point
// ==========================================================================

fn defs(env: *wattle.Env) wattle.Error!void {
    wattle.nfuns(env, "pty", &.{
        wattle.reg("spawn", &spawn, "(pty/spawn file args env cols rows)",
            \\Starts file on a new pseudo-terminal of cols by rows and returns
            \\the pty. file is searched for in the PATH of env if it has no
            \\slash. args is its argument vector and env its environment, a
            \\list of NAME=VALUE strings.
        ),
        wattle.reg("read", &readPty, "(pty/read pty)",
            \\Returns the program's next output, waiting without blocking
            \\other fibers, or nil once it has closed the terminal.
        ),
        wattle.reg("write", &writePty, "(pty/write pty bytes)",
            \\Writes as much of bytes as the terminal takes now and returns
            \\how many bytes that was.
        ),
        wattle.reg("resize", &resize, "(pty/resize pty cols rows)",
            \\Sets the window size, which signals the program with SIGWINCH.
        ),
        wattle.reg("wait", &wait, "(pty/wait pty)",
            \\Returns the program's exit status, 128 plus the signal for one
            \\killed by a signal, or nil if it is still running.
        ),
        wattle.reg("hangup", &hangup, "(pty/hangup pty)",
            \\Sends SIGHUP to the program's process group.
        ),
        wattle.reg("close", &closePty, "(pty/close pty)",
            \\Closes the master side of the terminal.
        ),
        wattle.reg("pid", &pidOf, "(pty/pid pty)",
            \\Returns the program's process ID.
        ),
        wattle.reg("detach", &detach, "(pty/detach)",
            \\Detaches the server without forking: starts a new session and
            \\points standard input, output and error at /dev/null.
        ),
        wattle.reg("executable", &executable, "(pty/executable)",
            \\Returns the absolute path of the running executable.
        ),
        wattle.reg("user-shell", &userShell, "(pty/user-shell)",
            \\Returns the login shell of the user running the server, or nil.
        ),
        wattle.reg("lock", &lockFile, "(pty/lock path)",
            \\Locks the file at path, creating it if it does not exist, and
            \\returns the lock, or nil if it is locked already. The lock is
            \\released when the process ends.
        ),
        wattle.reg("unlock", &unlockFile, "(pty/unlock lock)",
            \\Releases a lock from pty/lock.
        ),
    });
}

comptime {
    wattle.entry(defs);
}
