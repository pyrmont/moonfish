# Moonfish

[![Latest Release][release-badge]][release-latest]
[![Test Status][test-badge]][test-status]

[release-badge]: https://img.shields.io/github/v/release/pyrmont/moonfish
[release-latest]: https://github.com/pyrmont/moonfish/releases/latest
[test-badge]: https://github.com/pyrmont/moonfish/actions/workflows/test.yml/badge.svg
[test-status]: https://github.com/pyrmont/moonfish/actions/workflows/test.yml

Moonfish is a [Mosh][] server built on Ghostty's terminal emulator,
[libghostty-vt][]. It provides `moonfish`, a replacement for `mosh-server`
with support for modern terminal features, including hyperlinks, clipboard
copying and styled underlines. It works with stock `mosh-client`, though
some features need a client that supports them.

Moonfish is written in the [Wattle][] programming language with native
modules in Zig.

[Mosh]: https://mosh.org
[libghostty-vt]: https://github.com/ghostty-org/ghostty
[Wattle]: https://github.com/pyrmont/wattle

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

See [`moonfish(1)`][moonfish-man] for the full reference (`man moonfish`).

[moonfish-man]: man/man1/moonfish.1.predoc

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

## Installing

Move the `moonfish` binary somewhere on your path and the man page to the
appropriate location. For example:

```console
# use sudo or doas depending on the permissions of the target directories
$ sudo cp zig-out/bin/moonfish /usr/local/bin/
$ sudo cp man/man1/moonfish.1 /usr/local/share/man/man1/
```

If you have Wattle installed, you can instead build and install `moonfish` and
its man page under your `WATTLE_PREFIX` in one step:

```console
$ wattle apps install https://github.com/pyrmont/moonfish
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
