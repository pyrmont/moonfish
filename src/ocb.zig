//! AES-128-OCB encryption and decryption of Mosh datagrams, over
//! `std.crypto.aead.aes_ocb.Aes128Ocb` (12-byte nonce, 16-byte tag).
//!
//! A stub: it registers no functions yet.

const wattle = @import("wattle");

/// Defines the module's nfunctions, of which there are none yet.
///
/// This function cannot raise.
fn defs(env: *wattle.Env) wattle.Error!void {
    wattle.nfuns(env, "ocb", &.{});
}

comptime {
    wattle.entry(defs);
}
