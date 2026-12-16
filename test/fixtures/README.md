# Fixtures

Byte vectors for checking Moonfish's OCB, packet, fragment, zlib, protobuf and
transport code against Moshi's Mosh client and against stock mosh-server 1.4.0.
All are text: one vector per line, `<name> <hex>`; `#` starts a comment.

## moshi.txt

Generated from Moshi's Swift code (`Moshi/Connection/Mosh/`), so a Moonfish
encoder that matches these matches Moshi byte for byte. Every encrypted vector
uses `key` = `000102…0f`.

| Name | What it is |
| ---- | ---------- |
| `ocb_to_client_seq7_*` | AES-128-OCB of `hello`. The nonce is 4 zero bytes and the 8-byte sequence 7 with the direction bit set (server to client). `sealed` is the ciphertext followed by the 16-byte tag. |
| `ocb_to_server_seq7_*` | The same with the direction bit clear (client to server). |
| `packet_to_client_datagram` | A full datagram: sequence 7, server to client, timestamp `0x1234`, no timestamp reply (`0xFFFF`), payload `hello`. The plaintext is `1234ffff68656c6c6f`, and its first 8 bytes are the sealed nonce's last 8. |
| `packet_to_server_datagram` | The same, client to server. |
| `fragment_0`…`_2` | `fragments_input` (bytes 0–249) split into 100-byte fragments, instruction ID 3. Header: u64 ID, u16 number with the top bit marking the last. |
| `fragment_empty` | An empty instruction: one final fragment, ID 0. |
| `zlib_compressed` | `zlib_input` (`"mosh "` × 200), compressed with zlib framing (`78 9c`). Other compressors may give other bytes; only decompressing to the same input matters. |
| `instruction` | An `Instruction`: version 2, old 1, new 300, ack 2, throwaway 1, diff `09 08`. |
| `instruction_shutdown` | new = `UINT64_MAX`, the shutdown state. |
| `user_*` | `UserMessage` diffs: keystroke `a`; resize 80×24; both in one message. |
| `host_*` | `HostMessage` diffs: hostbytes `hi`; resize 100×30; echo_ack 42; all three together. |
| `xchg_*` | A short exchange (see below). |

The exchange, as Moshi's transport produced it (times in ms):

1. `xchg_1_client_first_contact_0`: client, t=0. Old 0, new 0, ack 0, empty diff.
2. `xchg_2_client_keystroke_a_0`: client, t=20. Old 0, new 1, diff = keystroke `a`.
3. `xchg_3_server_hi_datagram`: server (written by hand in the test, not by
   Moshi's transport), seq 0, ts 25, ts_reply 20, fragment ID 0. Its
   instruction, `xchg_3_server_instruction`, has old 0, new 3, ack 1 and diff =
   hostbytes `hi`.
4. `xchg_4_client_ack_0`: client, t=130, ts_reply 125. Old 1, new 1, ack 3, empty diff.

Moshi's client datagrams start at fragment ID 1, and its timestamp is the low 16
bits of the transport's millisecond clock.

## mosh-server-1.4.0-session.txt

A real session between stock mosh-client and mosh-server 1.4.0 (Homebrew,
macOS), captured on loopback, with `/bin/cat` as the shell. It has the key from
the `MOSH CONNECT` line (base64 decoded) and, for each of the 10 datagrams, its
decoded fields, the bytes on the wire and the plaintext after OCB.

Notable for Moonfish:

- **Chaff.** Every mosh instruction has field 7 (chaff, random padding bytes).
  Moshi sends none. A receiver must ignore field 7.
- **First client state.** Stock mosh-client's first instruction is new 1 with a
  resize (80×24). Moshi's is new 0 with an empty diff.
- **Echo ack goes first.** The server's diffs put echo_ack before the hostbytes.
- **Diffs are from the acked state.** Server seq 3 (state 2→4) repeats seq 2's
  hostbytes (2→3) plus an echo ack, because the client hadn't acknowledged 3 yet.
- **Hostbytes are a redraw.** They aren't the PTY's raw output: typing `a` CR
  into `cat` produced `a ESC[?25l CR LF a CR LF ESC[?25h`.
- **Shutdown.** The client sends new `UINT64_MAX`, and the server answers with
  ack `UINT64_MAX`.

No OSC 8 traffic is in the capture, since 1.4.0 drops it anyway.
