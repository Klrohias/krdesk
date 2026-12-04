# krdesk

krdesk is a direct-connect remote desktop app for macOS and Windows, with viewers for iPhone, iPad and Android. It carries video, Opus system audio, and keyboard and mouse input over QUIC. macOS supports H.264 and HEVC. Windows uses Media Foundation H.264.

Current builds use the application identity `com.klrotech.krdesk` and start with fresh settings, device trust, and host credentials. Android installs this build as a separate app. On macOS, grant permissions and enable the login item again as needed. A host using a new device key presents a new fingerprint that viewers must verify before reconnecting.

## Run the Windows app

The Rust and GPUI app supports direct hosting and viewing on Windows x64. Build the ZIP with `pwsh -File src/windows/publish.ps1`, extract `dist/krdesk-windows-rust-x64.zip`, and run `krdesk.exe`. See the Windows instructions for setup, system requirements and verification. [Windows documentation](src/windows/README.md)

The Windows sidebar offers **远程协助**, **设备列表**, and **设置**. Configure the cloud service under **设置 → 高级设置**. After signing in from the sidebar, view and rename the account's registered devices in **设备列表**. The Windows notification area can manage an incoming session while the main window is hidden.

## Run the macOS app

1. Open `src/apple/KRDesk.xcodeproj` in Xcode 16 or later and run the **krdesk** scheme to develop locally. Run `src/apple/Scripts/build-release.sh` to build the universal ZIP. Builds need Xcode and CMake. The first build downloads the checksum-pinned Opus source archive.
2. Extract `dist/krdesk-macos.zip` and place `krdesk.app` in Applications. If a different KRDesk is already there, use `~/Applications` to keep both copies. The app is ad-hoc signed. If macOS requires confirmation on first launch, use **System Settings → Privacy & Security → Open Anyway**. [Apple's instructions](https://support.apple.com/en-us/102445)
3. On the host, open **设置** and grant screen recording and accessibility permissions. If macOS requests an app restart, quit and open krdesk again. Turn on **允许远程协助** to share the Mac via IP, device ID, or both. Without a cloud sign-in, remote assistance uses IP. **登录时启动** registers the app for the current user. Hosting continues in the background after the last window closes. Open krdesk again from its menu bar icon, Finder, or Spotlight to bring back the app window and Dock icon.
4. On the viewer, open **远程协助** and enter the host address, UDP port (default **47321**), and access code. On first connection, compare the fingerprint in the prompt with **查看本机设备指纹** on the host and choose **信任并连接**. krdesk remembers the verified fingerprint for that address and port. If the host identity changes, verify the replacement with the host before using **忘记设备** and connecting again. Set bitrate and frame rate in **设置 → 远程画质** or apply changes from the viewer toolbar during a connection.

The host must be reachable over UDP from the viewer. Use a logged-in, unlocked Mac. The current host implementation captures the main display.

Run one krdesk instance at a time. The Xcode and Applications copies share an instance lock for the current macOS user. Open its window and press Command-Q to quit krdesk before switching copies.

If **远程协助** shows **等待 macOS 授权** while both System Settings switches are on, use **设置 → 在访达中显示此副本** to identify the app to authorize. In **Screen & System Audio Recording** and **Accessibility**, remove the stale krdesk entry and add that exact `.app`. Press Command-Q and reopen the same copy. Ad-hoc signatures are tied to the build, so switching between Xcode builds and release ZIPs can require fresh approval. [Apple's code signing documentation](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/)

Control message schemas live in [`src/protocol`](src/protocol/README.md). Update the viewer and host together when switching from the earlier JSON control encoding.

## Run the iPhone or iPad viewer

Open `src/apple/KRDesk.xcodeproj`, select the **krdesk-ios** scheme, and run it on an iOS or iPadOS 17+ simulator or device. For a physical device, select your team under **Signing & Capabilities** for the iOS target. The two Apple targets use the bundle ID `com.klrotech.krdesk`.

Enter the host address, UDP port and access code. Allow local network access when prompted for a LAN connection and compare the device fingerprint with the host on first connection. Recent connections are available on the connection screen.

Tap or drag on the remote desktop to control it. Long-press or tap with two fingers to right-click, and drag with two fingers to scroll. The toolbar opens the system keyboard with a row of remote keys, mutes remote audio, applies stream quality changes, or disconnects. The app ends the session when it goes into the background.

## Xcode project

- `src/apple/macOS` contains the Mac app and host code. `src/apple/iOS` contains the iPhone and iPad viewer UI. Both targets compile the QUIC client, viewer session and media playback in `src/apple/KRDeskClient`.
- The Mac target groups scenes under `App` and window content under `Views/MainWindow` and `Views/ViewerWindow`. Both windows use components in `Views/Shared`. `Connections` owns local and P2P connection orchestration, `Cloud` owns the cloud account and signaling API, and `Host` owns capture, encoding, and host sessions.
- `src/apple/KRDeskCore` contains the wire protocol and access-code logic. `src/apple/KRDeskCoreTests` contains the protocol tests. The Xcode project links this local Swift package and generates Swift Protobuf bindings from the shared schema during the build.
- `src/apple/Configuration` contains app build settings and the Opus module declaration. `src/apple/Scripts` contains the release and dependency setup scripts. `src/apple/Checks` contains the standalone smoke checks.

## Verify

- Use **Product → Test** in the **krdesk** scheme or run `swift test --package-path src/apple` to test protocol framing, code rotation, limits and synthetic 120 fps / 50 Mbps packetization.
- `src/apple/Checks/run.sh transport` tests the production transport on localhost. Pass `--load` to include real-time 120 fps / 50 Mbps transport load. It binds only to loopback.
- `src/apple/Checks/run.sh media` checks VideoToolbox video and Opus audio with generated samples.
- On two Macs, check IPv4/IPv6, correct and incorrect codes across all three modes, fingerprint mismatch, spoken audio and moving video, click/drag/keyboard, and live bitrate and frame-rate changes. Close the host's settings window during a session and verify the menu bar can disconnect it. With a physical host, check login item approval, login relaunch, screen lock, sleep, permission revocation, and reconnect after unlocking. Repeat on macOS 14 and an Intel Mac.

## Android viewer

Open `src/android` in Android Studio with JDK 17+ and Android SDK 36 installed. Run `./gradlew :app:assembleDebug :app:testDebugUnitTest` from that directory. The APK is written to `app/build/outputs/apk/debug/app-debug.apk` and runs on Android 14 or later.

The Kotlin and Miuix Compose app acts as the viewer. Enter a remote address such as `192.168.1.20:47321` or, after signing in to the cloud platform, a shareable device ID. The viewer requests the access code in the remote session. Compare the SHA-256 fingerprint on the first direct IP connection.

- **设备列表** shows devices registered to the current cloud account. Tap the wallpaper to connect using same-account access, or tap the name to open the device details.
- **远程协助** contains the connection form, recently connected addresses, and stream quality settings. Tap a recent address to fill the form. Removing it also removes its trusted fingerprint and any remembered access code.
- Open **我的 → 设置** to configure the cloud platform. **我的** shows the sign-in entry or the signed-in account when cloud features are enabled and an API URL is configured.

Tap the floating button in the full-screen viewer to open the side menu. Drag the button to reposition it or move it to the opposite edge. The menu holds input mode, keyboard, stream quality, audio and disconnect controls.

- **触控** maps taps and drags to the desktop under your finger. Long-press for a right click.
- **鼠标** uses the screen as a trackpad. Slide to move the cursor, tap to click, and hold before sliding to drag.
- Both modes support double tap, two-finger scrolling and two-finger tap for right click. A physical mouse and keyboard also work in the viewer. In mouse mode, pinch to zoom the local view up to 4×. Use the side menu to reset the view.
- **键盘** in the side menu opens a docked input bar. **输入法** shows Android’s system IME and sends committed text to a host that supports `text-input`. **键盘** shows the built-in HID keyboard with modifier, function and navigation keys.

## File transfer

On the host Mac, choose a folder under **设置 → 远程设置 → 文件共享**. Enable remote assistance or same-account access for the connection path you want to use.

In the macOS or Android viewer, enter the host's address or device ID in **远程协助** and select **文件传输**. For a same-account device, select **文件传输** on its details page. You can browse the shared folder and upload or download files. On macOS, a desktop session that negotiated file sharing also offers **文件传输** in its viewer menu.

The wire protocol and fixtures live in [docs/protocol](docs/protocol/krdesk-1.md).

## Cloud platform demo

Run the [Go cloud demo](src/cloud-platform-demo/README.md) to create an account and manage device registrations in the browser. The [cloud platform protocol](docs/protocol/cloud-platform.md) documents the client-facing HTTP API.

On the host Mac, enable **允许同帐号设备连接** under **设置 → 远程设置**. This setting works independently of **允许远程协助**. On a signed-in Mac or Android viewer, choose the host from the account's device list and select **进入桌面**. For cross-network connections, deploy the cloud API behind HTTPS and advertise a reachable UDP STUN server. See the [P2P protocol](docs/protocol/p2p.md).
