# Session services

krdesk provides services over a single authenticated QUIC connection. IP, public device ID and same-account access carry the same service protocol. The connection path supplies TLS identity and, for cloud connections, an invitation proof. The host applies its access policy during authentication.

| Service | Number | Session traffic |
| --- | --- | --- |
| Desktop | 1 | Desktop control records, media datagrams and recovery streams |
| Files | 2 | A bidirectional stream per file operation |
| Terminal | 3 | Reserved for a reliable interactive session |
| Port forwarding | 4 | Reserved for reliable streams bound to forwarding rules |
| Wallpaper | 5 | Reserved for device artwork requests and responses |

The shared [service schema](../../src/protocol/service.proto) defines these identifiers. Each service owns its messages, host policy, flow-control limits and completion rules. The current host implements Desktop and Files.

## Negotiation

1. Open control stream 0 with the `krdesk/1` preface and send `Hello`. The `primary_service` field selects the purpose of the session. A missing or zero value selects Desktop. The `services` list offers additional services the viewer can use alongside the primary service.
2. The host returns `Welcome` with the corresponding primary service and the supported intersection in `services`. For a primary service that uses service streams, include that service in the returned list. A host that cannot offer the primary service returns `authResult(unsupported)`. A viewer checks the primary service and accepted list before sending credentials. Legacy Desktop peers continue to use the same Desktop handshake.
3. Authenticate on stream 0. A successful result authorizes negotiated services subject to their current host policy. Desktop sessions negotiate codecs and settings as described in [krdesk/1](krdesk-1.md). Files sessions omit desktop settings and do not start media or input capture. Ping, pong and close apply to every session.
4. Open service streams only after an accepted authentication result. Closing the session cancels its service streams.

## Reliable service streams

The viewer opens a new client-initiated bidirectional stream after stream 0. It writes the four ASCII bytes `KRS1`, then a big-endian unsigned 32-bit record length and a serialized `ServiceOpen` message. For Files, the complete preface and header are `4b 52 53 31 00 00 00 02 08 02`.

The host routes the stream by its negotiated service after checking admission, applicable host policy and the service's stream budget. Reset an early, unnegotiated, malformed or over-budget stream. The session and other streams can continue. After its header, each stream carries the selected service's protocol. Each direction can send FIN independently. An incomplete stream releases its slot and discards any unfinished operation. The host retires completed or reset streams and replenishes QUIC stream credit.

The macOS host allows up to two active service streams per connection. The [Files service](file-transfer.md) times out a blocked read or write after 30 seconds on macOS. Desktop recovery and its QUIC credit are managed independently.
