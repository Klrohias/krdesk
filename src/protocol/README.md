# KRDesk shared protocol

`control.proto` defines the Protobuf payloads and record type values used on the QUIC control stream. See the [transport and media specification](../../docs/protocol/krdesk-1.md), the [wire test vectors](../../docs/protocol/test-vectors.md), the [session connection architecture](../../docs/protocol/connection-architecture.md), and the [service protocol](../../docs/protocol/services.md). `service.proto` defines the native service identifiers and stream header. `desktop.proto` owns desktop settings, media metadata and input payloads. `files.proto` defines the Files service messages.

All three builds generate their bindings from the relevant schemas and write the output to build directories. The first build on a machine needs access to fetch its dependencies and tools.

- macOS and iOS use the `GenerateProtocol` SwiftPM build-tool plugin. The Xcode app and test targets link the same local `KRDeskCore` package. SwiftPM resolves the pinned SwiftProtobuf release, fetches its bundled `protoc`, and builds `protoc-gen-swift` automatically.
- Android's `:protocol` Gradle module generates Java Lite bindings for Kotlin.
- Windows uses `protox` and `prost-build` to generate Rust bindings for Desktop and common service negotiation.

Build all three clients and update the test vectors for any intentional wire changes. Keep existing field numbers when extending a message and reserve retired numbers to prevent reuse.
