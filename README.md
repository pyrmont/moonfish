# Moonfish

Moonfish is a [Mosh][] server that passes OSC 8 hyperlinks through to the
client. It provides `moonfish`, a replacement for Mosh's `mosh-server`,
written in the [Wattle][] programming language with native modules in
Zig. It works with stock `mosh-client` and with other Mosh clients.

[Mosh]: https://mosh.org
[Wattle]: https://github.com/pyrmont/wattle

Moonfish is in development. It runs sessions with stock `mosh-client`;
each update sends whichever is shortest: a full repaint, the changed cells,
or a scroll followed by the changed cells.

## Using

Install `moonfish` on the server and point the client at it:

```console
$ mosh --server=moonfish example.com
```

If you have detached sessions on the server, a new login shell starts with a
notice that lists their process IDs. A session is detached once its client has
not been heard from for 30 seconds. The notice covers only Moonfish sessions,
which are recorded in `~/.local/state/moonfish` (or `moonfish` in
`$XDG_STATE_HOME`). A detached session cannot be resumed from a new client,
but it can be ended with `kill`.

## Building

Building requires [Wattle][] and Zig 0.17.1:

```console
$ wattle build exe
```

The executable is written to `zig-out/bin/moonfish`. To build for a Linux
host, pass a target, which links the executable statically:

```console
$ wattle build exe -t x86_64-linux-musl
```

## Testing

```console
$ wattle build exe
$ wattle build lib
$ wattle test
```

## Licence

Moonfish is licensed under the MIT Licence. See [LICENSE][] for more details.

[LICENSE]: LICENSE
