# krdesk/1 test vectors

Hexadecimal strings below show the complete application record, without QUIC framing.

| Record | Values | Hex |
|---|---|---|
| Settings | 8,000,000 bit/s, 60 fps | `05000000070880a4e803103c` |
| Keyframe request | Empty body | `0800000000` |
| Scroll input | sequence 4, x 32768, y 65535, dx −3, dy 8 | `0a000000121a100a0a08041080800218ffff0310051810` |
| Key release | USB HID usage 4, down explicitly false | `0a000000060a0408041000` |
| Pointer datagram | sequence 4, x 32768, y 65535 | `04000000048000ffff` |
| Audio datagram | sequence 1, PTS 10000 µs, payload `fcfffe` | `03000000010000000000002710fcfffe` |
| Recovery stream | generation 1, sequence 3, PTS 10000 µs, a six-byte access unit | `010000000100000003000000000000271000000006000000026588` |
| Data shard | Same access unit, random-access flag, 256-byte shard size, index 0 | `0101000000010000000300000000000027100000000601000000000000026588` |
| Hello | H.264 and HEVC, default settings, `xor8` | `01000000130a02010212070880a4e803103c1a04786f7238` |
| Welcome | H.264, available desktop, `xor8` | `020000000a080110011a04786f7238` |
| Authenticate | Code `00112233` | `030000000a0a083030313132323333` |
| Auth result | Accepted with default settings | `040000000b080112070880a4e803103c` |
| Auth result | Invalid code | `04000000020802` |

The video payload here is a framing fixture. Use a real encoder output to test decoders. Feed the settings, keyframe request, and input records consecutively to a stream parser. Split the combined bytes at every possible boundary. To test parity, packetize a frame with four shards, drop data index 1, deliver the remaining datagrams in reverse order and compare the recovered bytes with the original.
