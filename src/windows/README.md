# krdesk for Windows

The Rust and GPUI app provides direct remote assistance. It can host a session or connect to a `krdesk/1` host. The Windows target is x64 with MSVC. It needs a D3D11-capable graphics driver, Windows Media Foundation and an interactive desktop. The target systems are Windows 10 22H2 and Windows 11. On Windows N editions, install the Media Feature Pack to use H.264.

## Build

Install stable Rust for `x86_64-pc-windows-msvc`, Visual Studio Build Tools with **Desktop development with C++**, a Windows SDK, and CMake. Run these commands from an x64 Developer PowerShell with CMake available on `PATH`.

```powershell
cd src/windows
cargo run --release --locked
cargo test --locked
```

To package the release from the repository root, run `pwsh -File src/windows/publish.ps1`. The script writes `dist/krdesk-windows-rust-x64.zip`; extract it and run `krdesk.exe`. Cargo generates the control messages from `src/protocol/control.proto` and statically builds libopus. The Microsoft Visual C++ x64 Redistributable may be needed on another computer.

## Connect

1. On the host, sign in and unlock the Windows desktop. Use **设置 → 远程设置** to configure the UDP port and access-code mode. Open **远程协助 → 允许控制本机** and click **开启接入**. Allow inbound traffic for the selected UDP port on the intended network. The default is **47321**.
2. On the viewer, enter the host IP address or hostname, UDP port and access code. On first use, compare the full fingerprint with **本机设备指纹** on the host. The viewer remembers the confirmed fingerprint per endpoint. If the device key changes, verify the replacement with the host before using **忘记设备** and reconnecting.
3. Click the video to focus remote keyboard input. Use **发送文字** for local IME entry when negotiated. The viewer can send pointer movement, clicks, dragging, scrolling and HID key events, mute the remote audio, switch to fullscreen, and change between 30 and 60 fps and 0.5–50 Mbps while connected.

The host accepts one viewer at a time. The eight-digit temporary access code rotates after acceptance. The fixed code is saved in Windows Credential Manager. Closing the main window while hosting hides it in the notification area. The tray menu can reopen the window, stop accepting connections, disconnect the current viewer, or quit. **登录时启动** registers the current executable for the signed-in user. Select **开启接入** to begin hosting after the application starts.

**设备列表 → 最近连接** keeps the latest 30 successfully authenticated direct connections. Choose **连接** to fill in that device's endpoint and enter its current access code. The history, device key and confirmed fingerprints persist under `%LOCALAPPDATA%\com.klrotech.krdesk\rust`.

## Cloud platform

Open **设置 → 高级设置**, save the service URL, then enable **云平台**. Select **登录** at the bottom of the sidebar. Signing in registers the Windows installation under the account and preserves its existing device name. **设备列表 → 云平台设备** lists registrations and lets you refresh or rename them. Signing out unregisters this installation and revokes the current session. Turning off cloud features pauses cloud requests. The saved session remains in Windows Credential Manager and resumes if it is still valid when re-enabled.

Cloud records provide account-level device management. Remote sessions still connect directly using the host address, UDP port and access code. [Cloud platform protocol](../../docs/protocol/cloud-platform.md)

## Media and desktop support

DXGI Desktop Duplication captures the primary display. Media Foundation tries an H.264 hardware encoder first, then uses the Windows software encoder if hardware initialization fails or stalls before a keyframe. The current path reads back a staging texture, converts BGRA/NV12 with SIMD, and uploads decoded frames through GPUI. Bounded queues limit lag. The viewer retains the latest decoded frame, and the host uses reliable recovery streams for keyframes after loss. Actual frame rate and capture-to-display latency depend on the GPU, display, driver and network. The 60 fps setting is a target.

WASAPI captures the default audio output. Opus packets use 48 kHz stereo at 10 ms per packet. A small playout buffer handles reordering and isolated loss. Capture and keyboard injection are scoped to the signed-in desktop. Locking Windows or switching to the UAC secure desktop ends the session. Reconnect after returning to the normal desktop. To interact with an elevated app on the normal desktop, start the host at the matching integrity level before connecting.

## Verify

`cargo test --locked` covers wire fixtures, XOR recovery, access-code rotation and limits, pinned QUIC over in-memory datagrams, a Media Foundation H.264 round trip, recent-device persistence, and the cloud API lifecycle against a local HTTP fixture. Run `cargo test --locked windows_dual_stack_udp -- --ignored` for the native socket check and `cargo test --locked desktop_capture_encodes_primary_display -- --ignored` for the display capture check. On machines attached to a display, verify Windows-to-Windows and Windows-to-macOS connections in both directions. Check a moving desktop at both frame-rate settings, keyboard and mouse, an IME text commit, audio, a live quality change, and disconnection on lock. For performance measurements, record delivered fps, capture-to-display latency and encoder mode on the target hardware.
