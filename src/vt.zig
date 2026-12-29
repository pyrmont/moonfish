//! The server's terminal emulator over libghostty-vt: feeding PTY output,
//! query replies, screen snapshots and the diff between two snapshots.
//!
//! `vt/new` makes a terminal that the session feeds the shell's output with
//! `vt/feed`. The terminal answers queries such as DA and DSR, and
//! `vt/replies` returns those answers for the session to write back to the
//! PTY.
//!
//! `vt/snapshot` copies what the client has to show: the cells of the active
//! screen, the cursor, the title, the modes that change how the client
//! encodes input, and the last text copied to the clipboard. A snapshot does
//! not change afterwards, so the transport can keep the ones the client may
//! still diff from. Two snapshots of the same screen with no copy between
//! them are `=`, so the transport can tell when nothing changed.
//!
//! `vt/diff` returns the bytes that turn the client's screen from one
//! snapshot into another: the shortest of a full repaint, the changed cells,
//! and a scroll followed by the changed cells. Then come the title, the
//! clipboard, the modes and the cursor, each if it changed.
//!
//! A snapshot records what is visible, not how it was written. A space and
//! an empty cell are the same, as are a cell erased with a background colour
//! and a space in that colour, because a repaint cannot tell them apart. Links
//! without an explicit ID are numbered in order of appearance, because the
//! terminal's own numbers depend on the history of the screen.
//!
//! The alternate screen is not sent: the client has one screen, which shows
//! whichever screen the server's terminal has active, as Mosh does.

const std = @import("std");
const ghostty = @import("ghostty-vt");
const wattle = @import("wattle");

const Terminal = ghostty.Terminal;
const Stream = ghostty.TerminalStream;
const Handler = @FieldType(Stream, "handler");
const Style = ghostty.Style;
const MouseEvent = @FieldType(@FieldType(Terminal, "flags"), "mouse_event");
const MouseFormat = @FieldType(@FieldType(Terminal, "flags"), "mouse_format");

const allocator = std.heap.smp_allocator;

/// Buffers reused across calls rather than grown and freed each time. Zig's
/// `smp_allocator` does not reclaim a buffer that grew and was then freed:
/// freeing one per frame leaked about the size of each frame. In the static
/// musl build, `c_allocator` leaked the same amount. The buffers are never
/// freed, even after a very large screen, because freeing one leaks too; each
/// holds at most the largest frame so far.
const Scratch = struct {
    order_a: std.ArrayList(u8) = .empty,
    order_b: std.ArrayList(u8) = .empty,
    out: std.Io.Writer.Allocating = .init(allocator),
    best: std.Io.Writer.Allocating = .init(allocator),
    body: std.Io.Writer.Allocating = .init(allocator),
};

threadlocal var scratch: Scratch = .{};

/// The bytes snapshots have allocated, in all. Wattle's collector counts only
/// a snapshot's header, so a program that takes many snapshots reads this to
/// decide when to collect.
threadlocal var snapshot_bytes: usize = 0;

/// Empties `list` for reuse, keeping its capacity.
fn resetList(list: *std.ArrayList(u8)) void {
    list.clearRetainingCapacity();
}

/// Empties `w` for reuse, keeping its capacity.
fn resetWriter(w: *std.Io.Writer.Allocating) void {
    w.clearRetainingCapacity();
}

/// The most reply bytes held for `vt/replies`. A program that floods the
/// terminal with queries while nobody drains them loses the excess.
const max_replies = 64 * 1024;

/// The most bytes of a title kept in a snapshot.
const max_title = 4096;

/// The most bytes of text a program can copy to the clipboard. A longer copy
/// is refused rather than cut short. Every snapshot after a copy holds the
/// text, and every diff sends it until the client acks a state that has it.
const max_clipboard = 64 * 1024;

// ==========================================================================
// The terminal
// ==========================================================================

/// A terminal emulator and the stream that parses its input.
const Vt = struct {
    terminal: Terminal,
    stream: Stream,
    /// The replies to queries not yet taken by `vt/replies`.
    replies: std.ArrayList(u8),
    /// The text last copied to the clipboard.
    clipboard: std.ArrayList(u8),
    /// The number of copies accepted, so that copying the same text again is
    /// a change.
    clipboard_count: u64,
    /// Whether `terminal` and `stream` are initialised.
    live: bool,
};

/// Frees the terminal. Implements the `gc` callback. It cannot raise.
fn vtGc(self: *Vt, _: usize) void {
    if (!self.live) return;
    self.stream.deinit();
    self.terminal.deinit(allocator);
    self.replies.deinit(allocator);
    self.clipboard.deinit(allocator);
    self.live = false;
}

const vt_type = wattle.define(Vt, .{
    .name = "vt/terminal",
    .gc = vtGc,
});

fn getVt(argv: []const wattle.Value) wattle.Error!*Vt {
    const t = try wattle.getAbstract(Vt, argv, 0, &vt_type);
    if (!t.live) return wattle.panic("the terminal is closed");
    return t;
}

/// Returns the terminal whose stream owns `handler`.
fn vtOf(handler: *Handler) *Vt {
    const stream: *Stream = @fieldParentPtr("handler", handler);
    return @fieldParentPtr("stream", stream);
}

/// Keeps a reply for `vt/replies`. Implements the `write_pty` effect. It
/// cannot raise: a reply that does not fit is dropped.
fn writePty(handler: *Handler, data: []const u8) void {
    const t = vtOf(handler);
    if (t.replies.items.len + data.len > max_replies) return;
    t.replies.appendSlice(allocator, data) catch {};
}

/// Stores the text of a copy for the next snapshot. Implements the
/// `clipboard_write` effect, which OSC 52, OSC 1337 and OSC 5522 share. It
/// cannot raise.
///
/// Only text for the standard clipboard is accepted: the client has no
/// primary or selection clipboard, and a program cannot clear the clipboard.
/// OSC 5522 reports the reply to the program; the others discard it.
fn clipboardWrite(handler: *Handler, write: ghostty.clipboard.Write) void {
    const t = vtOf(handler);
    if (write.location != .standard) return write.reply(.unsupported);
    const data = for (write.contents) |c| {
        if (ghostty.clipboard.isTextMime(c.mime)) break c.data;
    } else return write.reply(.unsupported);
    if (data.len == 0 or data.len > max_clipboard) return write.reply(.denied);
    t.clipboard.ensureTotalCapacity(allocator, data.len) catch return write.reply(.io_error);
    t.clipboard.clearRetainingCapacity();
    t.clipboard.appendSliceAssumeCapacity(data);
    t.clipboard_count += 1;
    write.reply(.{ .success = .{} });
}

/// Answers the device attributes queries as a VT220 with colour. Implements
/// the `device_attributes` effect.
fn deviceAttributes(_: *Handler) ghostty.device_attributes.Attributes {
    return .{};
}

/// Returns the window size in `argv[n]` and `argv[n + 1]`.
///
/// This function raises if either is not an integer from 1 to 65535.
fn getSize(argv: []const wattle.Value, n: i32) wattle.Error!struct { u16, u16 } {
    const cols = try wattle.getUInteger(argv, n);
    const rows = try wattle.getUInteger(argv, n + 1);
    if (cols == 0 or rows == 0 or cols > 0xffff or rows > 0xffff)
        return wattle.panicFormat("invalid window size {d}x{d}", .{ cols, rows });
    return .{ @intCast(cols), @intCast(rows) };
}

/// Returns a new terminal of `cols` by `rows`. Implements
/// `(vt/new cols rows)`.
///
/// The terminal keeps no scrollback, as the client has none to show.
///
/// This function raises if the size is invalid or memory runs out.
fn new(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 2);
    const cols, const rows = try getSize(argv, 0);
    const t = wattle.new(Vt, &vt_type, null);
    t.live = false;
    t.terminal = Terminal.init(ghostty.TinyIo.init.io(), allocator, .{
        .cols = cols,
        .rows = rows,
        .max_scrollback_bytes = 0,
    }) catch return wattle.panic("cannot make a terminal");
    var handler: Handler = .init(&t.terminal);
    handler.effects.write_pty = &writePty;
    handler.effects.device_attributes = &deviceAttributes;
    // `clipboard_read` stays null, so a program cannot read the clipboard.
    handler.effects.clipboard_write = &clipboardWrite;
    t.stream = .init(.{ .allocator = allocator, .handler = handler });
    t.replies = .empty;
    t.clipboard = .empty;
    t.clipboard_count = 0;
    t.live = true;
    return wattle.abstract(t);
}

/// Feeds the terminal the program's output. Implements `(vt/feed t bytes)`.
///
/// This function raises only for its arguments. The terminal goes on past
/// anything it cannot parse or store.
fn feed(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 2);
    const t = try getVt(argv);
    const bytes = try wattle.getBytes(argv, 1);
    t.stream.nextSlice(bytes);
    return wattle.nil();
}

/// Changes the terminal's size. Implements `(vt/resize t cols rows)`.
///
/// This function raises if the size is invalid or memory runs out.
fn resize(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 3);
    const t = try getVt(argv);
    const cols, const rows = try getSize(argv, 1);
    t.stream.handler.resize(.{ .cols = cols, .rows = rows }) catch
        return wattle.panic("cannot resize the terminal");
    return wattle.nil();
}

/// Returns the replies to queries since the last call, as a string, and
/// forgets them. Implements `(vt/replies t)`.
fn replies(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const t = try getVt(argv);
    const out = wattle.string(t.replies.items);
    t.replies.clearRetainingCapacity();
    return out;
}

// ==========================================================================
// Snapshots
// ==========================================================================

/// A cell as the client shows it.
const Cell = struct {
    /// The first codepoint, or 0 for a blank cell.
    cp: u21,
    wide: bool,
    /// Whether this is the second column of a wide character.
    tail: bool,
    /// The index in `Snapshot.styles`.
    style: u16,
    /// The index in `Snapshot.links`, plus 1, or 0 for no link.
    link: u16,
    /// The cell's codepoints after the first, in `Snapshot.extra`.
    extra_start: u32,
    extra_len: u16,
};

/// A link's ID: the one the program gave, or a number for one without.
const LinkId = union(enum) {
    explicit: []const u8,
    implicit: u32,
};

const Link = struct {
    uri: []const u8,
    id: LinkId,
    /// The terminal's own number for a link without an ID, or 0. Unlike
    /// `id`, it does not depend on the rest of the screen, so the diff uses
    /// it to tell whether a link in one snapshot is the same as one in
    /// another snapshot of the same terminal.
    raw: u32 = 0,
};

/// The modes the client needs, as set or reset.
const Modes = packed struct(u16) {
    cursor_keys: bool = false,
    keypad_keys: bool = false,
    reverse_colors: bool = false,
    origin: bool = false,
    wraparound: bool = true,
    cursor_visible: bool = true,
    bracketed_paste: bool = false,
    focus_event: bool = false,
    _padding: u8 = 0,
};

const CursorShape = enum(u8) { default, block, underline, bar };

/// An immutable copy of the screen. Everything it points to is owned by it.
const Snapshot = struct {
    cols: u16,
    rows: u16,
    /// `cols * rows` cells, by row.
    cells: []Cell,
    /// The distinct styles of `cells`.
    styles: []Style,
    /// The distinct links of `cells`.
    links: []Link,
    /// The codepoints of the cells' grapheme clusters after the first.
    extra: []u21,
    title: []const u8,
    /// The text last copied to the clipboard, and the number of copies so far.
    clipboard: []const u8,
    clipboard_count: u64,
    cursor_x: u16,
    cursor_y: u16,
    cursor_shape: CursorShape,
    cursor_blink: bool,
    modes: Modes,
    mouse_event: MouseEvent,
    mouse_format: MouseFormat,
    /// A hash of each row that agrees with `rowEql`, so rows with different
    /// hashes differ.
    row_hashes: []u64,
    /// The column after each row's last non-blank cell, or 0 for a blank row.
    row_ends: []u16,
    /// A lower bound on the bytes of a full repaint.
    min_repaint: usize,
    /// A hash of what the snapshot shows, for `hash` and for a quick
    /// inequality.
    digest: u64,
    /// The allocation that holds the slices above.
    arena: std.heap.ArenaAllocator,
};

/// Frees the snapshot. Implements the `gc` callback. It cannot raise.
fn snapshotGc(self: *Snapshot, _: usize) void {
    self.arena.deinit();
}

const snapshot_type = wattle.define(Snapshot, .{
    .name = "vt/snapshot",
    .gc = snapshotGc,
    .compare = snapshotCompare,
    .hash = snapshotHash,
});

fn getSnapshot(argv: []const wattle.Value, n: i32) wattle.Error!*Snapshot {
    return wattle.getAbstract(Snapshot, argv, n, &snapshot_type);
}

/// The number a page of the terminal gives a link.
const LinkKey = @typeInfo(@typeInfo(@TypeOf(ghostty.Page.lookupHyperlink)).@"fn".return_type.?).optional.child;

/// Builds a snapshot's slices, interning styles and links.
const Builder = struct {
    arena: std.mem.Allocator,
    cells: []Cell,
    styles: std.ArrayList(Style) = .empty,
    /// The index `styleOf` last returned. Neighbouring cells mostly have the
    /// same style, so this saves most of the lookups.
    last_style: u16 = 0,
    style_index: std.AutoHashMapUnmanaged(u128, u16) = .empty,
    links: std.ArrayList(Link) = .empty,
    /// From an explicit ID and URI, or an implicit number, to an index.
    link_index: std.StringHashMapUnmanaged(u16) = .empty,
    implicit_index: std.AutoHashMapUnmanaged(u32, u16) = .empty,
    extra: std.ArrayList(u21) = .empty,

    fn styleOf(b: *Builder, s: Style) error{OutOfMemory}!u16 {
        const bits: u128 = @bitCast(s);
        if (b.last_style < b.styles.items.len and
            bits == @as(u128, @bitCast(b.styles.items[b.last_style]))) return b.last_style;
        const gop = try b.style_index.getOrPut(b.arena, bits);
        if (!gop.found_existing) {
            if (b.styles.items.len > std.math.maxInt(u16)) return error.OutOfMemory;
            gop.value_ptr.* = @intCast(b.styles.items.len);
            try b.styles.append(b.arena, s);
        }
        b.last_style = gop.value_ptr.*;
        return gop.value_ptr.*;
    }

    fn linkOf(b: *Builder, page: *const ghostty.Page, id: LinkKey) error{OutOfMemory}!u16 {
        const entry = page.hyperlink_set.get(page.memory, id);
        const uri = entry.uri.slice(page.memory);
        if (b.links.items.len >= std.math.maxInt(u16)) return error.OutOfMemory;
        const next: u16 = @intCast(b.links.items.len);
        switch (entry.id) {
            .explicit => |slice| {
                const explicit = slice.slice(page.memory);
                // The key is the ID and the URI, so one ID used for two URIs
                // makes two links, as it does in the terminal.
                const key = try std.fmt.allocPrint(b.arena, "{d}:{s}{s}", .{ explicit.len, explicit, uri });
                const gop = try b.link_index.getOrPut(b.arena, key);
                if (!gop.found_existing) {
                    gop.value_ptr.* = next;
                    try b.links.append(b.arena, .{
                        .uri = try b.arena.dupe(u8, uri),
                        .id = .{ .explicit = try b.arena.dupe(u8, explicit) },
                    });
                }
                return gop.value_ptr.* + 1;
            },
            .implicit => |n| {
                const gop = try b.implicit_index.getOrPut(b.arena, n);
                if (!gop.found_existing) {
                    gop.value_ptr.* = next;
                    // Numbered in order of appearance; see the module notes.
                    try b.links.append(b.arena, .{
                        .uri = try b.arena.dupe(u8, uri),
                        .id = .{ .implicit = @intCast(b.implicit_index.count()) },
                        .raw = @intCast(n),
                    });
                }
                return gop.value_ptr.* + 1;
            },
        }
    }
};

/// Fills `b.cells` from the active screen of `t`.
fn copyCells(b: *Builder, t: *Terminal) error{OutOfMemory}!void {
    const screen = t.screens.active;
    const cols: usize = t.cols;
    const default_style = try b.styleOf(.{});
    for (0..t.rows) |y| {
        const pin = screen.pages.pin(.{ .active = .{ .x = 0, .y = @intCast(y) } }) orelse {
            for (b.cells[y * cols ..][0..cols]) |*c| c.* = blank(default_style);
            continue;
        };
        const page = pin.node.page();
        const row_cells = pin.cells(.all);
        // The last style and link looked up. Their IDs are the page's own, so
        // they hold only within a row.
        var last_style_id: @FieldType(ghostty.Cell, "style_id") = 0;
        var last_style: u16 = default_style;
        var last_id: ?LinkKey = null;
        var last_link: u16 = 0;
        for (0..cols) |x| {
            const out = &b.cells[y * cols + x];
            if (x >= row_cells.len) {
                out.* = blank(default_style);
                continue;
            }
            const cell = &row_cells[x];
            out.* = blank(default_style);
            // Most cells of most screens were never written.
            if (@as(u64, @bitCast(cell.*)) == 0) continue;
            switch (cell.wide) {
                // The second column of a wide character is drawn with it.
                .spacer_tail => {
                    out.tail = true;
                    continue;
                },
                // A wide character that did not fit leaves the end of the
                // row empty.
                .spacer_head => continue,
                .narrow, .wide => {},
            }
            out.wide = cell.wide == .wide;
            switch (cell.content_tag) {
                .bg_color_palette => {
                    out.style = try b.styleOf(.{ .bg_color = .palette(cell.content.color_palette.data) });
                    continue;
                },
                .bg_color_rgb => {
                    const c = cell.content.color_rgb;
                    out.style = try b.styleOf(.{ .bg_color = .rgb(.{ .r = c.r, .g = c.g, .b = c.b }) });
                    continue;
                },
                .codepoint, .codepoint_grapheme => {},
            }
            if (cell.style_id != last_style_id) {
                last_style = try b.styleOf(pin.style(cell));
                last_style_id = cell.style_id;
            }
            out.style = last_style;
            if (cell.hyperlink) {
                if (page.lookupHyperlink(cell)) |id| {
                    if (last_id == null or last_id.? != id) {
                        last_link = try b.linkOf(page, id);
                        last_id = id;
                    }
                    out.link = last_link;
                }
            }
            const cp = cell.codepoint();
            const extra = if (cell.content_tag == .codepoint_grapheme) pin.grapheme(cell) orelse &.{} else &.{};
            // A space is the same as an empty cell; see the module notes.
            out.cp = if (cp == ' ' and extra.len == 0) 0 else cp;
            if (extra.len > 0) {
                out.extra_start = @intCast(b.extra.items.len);
                out.extra_len = @intCast(@min(extra.len, std.math.maxInt(u16)));
                try b.extra.appendSlice(b.arena, extra[0..out.extra_len]);
            }
        }
    }
}

fn blank(style: u16) Cell {
    return .{ .cp = 0, .wide = false, .tail = false, .style = style, .link = 0, .extra_start = 0, .extra_len = 0 };
}

/// Returns the shape the cursor has, or `.default` if no program set one.
fn cursorShape(t: *Terminal) CursorShape {
    if (t.cursor.is_default) return .default;
    return switch (t.screens.active.cursor.cursor_style) {
        .block, .block_hollow => .block,
        .underline => .underline,
        .bar => .bar,
    };
}

/// Returns a snapshot of the screen of `t`. Implements `(vt/snapshot t)`.
///
/// This function raises if memory runs out.
fn snapshot(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const t = try getVt(argv);
    const s = wattle.new(Snapshot, &snapshot_type, null);
    s.arena = .init(allocator);
    fill(s, t) catch {
        s.arena.deinit();
        s.arena = .init(allocator);
        s.* = emptySnapshot(s.arena);
        return wattle.panic("out of memory");
    };
    snapshot_bytes +|= @sizeOf(Snapshot) + s.arena.queryCapacity();
    return wattle.abstract(s);
}

fn emptySnapshot(arena: std.heap.ArenaAllocator) Snapshot {
    return .{
        .cols = 0,
        .rows = 0,
        .cells = &.{},
        .styles = &.{},
        .links = &.{},
        .extra = &.{},
        .title = "",
        .clipboard = "",
        .clipboard_count = 0,
        .cursor_x = 0,
        .cursor_y = 0,
        .cursor_shape = .default,
        .cursor_blink = false,
        .modes = .{},
        .mouse_event = .none,
        .mouse_format = .x10,
        .row_hashes = &.{},
        .row_ends = &.{},
        .min_repaint = 0,
        .digest = 0,
        .arena = arena,
    };
}

fn fill(s: *Snapshot, t: *Vt) error{OutOfMemory}!void {
    const term = &t.terminal;
    const arena = s.arena.allocator();
    var b: Builder = .{
        .arena = arena,
        .cells = try arena.alloc(Cell, @as(usize, term.cols) * term.rows),
    };
    try copyCells(&b, term);
    const title = term.getTitle() orelse "";
    const cursor = term.screens.active.cursor;
    s.* = .{
        .cols = term.cols,
        .rows = term.rows,
        .cells = b.cells,
        .styles = b.styles.items,
        .links = b.links.items,
        .extra = b.extra.items,
        .title = try arena.dupe(u8, title[0..@min(title.len, max_title)]),
        .clipboard = try arena.dupe(u8, t.clipboard.items),
        .clipboard_count = t.clipboard_count,
        .cursor_x = @min(cursor.x, term.cols - 1),
        .cursor_y = @min(cursor.y, term.rows - 1),
        .cursor_shape = cursorShape(term),
        .cursor_blink = term.modes.get(.cursor_blinking),
        .modes = .{
            .cursor_keys = term.modes.get(.cursor_keys),
            .keypad_keys = term.modes.get(.keypad_keys),
            .reverse_colors = term.modes.get(.reverse_colors),
            .origin = term.modes.get(.origin),
            .wraparound = term.modes.get(.wraparound),
            .cursor_visible = term.modes.get(.cursor_visible),
            .bracketed_paste = term.modes.get(.bracketed_paste),
            .focus_event = term.modes.get(.focus_event),
        },
        .mouse_event = term.flags.mouse_event,
        .mouse_format = term.flags.mouse_format,
        .row_hashes = try arena.alloc(u64, term.rows),
        .row_ends = try arena.alloc(u16, term.rows),
        .min_repaint = 0,
        .digest = 0,
        .arena = s.arena,
    };
    try summarise(s);
}

/// Passes what a snapshot shows, resolved, to `ctx`, which has `int` and `bytes`.
/// This is what defines equality; `summarise` and `shows` must agree with it.
fn visit(s: *const Snapshot, ctx: anytype) void {
    visitHeader(s, ctx);
    visitCells(s, ctx);
}

/// Passes everything but the cells to `ctx`.
fn visitHeader(s: *const Snapshot, ctx: anytype) void {
    ctx.int(s.cols);
    ctx.int(s.rows);
    ctx.int(s.cursor_x);
    ctx.int(s.cursor_y);
    ctx.int(@intFromEnum(s.cursor_shape));
    ctx.int(@intFromBool(s.cursor_blink));
    ctx.int(@as(u16, @bitCast(s.modes)));
    ctx.int(@intFromEnum(s.mouse_event));
    ctx.int(@intFromEnum(s.mouse_format));
    ctx.bytes(s.title);
    // The count changes with every copy, so it stands for the text too.
    ctx.int(s.clipboard_count);
}

fn visitCells(s: *const Snapshot, ctx: anytype) void {
    for (s.cells) |c| {
        ctx.int(c.cp);
        ctx.int(@as(u2, @intFromBool(c.wide)) | @as(u2, @intFromBool(c.tail)) << 1);
        ctx.int(@as(u128, @bitCast(s.styles[c.style])));
        ctx.int(c.extra_len);
        for (s.extra[c.extra_start..][0..c.extra_len]) |cp| ctx.int(cp);
        if (c.link == 0) {
            ctx.int(0);
        } else {
            const l = s.links[c.link - 1];
            switch (l.id) {
                .explicit => |id| {
                    ctx.int(1);
                    ctx.bytes(id);
                },
                .implicit => |n| {
                    ctx.int(2);
                    ctx.int(n);
                },
            }
            ctx.bytes(l.uri);
        }
    }
}

const Hasher = struct {
    h: std.hash.Wyhash,

    fn int(self: *Hasher, v: anytype) void {
        const x: u128 = v;
        self.h.update(std.mem.asBytes(&x));
    }

    fn bytes(self: *Hasher, b: []const u8) void {
        self.int(b.len);
        self.h.update(b);
    }
};

/// Folds `v` into the hash `h`, with `k` as the multiplier.
fn mix(h: u64, v: u64, k: u64) u64 {
    const product = @as(u128, h ^ v) * k;
    return @as(u64, @truncate(product)) ^ @as(u64, @truncate(product >> 64));
}

const mix_seed: u64 = 0xa0761d6478bd642f;
const mix_key: u64 = 0xe7037ed1a0b428db;

/// Sets the row hashes, row ends, repaint bound and digest of `s` from the
/// rest of it.
///
/// Each distinct style and link is hashed once, so a cell costs a few
/// multiplications and a row's trailing blanks cost none.
fn summarise(s: *Snapshot) error{OutOfMemory}!void {
    const arena = s.arena.allocator();
    const styles = try arena.alloc(u64, s.styles.len);
    for (styles, s.styles) |*h, style| {
        const bits: u128 = @bitCast(style);
        // An even multiplier would lose bits of the hash it multiplies.
        h.* = std.hash.Wyhash.hash(mix_seed, std.mem.asBytes(&bits)) | 1;
    }
    // Links as `rowEql` compares them, and as equality does.
    const raw = try arena.alloc(u64, s.links.len);
    const shown = try arena.alloc(u64, s.links.len);
    for (raw, shown, s.links) |*r, *d, l| {
        r.* = linkHash(l, l.raw);
        d.* = linkHash(l, if (l.id == .implicit) l.id.implicit else 0);
    }

    var digest: Hasher = .{ .h = .init(0) };
    visitHeader(s, &digest);
    s.min_repaint = repaint_start.len;
    for (0..s.rows) |y| {
        const row = rowOf(s, y);
        var end = row.len;
        while (end > 0 and isBlank(s, row[end - 1])) end -= 1;
        s.row_ends[y] = @intCast(end);
        s.row_hashes[y] = rowHash(s, row[0..end], styles, raw);
        var linked = false;
        // A row that is not blank has a cursor position of at least four
        // bytes, and at least one byte for each character.
        if (end > 0) s.min_repaint += 4;
        for (row[0..end]) |c| {
            if (!c.tail) s.min_repaint += 1;
            if (c.link != 0) linked = true;
        }
        const h = if (linked) rowHash(s, row[0..end], styles, shown) else s.row_hashes[y];
        digest.h.update(std.mem.asBytes(&h));
    }
    s.digest = digest.h.final();
}

/// Returns a hash of `l`, with `n` as its number if it has no ID.
fn linkHash(l: Link, n: u32) u64 {
    var h: Hasher = .{ .h = .init(0) };
    h.bytes(l.uri);
    switch (l.id) {
        .explicit => |id| {
            h.int(1);
            h.bytes(id);
        },
        .implicit => {
            h.int(2);
            h.int(n);
        },
    }
    return h.h.final();
}

/// Returns a hash of `cells`, given the hashes of the styles and links of `s`.
fn rowHash(s: *const Snapshot, cells: []const Cell, styles: []const u64, links: []const u64) u64 {
    var h: u64 = mix_seed ^ cells.len;
    for (cells) |c| {
        const shape = @as(u64, c.cp) | @as(u64, @intFromBool(c.wide)) << 21 |
            @as(u64, @intFromBool(c.tail)) << 22 | @as(u64, @intFromBool(c.link != 0)) << 23 |
            @as(u64, c.extra_len) << 32;
        h = mix(h, shape, styles[c.style]);
        if (c.extra_len > 0) for (extraOf(s, c)) |cp| {
            h = mix(h, cp, mix_key);
        };
        if (c.link != 0) h = mix(h, links[c.link - 1], mix_key);
    }
    return h;
}

/// Records a snapshot's values in order, for comparing with another's.
const Recorder = struct {
    list: *std.ArrayList(u8),
    failed: bool = false,

    fn int(self: *Recorder, v: anytype) void {
        const x: u128 = v;
        var buf: [16]u8 = undefined;
        std.mem.writeInt(u128, &buf, x, .big);
        self.list.appendSlice(allocator, &buf) catch {
            self.failed = true;
        };
    }

    fn bytes(self: *Recorder, b: []const u8) void {
        self.int(b.len);
        self.list.appendSlice(allocator, b) catch {
            self.failed = true;
        };
    }
};

/// Returns whether `a` and `b` show the same thing.
fn same(a: *const Snapshot, b: *const Snapshot) bool {
    return a == b or (a.digest == b.digest and shows(a, b));
}

/// Returns whether everything `visit` passes on is the same for `a` and `b`.
fn shows(a: *const Snapshot, b: *const Snapshot) bool {
    if (a.cols != b.cols or a.rows != b.rows or
        a.cursor_x != b.cursor_x or a.cursor_y != b.cursor_y or
        a.cursor_shape != b.cursor_shape or a.cursor_blink != b.cursor_blink or
        a.modes != b.modes or a.mouse_event != b.mouse_event or
        a.mouse_format != b.mouse_format or a.clipboard_count != b.clipboard_count or
        !std.mem.eql(u8, a.title, b.title)) return false;
    for (0..a.rows) |y| if (!rowEqlBy(.shown, a, y, b, y)) return false;
    return true;
}

/// Orders two snapshots: by digest, then by what they show. Implements the
/// `compare` callback. It cannot raise.
fn order(a: *const Snapshot, b: *const Snapshot) std.math.Order {
    if (a == b) return .eq;
    if (a.digest != b.digest) return std.math.order(a.digest, b.digest);
    if (shows(a, b)) return .eq;
    // Two different screens with one digest, which is next to impossible.
    const la = &scratch.order_a;
    const lb = &scratch.order_b;
    defer resetList(la);
    defer resetList(lb);
    var ra: Recorder = .{ .list = la };
    var rb: Recorder = .{ .list = lb };
    visit(a, &ra);
    visit(b, &rb);
    // Without the memory to look closer, equal digests are taken as equal.
    if (ra.failed or rb.failed) return .eq;
    return std.mem.order(u8, la.items, lb.items);
}

fn snapshotCompare(a: *const Snapshot, b: *const Snapshot) i32 {
    return switch (order(a, b)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

fn snapshotHash(s: *const Snapshot, _: usize) i32 {
    return @truncate(@as(i64, @bitCast(s.digest)));
}

/// Returns the size of a snapshot as `[cols rows]`. Implements
/// `(vt/size snapshot)`.
fn sizeOf(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const s = try getSnapshot(argv, 0);
    return wattle.tuple(&.{ wattle.number(@floatFromInt(s.cols)), wattle.number(@floatFromInt(s.rows)) });
}

/// Returns the text of each row of a snapshot, without trailing blanks, as
/// a tuple of strings. Implements `(vt/text snapshot)`.
///
/// This function raises if memory runs out.
fn text(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const s = try getSnapshot(argv, 0);
    var rows: std.ArrayList(wattle.Value) = .empty;
    defer rows.deinit(allocator);
    var line: std.Io.Writer.Allocating = .init(allocator);
    defer line.deinit();
    for (0..s.rows) |y| {
        line.clearRetainingCapacity();
        const row = s.cells[y * s.cols ..][0..s.cols];
        var end: usize = row.len;
        while (end > 0 and row[end - 1].cp == 0) end -= 1;
        for (row[0..end]) |c| {
            if (c.tail) continue;
            writeCell(&line.writer, s, c) catch return wattle.panic("out of memory");
        }
        rows.append(allocator, wattle.string(line.written())) catch return wattle.panic("out of memory");
    }
    return wattle.tuple(rows.items);
}

/// Returns the bytes snapshots have allocated, in all. Implements
/// `(vt/allocated)`.
fn allocated(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 0);
    return wattle.number(@floatFromInt(snapshot_bytes));
}

/// Returns the cursor of a snapshot as a map of `:x`, `:y` and `:visible`.
/// Implements `(vt/cursor snapshot)`.
fn cursorOf(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const s = try getSnapshot(argv, 0);
    return wattle.mapOf(&.{
        .{ .key = wattle.keyword("x"), .value = wattle.number(@floatFromInt(s.cursor_x)) },
        .{ .key = wattle.keyword("y"), .value = wattle.number(@floatFromInt(s.cursor_y)) },
        .{ .key = wattle.keyword("visible"), .value = wattle.boolean(s.modes.cursor_visible) },
    });
}

/// Returns the title of a snapshot. Implements `(vt/title snapshot)`.
fn titleOf(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 1);
    const s = try getSnapshot(argv, 0);
    return wattle.string(s.title);
}

// ==========================================================================
// The diff
// ==========================================================================

const Writer = std.Io.Writer;

/// Writes the codepoints of `c`, or a space for a blank cell.
fn writeCell(w: *Writer, s: *const Snapshot, c: Cell) Writer.Error!void {
    try writeCodepoint(w, if (c.cp == 0) ' ' else c.cp);
    for (s.extra[c.extra_start..][0..c.extra_len]) |cp| try writeCodepoint(w, cp);
}

/// Writes `c`, the cell at column `x`, while wrapping is off.
///
/// A terminal may attach a combining mark to the cell before the cursor. With
/// wrapping off, the cursor stays on the last column once it is written, so
/// the mark would go to the wrong cell. Wrapping is therefore on for a
/// character with marks that ends there: the cursor then counts as past it.
fn writeCellAt(w: *Writer, s: *const Snapshot, c: Cell, x: usize) Writer.Error!void {
    const next = x + @as(usize, if (c.wide) 2 else 1);
    const wrap = c.extra_len > 0 and next >= s.cols;
    if (wrap) try writeMode(w, 7, true);
    try writeCell(w, s, c);
    if (wrap) try writeMode(w, 7, false);
}

fn writeCodepoint(w: *Writer, cp: u21) Writer.Error!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch std.unicode.utf8Encode(0xfffd, &buf) catch unreachable;
    try w.writeAll(buf[0..n]);
}

/// Writes the SGR parameters of a colour: `base` + 0-7 for the first eight
/// palette colours, `bright` + 0-7 for the next eight, and the 256-colour or
/// RGB form otherwise.
fn writeColor(w: *Writer, color: Style.Color, base: u8, bright: u8, extended: u8) Writer.Error!void {
    switch (color.value()) {
        .none => {},
        .palette => |i| if (i < 8)
            try w.print(";{d}", .{base + i})
        else if (i < 16)
            try w.print(";{d}", .{bright + i - 8})
        else
            try w.print(";{d};5;{d}", .{ extended, i }),
        .rgb => |c| try w.print(";{d};2;{d};{d};{d}", .{ extended, c.r, c.g, c.b }),
    }
}

/// Writes SGR sequences that set the pen to `style` from any pen.
///
/// The attributes Mosh 1.4.0 understands come first, in one sequence. An
/// underline other than a single one and an underline colour come after, in
/// sequences of their own with colon-separated parameters: a parser that does
/// not know them ignores the whole sequence rather than misreading a
/// parameter (58;5;n would otherwise turn on blinking).
fn writeStyle(w: *Writer, style: Style) Writer.Error!void {
    const f = style.flags;
    try w.writeAll("\x1b[0");
    if (f.bold) try w.writeAll(";1");
    if (f.faint) try w.writeAll(";2");
    if (f.italic) try w.writeAll(";3");
    if (f.underline != .none) try w.writeAll(";4");
    if (f.blink) try w.writeAll(";5");
    if (f.inverse) try w.writeAll(";7");
    if (f.invisible) try w.writeAll(";8");
    if (f.strikethrough) try w.writeAll(";9");
    if (f.overline) try w.writeAll(";53");
    try writeColor(w, style.fg_color, 30, 90, 38);
    try writeColor(w, style.bg_color, 40, 100, 48);
    try w.writeAll("m");
    switch (f.underline) {
        .none, .single => {},
        .double => try w.writeAll("\x1b[4:2m"),
        .curly => try w.writeAll("\x1b[4:3m"),
        .dotted => try w.writeAll("\x1b[4:4m"),
        .dashed => try w.writeAll("\x1b[4:5m"),
    }
    switch (style.underline_color.value()) {
        .none => {},
        .palette => |i| try w.print("\x1b[58:5:{d}m", .{i}),
        .rgb => |c| try w.print("\x1b[58:2::{d}:{d}:{d}m", .{ c.r, c.g, c.b }),
    }
}

/// Writes `bytes` without its control characters, so text from the program
/// cannot end the sequence it is put in.
fn writeClean(w: *Writer, bytes: []const u8) Writer.Error!void {
    for (bytes) |b| if (b >= 0x20 and b != 0x7f) try w.writeByte(b);
}

fn writeLinkOpen(w: *Writer, link: Link) Writer.Error!void {
    try w.writeAll("\x1b]8;");
    switch (link.id) {
        .explicit => |id| {
            try w.writeAll("id=");
            try writeClean(w, id);
        },
        .implicit => {},
    }
    try w.writeAll(";");
    try writeClean(w, link.uri);
    try w.writeAll("\x1b\\");
}

const link_close = "\x1b]8;;\x1b\\";

fn writeMode(w: *Writer, mode: u16, set: bool) Writer.Error!void {
    try w.print("\x1b[?{d}{c}", .{ mode, @as(u8, if (set) 'h' else 'l') });
}

/// Writes the cells of `s`.
///
/// Each row starts with a cursor position, and its trailing blanks are left
/// to the clear before it. A link stays open from one cell to the next, even
/// across rows, while the cells have the same one.
fn writeRows(w: *Writer, s: *const Snapshot) Writer.Error!void {
    var pen: ?u16 = null;
    var link: u16 = 0;
    for (0..s.rows) |y| {
        const row = rowOf(s, y);
        const end = s.row_ends[y];
        if (end == 0) continue;
        try w.print("\x1b[{d}H", .{y + 1});
        for (row[0..end], 0..) |c, x| {
            if (c.tail) continue;
            if (c.link != link) {
                if (link != 0) try w.writeAll(link_close);
                if (c.link != 0) try writeLinkOpen(w, s.links[c.link - 1]);
                link = c.link;
            }
            if (pen == null or pen.? != c.style) {
                try writeStyle(w, s.styles[c.style]);
                pen = c.style;
            }
            try writeCellAt(w, s, c, x);
        }
    }
    if (link != 0) try w.writeAll(link_close);
    if (pen != null) try w.writeAll("\x1b[0m");
}

/// What a diff body can fail with.
const DiffError = Writer.Error || std.mem.Allocator.Error;

/// What a full repaint starts with.
const repaint_start = "\x1b[H\x1b[2J";

/// Writes the bytes that turn the client's screen from `old` into `new`.
///
/// The client shows `old` exactly, with no link open and the default pen,
/// as every frame leaves it, so a mode is written only when it changes.
/// Cells are painted with absolute positions and no wrapping, so origin mode
/// and wrapping are reset first if `old` has them set; `writeCellAt` has the
/// one exception.
///
/// When the sizes match, this is the shortest of three bodies: a full
/// repaint, the changed cells, and a scroll followed by the cells it leaves
/// changed. A resize always gets a full repaint, because the client may
/// reflow its screen as it resizes.
fn writeDiff(w: *Writer, old: *const Snapshot, new_: *const Snapshot) DiffError!void {
    var best = &scratch.best;
    var body = &scratch.body;
    defer resetWriter(best);
    defer resetWriter(body);

    const resized = old.cols != new_.cols or old.rows != new_.rows;
    // A body of no cells leaves the client's screen as it is.
    var painted = true;
    if (resized) {
        try writeRepaint(&best.writer, new_);
    } else {
        const paint = try allocator.alloc(bool, new_.cells.len);
        defer allocator.free(paint);
        const src = try allocator.alloc(?u16, new_.rows);
        defer allocator.free(src);
        const in_place = try allocator.alloc(bool, new_.rows);
        defer allocator.free(in_place);
        for (in_place, 0..) |*p, y| p.* = rowEql(old, y, new_, y);
        painted = std.mem.indexOfScalar(bool, in_place, false) != null;

        if (painted) {
            for (src, 0..) |*r, y| r.* = @intCast(y);
            try markChanges(paint, old, new_, src, in_place);
            try writeChanges(&best.writer, new_, paint);
            // The repaint is written only if it could be the shorter.
            if (best.written().len >= new_.min_repaint) {
                try writeRepaint(&body.writer, new_);
                if (body.written().len <= best.written().len) std.mem.swap(*std.Io.Writer.Allocating, &best, &body);
            }

            if (findScroll(old, new_, in_place)) |scroll| {
                body.clearRetainingCapacity();
                scroll.apply(src);
                try markChanges(paint, old, new_, src, in_place);
                try scroll.write(&body.writer);
                try writeChanges(&body.writer, new_, paint);
                if (body.written().len < best.written().len) std.mem.swap(*std.Io.Writer.Allocating, &best, &body);
            }
        }
    }

    var origin = old.modes.origin;
    var wraparound = old.modes.wraparound;
    if (painted) {
        if (origin) try writeMode(w, 6, false);
        if (wraparound) try writeMode(w, 7, false);
        origin = false;
        wraparound = false;
        try w.writeAll(best.written());
    }
    try writeTail(w, old, new_, painted, origin, wraparound);
}

/// Writes a clear of the screen and then the cells of `s`.
fn writeRepaint(w: *Writer, s: *const Snapshot) Writer.Error!void {
    try w.writeAll(repaint_start);
    try writeRows(w, s);
}

/// Writes the title, the clipboard, the modes and the cursor where they
/// differ from `old`. `origin` and `wraparound` are those modes on the client
/// after the body, and `painted` says whether the body moved the cursor.
fn writeTail(w: *Writer, old: *const Snapshot, new_: *const Snapshot, painted: bool, origin: bool, wraparound: bool) Writer.Error!void {
    if (!std.mem.eql(u8, old.title, new_.title)) {
        try w.writeAll("\x1b]0;");
        try writeClean(w, new_.title);
        try w.writeAll("\x07");
    }
    // The clipboard is always named: mosh-server 1.4.0 does not pass on a
    // copy with an empty name, so other clients may not expect one.
    if (old.clipboard_count != new_.clipboard_count and new_.clipboard.len > 0) {
        try w.writeAll("\x1b]52;c;");
        try std.base64.standard.Encoder.encodeWriter(w, new_.clipboard);
        try w.writeAll("\x07");
    }

    const o = old.modes;
    const m = new_.modes;
    if (o.cursor_keys != m.cursor_keys) try writeMode(w, 1, m.cursor_keys);
    if (o.keypad_keys != m.keypad_keys) try w.writeAll(if (m.keypad_keys) "\x1b=" else "\x1b>");
    if (o.reverse_colors != m.reverse_colors) try writeMode(w, 5, m.reverse_colors);
    if (wraparound != m.wraparound) try writeMode(w, 7, m.wraparound);
    if (o.bracketed_paste != m.bracketed_paste) try writeMode(w, 2004, m.bracketed_paste);
    if (o.focus_event != m.focus_event) try writeMode(w, 1004, m.focus_event);
    if (old.mouse_event != new_.mouse_event) {
        if (mouseEventMode(old.mouse_event)) |mode| try writeMode(w, mode, false);
        if (mouseEventMode(new_.mouse_event)) |mode| try writeMode(w, mode, true);
    }
    if (old.mouse_format != new_.mouse_format) {
        if (mouseFormatMode(old.mouse_format)) |mode| try writeMode(w, mode, false);
        if (mouseFormatMode(new_.mouse_format)) |mode| try writeMode(w, mode, true);
    }
    const blink = new_.cursor_blink;
    if (old.cursor_shape != new_.cursor_shape or old.cursor_blink != blink) {
        const shape: u8 = switch (new_.cursor_shape) {
            .default => 0,
            .block => if (blink) 1 else 2,
            .underline => if (blink) 3 else 4,
            .bar => if (blink) 5 else 6,
        };
        try w.print("\x1b[{d} q", .{shape});
        // The default shape carries no blink, so blink is also sent as mode 12.
        try writeMode(w, 12, blink);
    }
    // Origin mode moves the cursor home, so it goes before the position.
    // The client's scrolling region is the whole screen, so the position is
    // the same either way.
    const homed = origin != m.origin;
    if (homed) try writeMode(w, 6, m.origin);
    if (o.cursor_visible != m.cursor_visible) try writeMode(w, 25, m.cursor_visible);
    if (painted or homed or old.cursor_x != new_.cursor_x or old.cursor_y != new_.cursor_y)
        try w.print("\x1b[{d};{d}H", .{ new_.cursor_y + 1, new_.cursor_x + 1 });
}

fn mouseEventMode(e: MouseEvent) ?u16 {
    return switch (e) {
        .none => null,
        .x10 => 9,
        .normal => 1000,
        .button => 1002,
        .any => 1003,
    };
}

fn mouseFormatMode(f: MouseFormat) ?u16 {
    return switch (f) {
        .x10 => null,
        .utf8 => 1005,
        .sgr => 1006,
        .urxvt => 1015,
        .sgr_pixels => 1016,
    };
}

// --------------------------------------------------------------------------
// Comparing cells across snapshots
// --------------------------------------------------------------------------

fn styleBits(s: *const Snapshot, c: Cell) u128 {
    return @bitCast(s.styles[c.style]);
}

fn extraOf(s: *const Snapshot, c: Cell) []const u21 {
    return s.extra[c.extra_start..][0..c.extra_len];
}

/// How to compare links without an ID: by the terminal's own number, which
/// tells whether two snapshots of one terminal have the same link, or by the
/// order of appearance, which is what a snapshot shows.
const LinkBy = enum { raw, shown };

/// Returns whether link `la` of `a` is link `lb` of `b`. By `.raw`, the two
/// snapshots must come from the same terminal for the answer to mean
/// anything.
fn linkEql(comptime by: LinkBy, a: *const Snapshot, la: u16, b: *const Snapshot, lb: u16) bool {
    if (la == 0 or lb == 0) return la == lb;
    const x = a.links[la - 1];
    const y = b.links[lb - 1];
    if (!std.mem.eql(u8, x.uri, y.uri)) return false;
    return switch (x.id) {
        .explicit => |id| y.id == .explicit and std.mem.eql(u8, id, y.id.explicit),
        .implicit => |n| y.id == .implicit and switch (by) {
            .raw => x.raw == y.raw,
            .shown => n == y.id.implicit,
        },
    };
}

inline fn cellEql(comptime by: LinkBy, a: *const Snapshot, ca: Cell, b: *const Snapshot, cb: Cell) bool {
    if (ca.cp != cb.cp or ca.wide != cb.wide or ca.tail != cb.tail or
        ca.extra_len != cb.extra_len or styleBits(a, ca) != styleBits(b, cb)) return false;
    if (ca.extra_len > 0 and !std.mem.eql(u21, extraOf(a, ca), extraOf(b, cb))) return false;
    return (ca.link == 0 and cb.link == 0) or linkEql(by, a, ca.link, b, cb.link);
}

/// Returns whether `c` is what an erase with the default pen leaves.
fn isBlank(s: *const Snapshot, c: Cell) bool {
    return c.cp == 0 and !c.wide and !c.tail and c.extra_len == 0 and c.link == 0 and styleBits(s, c) == 0;
}

fn rowOf(s: *const Snapshot, y: usize) []const Cell {
    return s.cells[y * s.cols ..][0..s.cols];
}

/// Returns whether row `ay` of `a` is row `by` of `b`. The rows must have the
/// same length.
fn rowEql(a: *const Snapshot, ay: usize, b: *const Snapshot, by: usize) bool {
    return a.row_hashes[ay] == b.row_hashes[by] and rowEqlBy(.raw, a, ay, b, by);
}

fn rowEqlBy(comptime by: LinkBy, a: *const Snapshot, ay: usize, b: *const Snapshot, b_y: usize) bool {
    const end = a.row_ends[ay];
    if (end != b.row_ends[b_y]) return false;
    for (rowOf(a, ay)[0..end], rowOf(b, b_y)[0..end]) |ca, cb| if (!cellEql(by, a, ca, b, cb)) return false;
    return true;
}

// --------------------------------------------------------------------------
// Changed cells
// --------------------------------------------------------------------------

/// Returns the cell the client shows at column `x` of a row that holds row
/// `src` of `old`, or a blank row if `src` is null.
fn oldCell(old: *const Snapshot, src: ?u16, x: usize) ?Cell {
    const r = src orelse return null;
    return rowOf(old, r)[x];
}

/// Marks in `paint` the cells of `new` that must be written to a client
/// whose row `y` shows row `src[y]` of `old` (or a blank row if null).
///
/// Besides the cells that differ, a wide character is written whole, in
/// `old` or `new`, since writing over half of one erases the other half. And
/// a link without an ID is written whole once any of its cells is, since the
/// client gives each link it opens a number of its own: a link written in
/// two parts would be two links.
///
/// `in_place[y]` says whether row `y` is the same in `old` and `new`.
fn markChanges(paint: []bool, old: *const Snapshot, new_: *const Snapshot, src: []const ?u16, in_place: []const bool) std.mem.Allocator.Error!void {
    const cols: usize = new_.cols;
    for (0..new_.rows) |y| {
        const marks = paint[y * cols ..][0..cols];
        if (src[y] == @as(?u16, @intCast(y)) and in_place[y]) {
            @memset(marks, false);
            continue;
        }
        for (marks, rowOf(new_, y), 0..) |*p, c, x| {
            p.* = if (oldCell(old, src[y], x)) |o| !cellEql(.raw, old, o, new_, c) else !isBlank(new_, c);
        }
    }

    var groups: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer groups.deinit(allocator);
    while (true) {
        for (0..new_.rows) |y| {
            const row = rowOf(new_, y);
            const marks = paint[y * cols ..][0..cols];
            if (!anyMarked(marks)) continue;
            for (0..cols - 1) |x| {
                if (!marks[x]) continue;
                const o = oldCell(old, src[y], x);
                if (row[x].wide or (o != null and o.?.wide)) marks[x + 1] = true;
            }
            var x = cols - 1;
            while (x > 0) : (x -= 1) {
                if (!marks[x]) continue;
                const o = oldCell(old, src[y], x);
                if (row[x].tail or (o != null and o.?.tail)) marks[x - 1] = true;
            }
        }

        if (new_.links.len == 0) return;
        for (paint, new_.cells) |p, c| {
            if (!p or c.link == 0) continue;
            const l = new_.links[c.link - 1];
            if (l.id == .implicit) try groups.put(allocator, l.raw, {});
        }
        if (groups.count() == 0) return;
        var grew = false;
        for (paint, new_.cells) |*p, c| {
            if (p.* or c.link == 0) continue;
            const l = new_.links[c.link - 1];
            if (l.id == .implicit and groups.contains(l.raw)) {
                p.* = true;
                grew = true;
            }
        }
        if (!grew) return;
    }
}

fn anyMarked(marks: []const bool) bool {
    return std.mem.indexOfScalar(bool, marks, true) != null;
}

/// The most unchanged cells written over rather than moved past, when that
/// needs no change of pen or link.
const max_gap = 4;

/// Writes the cells of `new` marked in `paint`.
///
/// Each row's marked cells past its last non-blank one are erased to the end
/// of the row instead. A link stays open across the cells skipped between
/// two that have it, so it remains one link on the client.
fn writeChanges(w: *Writer, new_: *const Snapshot, paint: []const bool) Writer.Error!void {
    const cols: usize = new_.cols;
    var pen: u128 = 0;
    var link: u16 = 0;
    // Where the client's cursor is, when known.
    var cur_y: ?usize = null;
    var cur_x: ?usize = null;
    for (0..new_.rows) |y| {
        const row = rowOf(new_, y);
        const marks = paint[y * cols ..][0..cols];
        if (!anyMarked(marks)) continue;
        const end: usize = new_.row_ends[y];
        var x: usize = 0;
        while (x < cols) {
            if (!marks[x]) {
                x += 1;
                continue;
            }
            // Move to x, or write the cells in between when that is shorter.
            const gap = if (cur_y == y and cur_x != null and cur_x.? < x and x - cur_x.? <= max_gap)
                gapLink(new_, row[cur_x.?..x], pen, link, row[x].link)
            else
                null;
            if (gap) |gap_link| {
                if (gap_link != link) try w.writeAll(link_close);
                link = gap_link;
                for (row[cur_x.?..x]) |c| if (!c.tail) try writeCell(w, new_, c);
            } else if (cur_y == y and cur_x == x) {
                // Already there.
            } else if (cur_y == y) {
                try w.print("\x1b[{d}G", .{x + 1});
            } else if (x == 0) {
                try w.print("\x1b[{d}H", .{y + 1});
            } else {
                try w.print("\x1b[{d};{d}H", .{ y + 1, x + 1 });
            }
            cur_y = y;
            cur_x = x;

            if (x >= end) {
                if (link != 0) try w.writeAll(link_close);
                link = 0;
                if (pen != 0) try w.writeAll("\x1b[0m");
                pen = 0;
                try w.writeAll("\x1b[K");
                break;
            }

            const c = row[x];
            if (c.link != link) {
                if (link != 0) try w.writeAll(link_close);
                if (c.link != 0) try writeLinkOpen(w, new_.links[c.link - 1]);
                link = c.link;
            }
            if (styleBits(new_, c) != pen) {
                try writeStyle(w, new_.styles[c.style]);
                pen = styleBits(new_, c);
            }
            try writeCellAt(w, new_, c, x);
            x += if (c.wide) 2 else 1;
            // Writing the last column leaves the cursor there, not past it.
            cur_x = if (x < cols) x else null;
        }
    }
    if (link != 0) try w.writeAll(link_close);
    if (pen != 0) try w.writeAll("\x1b[0m");
}

/// Returns the link to write the unchanged `cells` with, if they can be
/// written with the current pen and either the current link or none. Closing
/// the link is allowed only if the next cell written, `next_link`, would
/// close it anyway, so a link is not split in two.
fn gapLink(s: *const Snapshot, cells: []const Cell, pen: u128, link: u16, next_link: u16) ?u16 {
    const gap_link = cells[0].link;
    if (gap_link != link and !(gap_link == 0 and next_link != link)) return null;
    for (cells) |c| if (c.link != gap_link or styleBits(s, c) != pen) return null;
    return gap_link;
}

// --------------------------------------------------------------------------
// Scrolling
// --------------------------------------------------------------------------

/// Rows `top` to `bottom` moved up (or down) by `n`, with blank rows coming
/// in at the other end.
const Scroll = struct {
    top: u16,
    bottom: u16,
    n: u16,
    up: bool,

    /// Sets `src` to the rows of the old screen the client shows after the
    /// scroll.
    fn apply(s: Scroll, src: []?u16) void {
        for (src, 0..) |*r, y| r.* = @intCast(y);
        var y: usize = s.top;
        while (y <= s.bottom) : (y += 1) {
            if (s.up) {
                src[y] = if (y + s.n <= s.bottom) @intCast(y + s.n) else null;
            } else {
                src[y] = if (y >= s.top + s.n) @intCast(y - s.n) else null;
            }
        }
    }

    /// Deletes (or inserts) lines at the top of a scrolling region, which
    /// every terminal does, then resets the region.
    fn write(s: Scroll, w: *Writer) Writer.Error!void {
        try w.print("\x1b[{d};{d}r\x1b[{d}H\x1b[{d}{c}\x1b[r", .{
            s.top + 1, s.bottom + 1, s.top + 1, s.n, @as(u8, if (s.up) 'M' else 'L'),
        });
    }
};

/// Returns the scroll that leaves the most non-blank rows of `new` that the
/// client already has in place, or null if none does.
///
/// It looks for the longest run of rows each `n` rows below (or above) where
/// it was in `old`. The run fixes the region: it ends `n` rows past the run.
///
/// Rows are matched by hash alone. A false match only makes a poorer scroll,
/// since `markChanges` compares the cells. `in_place` is as it is there.
fn findScroll(old: *const Snapshot, new_: *const Snapshot, in_place: []const bool) ?Scroll {
    const rows: usize = new_.rows;
    if (rows < 2 or rows > 1024) return null;
    const old_hash = old.row_hashes;
    const new_hash = new_.row_hashes;

    var best: ?Scroll = null;
    var best_score: usize = 0;
    for (1..rows) |n| {
        for ([_]bool{ true, false }) |up| {
            // New row y is old row y + n (up) or y - n (down).
            const first: usize = if (up) 0 else n;
            const last: usize = if (up) rows - n else rows;
            var run_start: usize = first;
            var score: usize = 0;
            var y = first;
            while (y <= last) : (y += 1) {
                const matches = y < last and blk: {
                    const oy = if (up) y + n else y - n;
                    break :blk new_hash[y] == old_hash[oy];
                };
                if (matches) {
                    if (new_.row_ends[y] != 0 and !in_place[y]) score += 1;
                    continue;
                }
                if (score > best_score and y > run_start) {
                    best_score = score;
                    best = if (up)
                        .{ .top = @intCast(run_start), .bottom = @intCast(y - 1 + n), .n = @intCast(n), .up = true }
                    else
                        .{ .top = @intCast(run_start - n), .bottom = @intCast(y - 1), .n = @intCast(n), .up = false };
                }
                run_start = y + 1;
                score = 0;
            }
        }
    }
    return best;
}

/// Returns the bytes that turn the client's screen from `old` into `new`, as
/// a string, or an empty string if they show the same thing. Implements
/// `(vt/diff old new)`.
///
/// The client must show `old` exactly, and have the size of `new`, before it
/// applies them. Links without an ID are matched by the terminal's own
/// numbers, so `old` and `new` must be snapshots of the same terminal.
///
/// This function raises if memory runs out.
fn diff(argv: []wattle.Value) wattle.Error!wattle.Value {
    try wattle.fixarity(argv, 2);
    const old = try getSnapshot(argv, 0);
    const new_ = try getSnapshot(argv, 1);
    if (same(old, new_)) return wattle.string("");
    const out = &scratch.out;
    defer resetWriter(out);
    writeDiff(&out.writer, old, new_) catch return wattle.panic("out of memory");
    return wattle.string(out.written());
}

// ==========================================================================
// The module entry point
// ==========================================================================

fn defs(env: *wattle.Env) wattle.Error!void {
    wattle.nfuns(env, "vt", &.{
        wattle.reg("new", &new, "(vt/new cols rows)",
            \\Returns a new terminal of cols by rows, with no scrollback.
        ),
        wattle.reg("feed", &feed, "(vt/feed t bytes)",
            \\Feeds the terminal bytes of the program's output.
        ),
        wattle.reg("resize", &resize, "(vt/resize t cols rows)",
            \\Changes the terminal's size.
        ),
        wattle.reg("replies", &replies, "(vt/replies t)",
            \\Returns the terminal's replies to queries since the last call,
            \\for writing back to the program, and forgets them.
        ),
        wattle.reg("snapshot", &snapshot, "(vt/snapshot t)",
            \\Returns an immutable snapshot of what the terminal shows and the
            \\last text copied to the clipboard. Two snapshots that show the
            \\same thing, with no copy between them, are equal.
        ),
        wattle.reg("diff", &diff, "(vt/diff old new)",
            \\Returns the bytes that turn a screen showing snapshot old into
            \\one showing snapshot new, or an empty string if they are equal.
            \\The screen must have the size of new first.
        ),
        wattle.reg("size", &sizeOf, "(vt/size snapshot)",
            \\Returns the size of snapshot as [cols rows].
        ),
        wattle.reg("text", &text, "(vt/text snapshot)",
            \\Returns the text of each row of snapshot, without trailing
            \\blanks, as a tuple of strings.
        ),
        wattle.reg("cursor", &cursorOf, "(vt/cursor snapshot)",
            \\Returns the cursor of snapshot as a map of :x, :y and :visible.
        ),
        wattle.reg("title", &titleOf, "(vt/title snapshot)",
            \\Returns the title of snapshot.
        ),
        wattle.reg("allocated", &allocated, "(vt/allocated)",
            \\Returns the bytes snapshots have allocated, in all. The garbage
            \\collector counts only a small part of each snapshot, so a
            \\program that takes many should collect when this has grown.
        ),
    });
}

comptime {
    wattle.entry(defs);
}
