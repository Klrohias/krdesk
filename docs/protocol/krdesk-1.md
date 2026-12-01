# krdesk/1

krdesk carries an interactive desktop session over QUIC. A viewer initiates a connection to a host. UDP port 47321 is the default and the host can choose another port.

## Transport and authentication

Use QUIC v1 with TLS 1.3 and the ASCII ALPN `krdesk/1`. Both peers enable the RFC 9221 DATAGRAM extension. Application messages require 1-RTT keys. A viewer opens one bidirectional control stream and writes the eight ASCII bytes `krdesk/1` before its first record. Hosts identify the application control stream by that preface. The host can open one active unidirectional recovery stream, with a second allowed briefly while an earlier stream is being cancelled. Datagram kinds multiplex on the same QUIC connection.

The host certificate uses ECDSA P-256. Before sending an access code, the viewer verifies that SHA-256 over the leaf certificate's DER SubjectPublicKeyInfo exactly matches the trusted fingerprint. TLS verifies proof of possession of the corresponding private key. For an unknown host, the macOS viewer reads the certificate and aborts that handshake before opening any application stream. It displays the endpoint and full SHA-256 fingerprint for the user to compare with the host's fingerprint through a trusted channel. Upon confirmation, the viewer starts a fresh QUIC connection pinned to that fingerprint. It remembers the fingerprint per host and port after the pinned connection opens. If a remembered fingerprint changes, the viewer blocks the connection and requires the user to explicitly forget the device and confirm it again. The persisted fingerprint record remains `krdesk:v1:` followed by the unpadded base64url encoding of the 32-byte fingerprint.

The control state advances through `hello → welcome → authenticate → authResult`. A host may return a rejection in place of `welcome`. Open a new connection after a rejection. Media and input are valid only after `authResult` with result `accepted`. A host can signal desktop unavailability through `status` before closing. A viewer can send `ping` after authentication and the host replies with the same sequence in `pong`. Both ends close an idle connection after approximately ten seconds without incoming traffic. Release pressed keys and pointer buttons when the viewer sends `releaseAll`, the connection closes or the desktop becomes unavailable.

The macOS host admits one viewer, reserves the session and rotates its temporary code in the same serialized operation, and allows one code attempt per connection. Code comparison is over the exact UTF-8 bytes. The temporary code is an eight-character ASCII decimal string, including leading zeros. Fixed codes contain 8–64 UTF-8 bytes, excluding control characters. In either-code mode both credentials independently grant access. Five failures per source or 30 total in a rolling minute throttle further attempts.

## Control records

Each record is a one-byte type, a big-endian unsigned 32-bit body length and that many bytes of UTF-8 JSON. The body is a JSON object from 2 to 65,536 bytes. Object key order is insignificant. Numbers in these schemas are integers. Integer fields are unsigned unless specified. A receiver can ignore extra JSON keys. Close on invalid framing, an unknown type or an invalid message for the current state.

| ID | Message | Direction | JSON fields |
|---:|---|---|---|
| 1 | hello | Viewer → host | `codecs` array of `"h264"` or `"hevc"`, `settings` object, `features` array of strings |
| 2 | welcome | Host → viewer | `codec`, `desktop`, `features` array of enabled features |
| 3 | authenticate | Viewer → host | `code` string |
| 4 | authResult | Host → viewer | `result`, `settings` on success |
| 5 | settings | Viewer → host | `bitrate` u32 in bits/s, `fps` u16 |
| 6 | settingsResult | Host → viewer | `result`, current `settings` |
| 7 | videoConfig | Host → viewer | `generation` u32, `codec`, `width` u16, `height` u16, `parameterSets` array of base64-encoded NAL units |
| 8 | keyframeRequest | Viewer → host | Empty object |
| 9 | keyframeAck | Viewer → host | `generation` u32, `sequence` u32 |
| 10 | input | Viewer → host | Fields described below |
| 11 | status | Host → viewer | `desktop` |
| 12 | ping | Viewer → host | `sequence` u32 |
| 13 | pong | Host → viewer | `sequence` u32 |
| 14 | close | Either | Empty object |

A settings object has `bitrate` and `fps` as in message 5. `desktop` is `available` or `unavailable`. `result` is `accepted`, `invalidCode`, `throttled`, `busy`, `unavailable`, `unsupported`, or `invalidSettings`. A failed settings change returns the settings that still apply. Send a new `videoConfig` and an initial recovery frame for a new generation. The macOS viewer and host support 30 and 60 fps and use 500,000–50,000,000 bit/s for the video target. The wire fields also represent higher rates and do not depend on the macOS UI presets.

The only v1 feature string is `xor8`. Advertise support in `hello` and enable it only when returned in `welcome`. The `features` mechanism is also the extension point for relative pointer input, gamepads, additional recovery schemes and desktop capabilities.

For input, `kind` selects the fields below. Send button coordinates with each event so that control stream and datagram reordering cannot change the target of a click.

| Kind | Additional fields |
|---|---|
| `key` | `key` u16 USB HID keyboard usage on page 0x07, `down` boolean. Repeat a down event for keyboard auto-repeat. |
| `button` | `button` u8 (0 left, 1 right, 2 middle), `down` boolean, `pointer` object, optional `clicks` u8 (defaults to 1) |
| `scroll` | `pointer` object, `dx` and `dy` signed i16 scroll deltas in pixels |
| `releaseAll` | No additional fields |

A `pointer` object has `sequence` u32, `x` u16 and `y` u16 with 0–65535 normalized coordinates, origin at the top-left of the captured display. Compare wrapping sequence numbers using a half-range comparison and discard stale pointer movement.

## Datagram and recovery wire formats

All integers are big-endian. A DATAGRAM application payload is at most 1150 bytes including the kind and header. Lower it as needed for the peer's transport limit and the path MTU. Video data uses a minimum shard size of 256 bytes. Video and audio PTS values are unsigned 64-bit microseconds from the same host capture origin.

| Kind | Header following the kind byte | Payload |
|---|---|---|
| 1 | `flags:u8 generation:u32 sequence:u32 pts:u64 frameBytes:u32 shardBytes:u16 index:u16` | One data shard |
| 2 | Same fields as kind 1 | One XOR parity shard |
| 3 | `sequence:u32 pts:u64` | One 10 ms Opus packet |
| 4 | `sequence:u32 x:u16 y:u16` | No additional bytes |

Video bit 0 in `flags` is the random-access flag. Other bits must be zero. An access unit uses a sequence increasing by one within a generation. Each unit consists of one or more NAL units, each prefixed by a 4-byte unsigned byte length. Use H.264 or HEVC 8-bit 4:2:0 with decode order matching presentation order. Send SPS/PPS for H.264 and VPS/SPS/PPS for HEVC in `videoConfig` without NAL length prefixes. Frame size is at most 2 MiB. A data index starts at zero and the last shard may be short.

When `xor8` is enabled, parity index `g` covers data indexes `8g` through `8g+7` that exist in the frame. The sender XORs the shards padded with zeroes to `shardBytes`. The parity payload is always `shardBytes` long. A receiver can reconstruct one missing shard per group and trims a reconstructed final shard to the original length. Duplicates and stale generations can be discarded. The macOS receiver bounds reassembly to eight frames and 8 MiB of shard capacity with a 55 ms deadline.

Each recovery stream starts with `kind:u8 = 1`, then `generation:u32 sequence:u32 pts:u64 frameBytes:u32`, followed by exactly one random-access video access unit and FIN. The receiver acknowledges the reference after decoding. The sender pauses dependent frames until this acknowledgment, cancels stale recovery streams, and can retry with a newer random-access frame. Receivers can hold one recovery frame while its control configuration arrives. An unrecoverable dependency gap can trigger `keyframeRequest`; coalesce requests during loss and congestion. Other video access units use DATAGRAM with no transport retransmission.

Opus packets are raw RFC 6716 packets at 48 kHz stereo. The audio sequence increments per 10 ms of encoded audio. Use the shared capture clock for synchronization, a short playout buffer and packet loss concealment. Audio, pointer updates and video have independent queue limits and expiry policies. Keep audio and input responsive during video recovery.

## Compatibility and tests

The macOS implementation uses the protocols in [RFC 9000](https://www.rfc-editor.org/rfc/rfc9000.html), [RFC 9001](https://www.rfc-editor.org/rfc/rfc9001.html), [RFC 9221](https://www.rfc-editor.org/rfc/rfc9221.html) and [RFC 6716](https://www.rfc-editor.org/rfc/rfc6716.html). Windows can implement this protocol over an independent standards-compliant QUIC library. [Test vectors](test-vectors.md) are suitable for checking a second implementation.
