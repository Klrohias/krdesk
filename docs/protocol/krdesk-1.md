# krdesk/1

krdesk carries [desktop and device services](services.md) over QUIC. A viewer initiates a connection to a host. UDP port 47321 is the default for direct connections and the host can choose another port. The [connection architecture](connection-architecture.md) describes how connection establishment hands off to the application session.

## Transport and authentication

Use QUIC v1 with TLS 1.3 and the ASCII ALPN `krdesk/1`. Both peers enable the RFC 9221 DATAGRAM extension. Application messages require 1-RTT keys. A viewer opens bidirectional stream 0 for control and writes the eight ASCII bytes `krdesk/1` before its first record. Hosts identify the first client-initiated bidirectional stream by that preface. The host can open one active unidirectional recovery stream, with a second allowed briefly while an earlier stream is being cancelled. Viewers replenish unidirectional stream credit as recovery streams retire, so recovery remains available for the full session. Datagram kinds multiplex on the same QUIC connection.

The host certificate uses ECDSA P-256. Before sending an access code, the viewer verifies that SHA-256 over the leaf certificate's DER SubjectPublicKeyInfo exactly matches the trusted fingerprint. TLS verifies proof of possession of the corresponding private key. For an unknown host, the Apple and Windows viewers obtain the certificate fingerprint in a TLS probe with no application streams. The viewer displays the endpoint and full SHA-256 fingerprint for the user to compare with the host's fingerprint through a trusted channel. Upon confirmation, the viewer starts a fresh QUIC connection pinned to that fingerprint. It remembers the fingerprint per host and port after the pinned connection opens. If a remembered fingerprint changes, the viewer blocks the connection and requires the user to explicitly forget the device and confirm it again. The persisted fingerprint record remains `krdesk:v1:` followed by the unpadded base64url encoding of the 32-byte fingerprint.

The control state advances through `hello → welcome → authenticate → authResult`. A host may return a rejection in place of `welcome`. Open a new connection after a rejection. Media, input and negotiated [service streams](services.md) are valid only after `authResult` with result `accepted`. A host can signal desktop unavailability through `status` before closing. A viewer can send `ping` after authentication and the host replies with the same sequence in `pong`. Both ends close an idle connection after approximately ten seconds without incoming traffic. Release pressed keys and pointer buttons when the viewer sends `releaseAll`, the connection closes or the desktop becomes unavailable.

The [same-account cloud path](p2p.md) supplies an invitation ID and proof in `Authentication` after checking the host's cloud-advertised public key. The cloud host accepts these fields on the connection for that invitation. Direct connections use the `code` field.

The macOS host admits one viewer, reserves the session and rotates its temporary code in the same serialized operation, and allows one code attempt per connection. Code comparison is over the exact UTF-8 bytes. The temporary code is an eight-character ASCII decimal string, including leading zeros. Fixed codes contain 8–64 UTF-8 bytes, excluding control characters. In either-code mode both credentials independently grant access. Five failures per source or 30 total in a rolling minute throttle further attempts.

## Control records

Each record starts with a one-byte `ControlType`, followed by a big-endian unsigned 32-bit body length and that many bytes of Protocol Buffers binary data. Body length is 0–65,536 bytes. [`src/protocol/control.proto`](../../src/protocol/control.proto) defines the type numbers and handshake payloads. [Desktop payloads](../../src/protocol/desktop.proto) define the settings, media configuration, status and input. Close on invalid framing, unknown record types, malformed payloads or messages that are invalid for the current state. `Empty` normally serializes to zero bytes. Unknown Protobuf fields can be ignored. The ALPN and stream preface remain `krdesk/1` for this internal revision. Update both peers together when moving from the earlier JSON encoding.

| Payload | Control records | Direction |
|---|---|---|
| `Hello` | `hello` | Viewer → host |
| `Welcome` | `welcome` | Host → viewer |
| `Authentication` | `authenticate` | Viewer → host |
| `Reply` | `authResult`, `settingsResult` | Host → viewer |
| `Settings` | `settings` | Viewer → host |
| `VideoConfig` | `videoConfig` | Host → viewer |
| `Empty` | `keyframeRequest`, `close` | Viewer → host for `keyframeRequest`, either for `close` |
| `FrameRef` | `keyframeAck` | Viewer → host |
| `Input` | `input` | Viewer → host |
| `Status` | `status` | Host → viewer |
| `Clock` | `ping`, `pong` | Viewer → host for `ping`, host → viewer for `pong` |

For Desktop, `Hello` carries the requested settings. Unknown codec values in its offer can be skipped. `Welcome` selects a concrete offered codec and reports a concrete desktop state. `authResult` includes the applied settings on success. `settingsResult` always carries the settings in effect after the request. The macOS viewer and host support 30 and 60 fps and use 500,000–50,000,000 bit/s for the video target. Send a new `videoConfig` and an initial recovery frame for a new generation.

Advertise `xor8` in `Hello` and enable it only if returned in `Welcome`. Feature strings are the extension point for relative pointer input, gamepads, additional recovery schemes and desktop capabilities.

A viewer whose decoder may need more input after a keyframe can advertise `recovery-followup`. A host that echoes the feature in `Welcome` sends a short burst of video after receiving the recovery acknowledgment, even on a static desktop.

A viewer can advertise `desktop-transition`. A host that echoes the feature may send `status` with `unavailable` during an interactive desktop change and keep the session open. The viewer pauses input, hides the last image and discards its pending video dependencies. The host drops queued input for the old desktop, sends `status` with `available` and a higher-generation `videoConfig`, and provides a recovery frame. The viewer resumes input after the new generation produces an image. A host that cannot recover sends `close` and ends the session. A Windows service host can recover for older viewers by sending the new generation and recovery frame without intermediate `status` records.

`Input` contains one event and its encoded body is limited to 1,024 bytes. Both key and button events carry `down` explicitly, including `false` for release. Repeat a key-down event for keyboard auto-repeat. Send the pointer coordinates with each button or scroll event so that control stream and DATAGRAM reordering cannot change the event's target. Compare wrapping sequence numbers using a half-range comparison and discard stale pointer movement.

When both peers negotiate `text-input`, a viewer may send `Input.text` after authentication. Each event carries 1–900 UTF-8 bytes of committed IME text. A viewer splits longer commits on Unicode scalar boundaries. The host injects the text into the focused application, treating tab and line breaks as Tab and Enter. IME composition and candidate selection are local to the viewer. Hardware keys and the built-in keyboard still use HID input events.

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

Each recovery stream starts with `kind:u8 = 1`, then `generation:u32 sequence:u32 pts:u64 frameBytes:u32`, followed by exactly one random-access video access unit and FIN. The receiver can acknowledge the reference as soon as its decoder accepts the complete access unit. The acknowledgment allows the sender to resume dependent frames, including when the decoder needs additional input before it produces its first image. The sender pauses dependent frames until this acknowledgment, cancels stale recovery streams, and can retry with a newer random-access frame. Receivers can hold one recovery frame while its control configuration arrives. A decoding failure or an unrecoverable dependency gap can trigger `keyframeRequest`. Coalesce requests during loss and congestion. Other video access units use DATAGRAM with no transport retransmission.

Opus packets are raw RFC 6716 packets at 48 kHz stereo. The audio sequence increments per 10 ms of encoded audio. Use the shared capture clock for synchronization, a short playout buffer and packet loss concealment. Audio, pointer updates and video have independent queue limits and expiry policies. Keep audio and input responsive during video recovery.

## Compatibility and tests

The macOS implementation uses the protocols in [RFC 9000](https://www.rfc-editor.org/rfc/rfc9000.html), [RFC 9001](https://www.rfc-editor.org/rfc/rfc9001.html), [RFC 9221](https://www.rfc-editor.org/rfc/rfc9221.html) and [RFC 6716](https://www.rfc-editor.org/rfc/rfc6716.html). Windows can implement this protocol over an independent standards-compliant QUIC library. [Test vectors](test-vectors.md) are suitable for checking a second implementation.
