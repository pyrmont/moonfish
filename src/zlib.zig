//! zlib-framed compression and decompression of Mosh instructions, over
//! `std.compress.flate`.
//!
//! Mosh compresses each `Instruction` protobuf with zlib framing (RFC 1950),
//! not raw deflate. Decompression stops at a size limit, so an instruction
//! cannot make the server allocate without bound.

const std = @import("std");
const wattle = @import("wattle");

const flate = std.compress.flate;

const allocator = std.heap.smp_allocator;

/// The most bytes `zlib/decompress` returns when it is given no limit.
const default_limit = 16 * 1024 * 1024;

/// Returns the zlib compression of the bytes in `argv[0]` as a string.
/// Implements `(zlib/compress bytes)`.
///
/// This function raises if the arity is wrong, if `bytes` is not bytes, or
/// if memory runs out.
fn compress(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const bytes = try wattle.getBytes(argv, 0);
    var out: std.Io.Writer.Allocating = std.Io.Writer.Allocating.initCapacity(allocator, 64 + bytes.len / 2) catch
        return wattle.panic("out of memory");
    defer out.deinit();
    const window = allocator.alloc(u8, flate.max_window_len) catch return wattle.panic("out of memory");
    defer allocator.free(window);
    var c = flate.Compress.init(&out.writer, window, .zlib, .default) catch return wattle.panic("out of memory");
    c.writer.writeAll(bytes) catch return wattle.panic("out of memory");
    c.finish() catch return wattle.panic("out of memory");
    return wattle.string(out.written());
}

/// Returns the decompression of the zlib data in `argv[0]` as a string.
/// Implements `(zlib/decompress data &opt limit)`.
///
/// `limit`, the most bytes the result may have, defaults to 16 MiB.
///
/// This function raises if the arity is wrong, if `data` is not bytes, if
/// `limit` is not a non-negative integer, if `data` is not valid zlib data,
/// or if the result would be longer than `limit`.
fn decompress(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.arity(argv, 1, 2);
    const data = try wattle.getBytes(argv, 0);
    const limit: usize = if (argv.len > 1) try wattle.getSize(argv, 1) else default_limit;
    var in: std.Io.Reader = .fixed(data);
    var d: flate.Decompress = .init(&in, .zlib, &.{});
    const out = d.reader.allocRemaining(allocator, .limited(limit + 1)) catch |err| switch (err) {
        error.OutOfMemory => return wattle.panic("out of memory"),
        error.StreamTooLong => return wattle.panicFormat("decompressed data is longer than {d} bytes", .{limit}),
        error.ReadFailed => return wattle.panicFormat("invalid zlib data: {t}", .{d.err orelse error.ReadFailed}),
    };
    defer allocator.free(out);
    if (out.len > limit)
        return wattle.panicFormat("decompressed data is longer than {d} bytes", .{limit});
    return wattle.string(out);
}

/// Defines the module's nfunctions.
///
/// This function cannot raise.
fn defs(env: *wattle.Env) wattle.Error!void {
    wattle.nfuns(env, "zlib", &.{
        wattle.reg("compress", &compress, "(zlib/compress bytes)",
            \\Returns bytes compressed with zlib framing.
        ),
        wattle.reg("decompress", &decompress, "(zlib/decompress data &opt limit)",
            \\Returns the decompression of data, which has zlib framing. Raises
            \\if data is invalid or the result is longer than limit bytes,
            \\which defaults to 16 MiB.
        ),
    });
}

comptime {
    wattle.entry(defs);
}
