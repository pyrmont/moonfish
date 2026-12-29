# Changelog

Each release lists what changed since the release before it. The changes made
since the most recent release are under Unreleased.

## 0.1.0 (2026-12-30)

The first release of Moonfish, a Mosh server built on Ghostty's terminal
emulator, libghostty-vt. It provides `moonfish`, a replacement for
`mosh-server` that works with stock `mosh-client`. Specifically:

- `moonfish new` takes the arguments of `mosh-server new`, so
  `mosh --server=moonfish HOST` is enough to use it.
- Hyperlinks (OSC 8), curly and other styled underlines, and underline colours
  are sent to the client. They appear only in clients that support them.
- Text that a program copies with OSC 52, OSC 1337 or OSC 5522 is sent to the
  client's clipboard, up to 64 KiB at a time. Programs cannot read the
  clipboard.
- Each update sends the shortest of a full repaint, the changed cells, or a
  scroll followed by the changed cells.
- A new login shell starts with a notice of the user's detached sessions. A
  detached session can be ended with `kill`, but cannot be resumed from a new
  client.
- The Linux executables are statically linked.
- The options, files and environment variables are described in `moonfish(1)`.
