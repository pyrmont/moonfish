//! The PTY: spawning the shell on a new pseudo-terminal, reading and writing
//! the master, resizing, waiting for the child, and daemonizing the server.
//!
//! A stub: it registers no functions yet.

const wattle = @import("wattle");

/// Defines the module's nfunctions, of which there are none yet.
///
/// This function cannot raise.
fn defs(env: *wattle.Env) wattle.Error!void {
    wattle.nfuns(env, "pty", &.{});
}

comptime {
    wattle.entry(defs);
}
