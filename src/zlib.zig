//! zlib-framed compression and capped decompression of Mosh instructions,
//! over `std.compress.flate`.
//!
//! A stub: it registers no functions yet.

const wattle = @import("wattle");

/// Defines the module's nfunctions, of which there are none yet.
///
/// This function cannot raise.
fn defs(env: *wattle.Env) wattle.Error!void {
    wattle.nfuns(env, "zlib", &.{});
}

comptime {
    wattle.entry(defs);
}
