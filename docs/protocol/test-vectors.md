# krdesk/1 test vectors

Hexadecimal strings below show the complete application record, without QUIC framing.

| Record | Values | Hex |
|---|---|---|
| Settings | 8,000,000 bit/s, 60 fps | `050000001c7b2262697472617465223a383030303030302c22667073223a36307d` |
| Pointer datagram | sequence 4, x 32768, y 65535 | `04000000048000ffff` |
| Audio datagram | sequence 1, PTS 10000 µs, payload `fcfffe` | `03000000010000000000002710fcfffe` |
| Recovery stream | generation 1, sequence 3, PTS 10000 µs, a six-byte access unit | `010000000100000003000000000000271000000006000000026588` |
| Data shard | Same access unit, random-access flag, 256-byte shard size, index 0 | `0101000000010000000300000000000027100000000601000000000000026588` |

The video payload here is a framing fixture. Use a real encoder output to test decoders. Feed the settings record split at any byte boundary to a stream parser, followed immediately by a second record. To test parity, packetize a frame with four shards, drop data index 1, deliver the remaining datagrams in reverse order and compare the recovered bytes with the original.
