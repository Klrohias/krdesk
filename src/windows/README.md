# krdesk for Windows

The WPF app hosts and views `krdesk/1` remote sessions on Windows 10 22H2 and Windows 11 x64. It captures the primary display at up to 1920 × 1080, encodes H.264 with Windows Media Foundation, and streams stereo Opus from the default audio output. The viewer offers 2, 8 and 20 Mbps presets, custom rates from 0.5 to 50 Mbps, and 30 or 60 fps.

## Run

1. Extract `krdesk-windows-x64.zip` and run `krdesk.exe`. The package includes .NET and the OpenSSL MsQuic runtime. Install the Media Feature Pack if H.264 is unavailable on a Windows N edition.
2. Under **远程协助** on the host, choose a temporary code, a fixed code, or either code. Select **开启接入**. Allow inbound UDP for the executable on the chosen port and network profile. The default port is **47321**. The temporary code rotates after a successful admission.
3. Enter the host address, UDP port and access code on the viewer. On the first connection, compare the displayed SHA-256 fingerprint with **查看本机设备指纹** on the host before confirming. Use **设备** to reconnect to a recent address or forget a trusted device.
4. Click the remote image to send keyboard and mouse input. Use **输入法** for committed text, **应用画质** to change streaming settings and **全屏** or F11 for fullscreen.

Keep the Windows host logged in and unlocked. Run the host as administrator to control elevated windows on the ordinary desktop. Handle the lock screen and UAC secure-desktop prompts locally. When Windows switches to the secure desktop, the app ends the active session and can accept a new one after the ordinary desktop returns.

The cloud settings can register this installation and display devices from the demo directory. Remote sessions currently connect by address, port and access code. [Cloud demo](../../docs/protocol/cloud-platform.md)

## Build and verify

Run from the repository root with .NET 10 SDK and PowerShell 7.

```powershell
dotnet build src/windows/KRDesk/KRDesk.csproj -c Release
dotnet run --project src/windows/Checks
dotnet run --project src/windows/Checks -- --transport
pwsh -File src/windows/publish.ps1
```

The app build generates C# bindings from `src/protocol/control.proto` through MSBuild. The publish script produces `dist/krdesk-windows-x64.zip`. QUIC runs through `Meziantou.Framework.MsQuic` with the NuGet OpenSSL runtime.

The checks exercise the shared wire vectors, fragmented control records, parity reassembly and access-code admission. `--transport` adds IPv4 and IPv6 loopback checks for TLS pinning, the control stream, bidirectional datagrams, consecutive recovery streams and connection shutdown. `--probe <host> <port>` displays a remote fingerprint. [Wire protocol](../../docs/protocol/krdesk-1.md)

Windows device acceptance covers screen capture and playback, keyboard and mouse injection, IME, WASAPI audio, DPI scaling, and desktop transitions. Test both directions with macOS and measure frame rate and latency during a sustained 1080p60 session. The current CPU capture and conversion path needs benchmarking before making game-streaming performance claims.
