# Session connections

The application session uses the same channels whether a peer is reached at an IP address or through a future device directory. The current connector dials the address and UDP port over QUIC. The direct host uses a QUIC listener to supply incoming connections to the host session. A future rendezvous provider can supply a connection to that same session entry point.

| Layer | Responsibility |
|---|---|
| Connection establishment | Resolve the target and produce a peer-verified connection. The direct implementation handles address resolution, QUIC setup and device fingerprint verification. |
| Connection channels | Open and frame the reliable control stream, demultiplex datagrams, deliver a bounded keyframe recovery stream, and close pending operations when the connection ends. |
| Application session | Negotiate codecs and quality, authenticate the access code, and decide when media and input may be consumed. |
| Media and input | Capture, encode, reassemble, decode and present the desktop. Apply keyboard and pointer events after access is granted. |

The control stream carries Protobuf records. Video shards, Opus packets and pointer movement use the QUIC DATAGRAM extension with distinct queue budgets. A recovery frame travels on a separate unidirectional stream, and its acknowledgement travels on the control stream. These are independent application channels on one QUIC connection. The layouts and test vectors are specified in [krdesk/1](krdesk-1.md) and [test vectors](test-vectors.md).

## Platform boundaries

- macOS viewer and host sessions consume `SessionConnection`. `DirectQUICConnections` supplies the viewer connection and `QUICListener` supplies the host connection. Another provider hands an incoming connection to `HostController.accept`.
- Windows `ViewerSession.Open` takes a `ConnectSession` delegate. `HostServer` can run without constructing a listener and accepts `ISessionConnection` through `AcceptConnection`.
- Android `Session` takes a `SessionConnector` and consumes its `SessionConnection`. The current connector uses Kwik and verifies the pinned identity before returning the control channel.

## macOS connection lifecycle

`QUICLink` owns the `NWConnectionGroup` and publishes readiness once TLS, the control stream and the datagram flow are all ready. The dialer creates the group in DATAGRAM mode, then explicitly opens bidirectional stream 0. The viewer's group receives incoming datagrams. A control channel consumes or writes the stream preface and owns the record parser and send budget. Datagrams and recovery streams have independent lifetimes and budgets. If one recovery stream expires, its slot is freed and the session remains open.

The viewer starts `Hello` only after the link is ready. The admission deadline covers `Welcome` and `AuthResult` and reports which reply is pending. The transport separately reports TLS setup, control I/O and idle timeouts. `src/apple/Checks/run.sh transport --load` checks the transport under media load and repeats admission and close against one listener.

## Additional reliable channels

Future reliable features need a negotiated stream type and a bounded stream router at the association layer. Use a dedicated reliable stream per terminal session, transfer or forwarded connection. Give each type its own authorization, flow control, cancellation and concurrency limits. Validate the channel type and authorization before delivering any content to a feature. Reserve the existing control stream for admission, negotiation and small coordination messages. A future stream router can claim a negotiated stream at the current inbound classification point before assigning it to a channel owner.

## Future device-ID routing

1. The host registers its device ID and public identity over an outbound signaling connection. The viewer resolves the device ID through that service. A device ID is a lookup key. The connection provider still verifies the peer key before the application sends an access code.
2. Signaling coordinates candidate exchange and the peers select a direct or relayed path. The provider owns any UDP socket and QUIC role needed for that attempt. This mode can accept a session from the provider without running the direct mode's public UDP listener. The application viewer and host roles determine who opens the control stream and who may send media.
3. The provider hands the ready connection to the existing session. The host continues to enforce its access-code policy. Supply a source key that is stable across retries for per-source throttling. An unverified, caller-supplied device ID or a new route identifier per attempt is unsuitable for that purpose.

Signaling, NAT traversal, relay operation, and discovery trust for device IDs require their own implementation. In particular, the QUIC backend used for P2P must support the socket ownership and path setup the chosen traversal mechanism needs.
