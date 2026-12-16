//! The server's terminal emulator over libghostty-vt: feeding PTY output,
//! query replies, screen snapshots and the diff between two snapshots.
//!
//! A stub: it registers no functions yet.

const ghostty = @import("ghostty-vt");
const wattle = @import("wattle");

// Makes the build analyse ghostty-vt, so a broken import fails now rather
// than when the module first uses it.
comptime {
    _ = ghostty.Terminal;
}

/// Defines the module's nfunctions, of which there are none yet.
///
/// This function cannot raise.
fn defs(env: *wattle.Env) wattle.Error!void {
    wattle.nfuns(env, "vt", &.{});
}

comptime {
    wattle.entry(defs);
}
