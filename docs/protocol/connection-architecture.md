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
- Windows `transport` establishes TLS with Quinn and rustls. The Rust host and viewer sessions use the resulting connection to open control and recovery streams and exchange datagrams. The host uses the peer IP address as its admission source.
- Android `Session` takes a `SessionConnector` and consumes its `SessionConnection`. The current connector uses Kwik and verifies the pinned identity before returning the control channel.

## Connection lifecycle

1. Complete TLS before opening application streams. Fingerprint discovery completes the handshake and opens no application stream. A subsequent session verifies the accepted P-256 public key fingerprint during TLS.
2. The viewer opens bidirectional stream 0 and writes `krdesk/1`. The host admits the first client-initiated bidirectional stream with the preface. Use the stream and preface to start the control handshake. Send media and pointer datagrams within the negotiated DATAGRAM limit, which the backend can publish independently of control-stream readiness.
3. Route subsequent server-initiated unidirectional streams to the viewer's recovery receiver. Bound concurrent recovery readers and retire each completed, reset or discarded stream. QUIC's `MAX_STREAMS` limit is cumulative. Use the backend's credit management to replenish the receive window as streams retire.
4. Queue reliable control writes in order and bound unreliable traffic independently. Finish final control records with a stream FIN, with a bounded drain during shutdown. A failed recovery transfer releases its slot while the session continues. A control or connection failure ends the session and completes pending operations.

A matching `keyframeAck` resumes dependent frames immediately. Desktop hosts allow time to transfer the recovery payload at the target bitrate in addition to the ACK timeout. Apple and Windows recovery readers use an inactivity timeout that restarts as bytes arrive. The 2 MiB frame limit and concurrent stream limit bound memory use during slow transfers.

Apple implements these rules with Network.framework. The dialer starts its `NWConnectionGroup` in DATAGRAM mode and extracts stream 0. `QUICLink` owns readiness, control framing and teardown on one serial queue. `DatagramChannel` owns the lossy flow and `RecoveryStreams` advances the receive limit when a stream is retired.

Windows uses Quinn for QUIC streams and DATAGRAM and rustls to verify proof of possession of the pinned P-256 key. Its Rust session tasks own the control stream, bounded media delivery and recovery tasks.

`src/apple/Checks/run.sh transport --load` and `cargo test --manifest-path src/windows/Cargo.toml transport::tests` exercise connection setup, DATAGRAM traffic and repeated recovery streams. The default Windows test transports QUIC packets through memory. On a machine with working loopback UDP, run the Windows socket check with `cargo test --manifest-path src/windows/Cargo.toml windows_dual_stack_udp -- --ignored`.

## Additional reliable channels

Future reliable features need a negotiated stream type and a bounded stream router at the association layer. Use a dedicated reliable stream per terminal session, transfer or forwarded connection. Give each type its own authorization, flow control, cancellation and concurrency limits. Validate the channel type and authorization before delivering any content to a feature. Reserve the existing control stream for admission, negotiation and small coordination messages. A future stream router can claim a negotiated stream at the current inbound classification point before assigning it to a channel owner.

## Future device-ID routing

1. The host registers its device ID and public identity over an outbound signaling connection. The viewer resolves the device ID through that service. A device ID is a lookup key. The connection provider still verifies the peer key before the application sends an access code.
2. Signaling coordinates candidate exchange and the peers select a direct or relayed path. The provider owns any UDP socket and QUIC role needed for that attempt. This mode can accept a session from the provider without running the direct mode's public UDP listener. The application viewer and host roles determine who opens the control stream and who may send media.
3. The provider hands the ready connection to the existing session. The host continues to enforce its access-code policy. Supply a source key that is stable across retries for per-source throttling. An unverified, caller-supplied device ID or a new route identifier per attempt is unsuitable for that purpose.

Signaling, NAT traversal, relay operation, and discovery trust for device IDs require their own implementation. In particular, the QUIC backend used for P2P must support the socket ownership and path setup the chosen traversal mechanism needs.
