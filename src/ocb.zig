//! AES-128-OCB encryption and decryption of Mosh datagrams, over
//! `std.crypto.aead.aes_ocb.Aes128Ocb`.
//!
//! Mosh uses OCB3 (RFC 7253) with a 16-byte key, a 12-byte nonce, a 16-byte
//! tag and no associated data. A datagram's ciphertext is followed by its
//! tag, so `ocb/encrypt` returns the two together and `ocb/decrypt` takes
//! them together.

const std = @import("std");
const wattle = @import("wattle");

const Ocb = std.crypto.aead.aes_ocb.Aes128Ocb;

const allocator = std.heap.smp_allocator;

/// Returns the key in `argv[0]` and the nonce in `argv[1]`.
///
/// This function raises if either is not bytes of the right length.
fn keyAndNonce(argv: []const wattle.Value) wattle.Error!struct { [Ocb.key_length]u8, [Ocb.nonce_length]u8 } {
    const key = try wattle.getBytes(argv, 0);
    if (key.len != Ocb.key_length)
        return wattle.panicFormat("key must be {d} bytes, got {d}", .{ Ocb.key_length, key.len });
    const nonce = try wattle.getBytes(argv, 1);
    if (nonce.len != Ocb.nonce_length)
        return wattle.panicFormat("nonce must be {d} bytes, got {d}", .{ Ocb.nonce_length, nonce.len });
    return .{ key[0..Ocb.key_length].*, nonce[0..Ocb.nonce_length].* };
}

/// Returns the ciphertext of `plaintext` followed by its tag, as a string.
/// Implements `(ocb/encrypt key nonce plaintext)`.
///
/// This function raises if the arity is wrong, if the key or nonce is not
/// bytes of the right length, or if `plaintext` is not bytes.
fn encrypt(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 3);
    const key, const nonce = try keyAndNonce(argv);
    const plaintext = try wattle.getBytes(argv, 2);
    const out = allocator.alloc(u8, plaintext.len + Ocb.tag_length) catch
        return wattle.panic("out of memory");
    defer allocator.free(out);
    Ocb.encrypt(out[0..plaintext.len], out[plaintext.len..][0..Ocb.tag_length], plaintext, "", nonce, key);
    return wattle.string(out);
}

/// Returns the plaintext of `data`, ciphertext followed by its tag, as a
/// string, or nil if `data` does not authenticate. Implements
/// `(ocb/decrypt key nonce data)`.
///
/// Data shorter than a tag does not authenticate. A datagram from the
/// network may be anything, so a failure is a result rather than a raise.
///
/// This function raises if the arity is wrong, if the key or nonce is not
/// bytes of the right length, or if `data` is not bytes.
fn decrypt(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 3);
    const key, const nonce = try keyAndNonce(argv);
    const data = try wattle.getBytes(argv, 2);
    if (data.len < Ocb.tag_length) return wattle.nil();
    const n = data.len - Ocb.tag_length;
    const out = allocator.alloc(u8, n) catch return wattle.panic("out of memory");
    defer allocator.free(out);
    Ocb.decrypt(out, data[0..n], data[n..][0..Ocb.tag_length].*, "", nonce, key) catch
        return wattle.nil();
    return wattle.string(out);
}

/// Defines the module's nfunctions.
///
/// This function cannot raise.
fn defs(env: *wattle.Env) wattle.Error!void {
    wattle.nfuns(env, "ocb", &.{
        wattle.reg("encrypt", &encrypt, "(ocb/encrypt key nonce plaintext)",
            \\Returns the AES-128-OCB ciphertext of plaintext followed by its
            \\16-byte tag. key is 16 bytes and nonce is 12 bytes.
        ),
        wattle.reg("decrypt", &decrypt, "(ocb/decrypt key nonce data)",
            \\Returns the plaintext of data, AES-128-OCB ciphertext followed by
            \\its 16-byte tag, or nil if data does not authenticate. key is 16
            \\bytes and nonce is 12 bytes.
        ),
    });
}

comptime {
    wattle.entry(defs);
}
