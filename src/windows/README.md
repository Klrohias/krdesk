# krdesk for Windows

krdesk is a WPF remote desktop application for Windows 10 22H2 and Windows 11 x64. The same app can host a session or view a Windows or macOS host using `krdesk/1`. The host captures its primary display up to 1920 × 1080. Video uses hardware H.264, with 30 and 60 fps and 0.5–50 Mbps available in the viewer. System audio uses stereo Opus, and input uses the protocol's absolute pointer and USB HID keyboard events.

## Run

1. Extract `krdesk-windows-x64.zip` and run `krdesk.exe`. The ZIP includes the .NET runtime and the NuGet-provided OpenSSL MsQuic runtime. Both PCs need a graphics driver with D3D11 video support. The Windows host needs a Media Foundation hardware H.264 encoder, and the Windows viewer needs a D3D11 hardware H.264 decoder. Windows N editions may need the Media Feature Pack. The app uses the default Windows audio endpoints.
2. On the host, select a code mode and click **开启接入**. The default port is UDP **47321**. Allow inbound traffic for the executable and chosen UDP port on the network profile you intend to use. The viewer must be able to reach the host directly over UDP.
3. On the viewer, enter the host IP or DNS name, UDP port and access code. For a new device, compare the full SHA-256 fingerprint with **查看本机设备指纹** on the host before confirming. If a remembered fingerprint changes, verify the change with the host and use **忘记设备** before reconnecting. The host rotates the temporary code after each accepted session.
4. Click the video to send input. **应用画质** changes bitrate and frame rate during the session. **全屏** or F11 toggles full screen. **断开** ends the viewer session. The host can end the session independently with **断开会话** or close the listener with **停止接入**.

Use a logged-in, unlocked host. To control already-elevated apps on the ordinary desktop, start the host manually with **Run as administrator**. Handle UAC secure-desktop prompts and unlocking locally. A desktop switch ends the active session. Once the ordinary desktop is available again, the host can accept a fresh connection on the enabled port. HEVC, 120 fps, relative mouse input and gamepads are outside this release.

## Build and verify

Run from the repository root with the .NET 10 SDK and PowerShell 7.

```powershell
dotnet build src/windows/KRDesk/KRDesk.csproj -c Release
dotnet run --project src/windows/Checks -- --load
dotnet run --project src/windows/Checks -- --protocol-only --media --desktop
pwsh -File src/windows/publish.ps1
```

The script creates `dist/krdesk-windows-x64.zip`. `Meziantou.Framework.MsQuic` supplies the managed QUIC API. The self-contained ZIP uses the OpenSSL backend from `Microsoft.Native.Quic.MsQuic.OpenSSL` to support TLS 1.3 on Windows 10 and 11. Use the self-contained build when testing Windows 10.

The core checks read the shared wire fixtures. The network checks bind to IPv4 and IPv6 loopback by default. `--bind <local-ip>` selects a specific local address. `--load` exercises the transport with synthetic 60 fps / 50 Mbps video. The hardware checks use synthetic H.264 and the current desktop. `--protocol-only --session <local-ip>` briefly opens a local test window and uses the production host and viewer, including hardware presentation and a live settings change. That test sends video only to the specified address on the same machine. `--probe <host> [port]` displays the certificate fingerprint. `--viewer <host> <port>` reads a code from standard input and checks presentation and RTT using the pin already trusted by the WPF app. [Wire protocol](../../docs/protocol/krdesk-1.md)

## Device acceptance

Check Windows 10 and 11 against the shipping macOS implementation in both directions. Include IPv4/IPv6, all three code modes, hardware format and capability errors, audible system audio, keyboard and drag, black bars at different DPIs, full screen, focus loss, settings changes, lock/unlock, UAC desktop switches, and administrator windows. Use two machines for audio and input checks to avoid a capture/playback or input loop.

For game-streaming performance, use a wired network with RTT at or below 5 ms and a continuously moving 1080p60 source for 10 minutes at 20 Mbps. Record the OS, driver, GPU, presented frame rate and end-to-end latency measured with an external high-speed camera or equivalent method. Acceptance targets are at least 57 presented fps on average and P95 end-to-end latency at or below 100 ms, with stable queues. The viewer reports presented fps and RTT. The synthetic transport check measures delivery and is independent of end-to-end latency.
