# krdesk for Windows

The Rust and GPUI app provides direct remote assistance. It can host a session or connect to a `krdesk/1` host. The Windows target is x64 with MSVC. It needs a D3D11-capable graphics driver, Windows Media Foundation and an interactive desktop. The target systems are Windows 10 22H2 and Windows 11. On Windows N editions, install the Media Feature Pack to use H.264.

## Build

Install stable Rust for `x86_64-pc-windows-msvc`, Visual Studio Build Tools with **Desktop development with C++**, a Windows SDK, and CMake. Run these commands from an x64 Developer PowerShell with CMake available on `PATH`.

```powershell
cd src/windows
cargo run --release --locked
cargo test --locked
```

To package the release from the repository root, run `pwsh -File src/windows/publish.ps1`. Extract `krdesk.exe` from `dist/krdesk-windows-rust-x64.zip` and run it. Cargo generates the control messages from `src/protocol/control.proto` and statically builds libopus. The Microsoft Visual C++ x64 Redistributable may be needed on another computer.

## Connect

1. On the host, sign in and unlock the Windows desktop. Use **设置 → 远程设置** to configure the UDP port and access-code mode. Turn on **允许远程连接** at the top of **远程协助**. Allow inbound traffic for the selected UDP port on the intended network. The default is **47321**.
2. On the viewer, enter the host IP address or hostname, append the UDP port if it differs from 47321, and enter the access code when prompted. On first use, compare the full fingerprint with **本机设备指纹** on the host. The viewer remembers the confirmed fingerprint per endpoint. If the device key changes, verify the replacement with the host before using **忘记设备** and reconnecting.
3. Click the video to focus remote keyboard input. Use **发送文字** for local IME entry when negotiated. The viewer can send pointer movement, clicks, dragging, scrolling and HID key events, mute the remote audio, switch to fullscreen, and change between 30 and 60 fps and 0.5–50 Mbps while connected.

The address field also accepts a pasted endpoint such as `workstation:47321` or `[2001:db8::10]:47321`. During a session, open the **⋯** menu for stream quality, fullscreen and connection information. In fullscreen, the menu button floats over the desktop. Use **返回远程会话** in the sidebar to resume an active session from any page.

The host accepts one viewer at a time. The eight-digit temporary access code rotates after acceptance. The fixed code is saved in Windows Credential Manager. Closing the main window while hosting hides it in the notification area. The tray menu can reopen the window, stop accepting connections, disconnect the current viewer, or quit. **登录时启动** registers the current executable for the signed-in user. Use **查看本机设备指纹** in the incoming card to expand the fingerprint and copy it.

## Windows service mode

**普通模式** runs the host in the signed-in user's app. **服务模式** runs it in the `KRDeskHost` Windows service, which starts a worker in the active physical console session when access is enabled. The service remembers whether access is enabled across reboots and keeps accepting connections when the app is closed. It is designed for the console sign-in screen, lock screen and UAC secure desktop. The current implementation targets the physical console and its primary display. Windows policies requiring Ctrl+Alt+Del still need the local secure attention sequence. Service-mode sessions carry video and input. Normal mode also carries system audio.

1. Choose **普通模式** or **服务模式** under **远程协助 → 允许远程连接** or **设置 → 远程设置**. On the first switch to service mode, approve the Windows administrator prompt. Both modes use the settings under **远程设置**, including the UDP port and temporary or fixed access-code policy. The service inherits the app's device key and stores only a salted verifier for a fixed access code in its protected directory.
2. Use the same **允许远程连接** switch and **断开当前会话** button in either mode. The Windows account that initiated installation can control the service through its local management channel without another administrator prompt. Switching modes moves the listener if access is already enabled. The viewer reconnects after the switch, and the newly started listener issues a fresh temporary access code when applicable.
3. **更新服务程序** installs the currently running krdesk executable as the service binary. **卸载服务** removes the SCM entry and saved service configuration. Both actions require Windows administrator confirmation. Upgrading from a service version with a separate device key adopts the current app's fingerprint. Viewers with the old service fingerprint should verify the new one before connecting again.

When access is enabled, the service manages an inbound Windows Firewall rule for the selected UDP port and `%ProgramFiles%\KRDeskHost\krdesk.exe`. The rule applies to the Windows network profiles, including Public. Closing access, stopping the service or uninstalling removes the service's rule. Windows policy errors appear in the host card. The local listener test also checks raw UDP on a loopback-only ephemeral port when QUIC fails, so the UI can distinguish a general loopback failure from a failure reaching the configured QUIC listener.

Windows recreates capture on desktop switches and starts a new video generation. Current Windows viewers suspend capture display and input during the transition. A desktop unavailable for more than 20 seconds ends the session. UAC prompts and sign-in still use the normal Windows UI and Windows account credentials.

**远程协助 → 最近连接** keeps the latest 30 successfully authenticated connections. Choose **连接** to fill in a direct device's endpoint and enter its current access code, or **查看设备** to reopen a cloud device's detail page. **移除** deletes an entry from history. Cloud history is shown for the matching signed-in account and API URL. The history, device key and confirmed fingerprints persist under `%LOCALAPPDATA%\com.klrotech.krdesk\rust`.

## Cloud platform

For assistance with another account, sign in on both devices to the same HTTPS cloud platform. On the host, select **IP + ID** or **仅 ID** before turning on incoming access, then share the nine-digit device ID and the access code. On the viewer, enter the ID under **发起远程连接** and supply the code when prompted. **仅 ID** keeps the configured inbound IP port closed. An existing Windows service must be updated before using either ID mode.

Open **设置 → 高级设置**, save the service URL, then enable **云平台**. Select **登录** at the bottom of the sidebar. Signing in registers the Windows installation under the account and preserves its existing device name. Expand **我的设备** and select a device to see its platform and cloud access status. The title bar's **⋯** menu includes refresh, rename, copy ID and removal. Select **进入桌面** on the device card to connect. Cached names for the active account remain available during a cloud outage, with current presence marked unknown until it is confirmed again.

To accept same-account connections, turn on **允许同账号设备控制本机** on the local device page or in **高级设置**, then start host access in **远程协助**. This works in normal and service modes. The Windows service keeps the opted-in cloud session in its administrator- and SYSTEM-only configuration so it can host while the app is closed. Use **更新服务程序** for an existing installation that predates cloud hosting. Signing out unregisters the installation and revokes its cloud session. Turning off cloud features withdraws cloud access and retains the saved login in Windows Credential Manager.

Windows, macOS and Android viewers use an authenticated invitation and STUN/UDP hole punching to establish a direct QUIC session. Deploy a cloud server version that accepts Windows host presence and advertise a reachable UDP STUN server for cross-network use. Older macOS and Android versions show the connection action only on Macs. Networks that block direct UDP paths return a timeout. [P2P protocol](../../docs/protocol/p2p.md)

## Media and desktop support

DXGI Desktop Duplication captures the primary display. Media Foundation tries an H.264 hardware encoder first, then uses the Windows software encoder if hardware initialization fails or stalls before a keyframe. The current path reads back a staging texture, converts BGRA/NV12 with SIMD, and uploads decoded frames through GPUI. Bounded queues limit lag. The viewer retains the latest decoded frame, and the host uses reliable recovery streams for keyframes after loss. Actual frame rate and capture-to-display latency depend on the GPU, display, driver and network. The 60 fps setting is a target.

WASAPI captures the default audio output in normal mode. Opus packets use 48 kHz stereo at 10 ms per packet. A small playout buffer handles reordering and isolated loss. In normal mode, locking Windows or switching to the UAC secure desktop ends the session. In service mode, DXGI is attempted first on secure desktops. GDI provides a fallback capped at 20 fps when the secure desktop cannot be duplicated.

## Verify

`cargo test --locked` covers wire fixtures, XOR recovery, access-code rotation and limits, pinned QUIC over in-memory datagrams, a Media Foundation H.264 round trip, recent-device persistence, and the cloud API lifecycle against a local HTTP fixture. Run `cargo test --locked windows_dual_stack_udp -- --ignored` for the native socket check and `cargo test --locked desktop_capture_encodes_primary_display -- --ignored` for the display capture check. On machines attached to a display, verify Windows-to-Windows and Windows-to-macOS connections in both directions. Check a moving desktop at both frame-rate settings, keyboard and mouse, an IME text commit, audio, a live quality change, and disconnection on lock. For performance measurements, record delivered fps, capture-to-display latency and encoder mode on the target hardware.

On an admin-controlled Windows test machine, verify install, restart, reconnect before sign-in, lock/unlock during an established session, a UAC prompt with secure desktop enabled, and returning to the ordinary desktop. Verify stopping the service terminates the console worker and makes the UDP port available for normal mode. Test these flows from a second machine. Service supervisor errors are recorded in `%ProgramFiles%\KRDeskHost\service-error.txt` for local administrators.
