# krdesk

krdesk is a direct-connect remote desktop app for macOS and Windows, with a viewer for Android. It carries video, Opus system audio, and keyboard and mouse input over QUIC. macOS supports H.264 and HEVC. Windows uses hardware H.264.

## Run the Windows app

The WPF app supports Windows 10 22H2 and Windows 11 x64. Build the self-contained ZIP with `pwsh -File src/windows/publish.ps1`, extract `dist/krdesk-windows-x64.zip`, and run `krdesk.exe`. See the Windows instructions for setup, hardware requirements and verification. [Windows documentation](src/windows/README.md)

## Run the macOS app

1. Open `src/macos/KRDesk.xcodeproj` in Xcode 16 or later and run the **krdesk** scheme to develop locally. Run `src/macos/Scripts/build-release.sh` to build the universal ZIP. Builds need Xcode and CMake. The first build downloads the checksum-pinned Opus source archive.
2. Extract `dist/krdesk-macos.zip` and place `krdesk.app` in Applications. If a different KRDesk is already there, use `~/Applications` to keep both copies. The app is ad-hoc signed. If macOS requires confirmation on first launch, use **System Settings → Privacy & Security → Open Anyway**. [Apple's instructions](https://support.apple.com/en-us/102445)
3. On the host, open **设置** and grant screen recording and accessibility permissions. If macOS requests an app restart, quit and open krdesk again. Go to **远程协助 → 开启接入** to start listening. **登录时启动** registers the app for the current user. The menu bar icon is available after closing the window.
4. On the viewer, open **远程协助** and enter the host address, UDP port (default **47321**), and access code. On first connection, compare the fingerprint in the prompt with **查看本机设备指纹** on the host and choose **信任并连接**. krdesk remembers the verified fingerprint for that address and port. If the host identity changes, verify the replacement with the host before using **忘记设备** and connecting again. Set bitrate and frame rate in **设置 → 远程画质** or apply changes from the viewer toolbar during a connection.

The host must be reachable over UDP from the viewer. Use a logged-in, unlocked Mac. The current host implementation captures the main display.

Run one krdesk instance at a time. The Xcode and Applications copies share an instance lock for the current macOS user. Quit krdesk from the menu bar before switching copies.

If **远程协助** shows **等待 macOS 授权** while both System Settings switches are on, use **设置 → 在访达中显示此副本** to identify the app to authorize. In **Screen & System Audio Recording** and **Accessibility**, remove the stale krdesk entry and add that exact `.app`. Quit krdesk from its menu bar icon and reopen the same copy. Ad-hoc signatures are tied to the build, so switching between Xcode builds and release ZIPs can require fresh approval. [Apple's code signing documentation](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/)

Control message schemas live in [`src/protocol`](src/protocol/README.md). Update the viewer and host together when switching from the earlier JSON control encoding.

## Xcode project

- `src/macos/KRDesk` contains the app target, with SwiftUI scenes in `App`, views in `Views`, and the host, viewer, media and transport code in their own folders.
- `src/macos/KRDeskCore` contains the wire protocol and access-code logic. `src/macos/KRDeskCoreTests` contains the protocol tests. The Xcode project links this local Swift package. Both builds generate the Swift Protobuf bindings from the shared schema automatically.
- `src/macos/Configuration` contains the app build settings, Info.plist and Opus module declaration. `src/macos/Scripts` contains the release and dependency setup scripts. `src/macos/Checks` contains the standalone smoke checks.

## Verify

- Use **Product → Test** in the **krdesk** scheme or run `swift test --package-path src/macos` to test protocol framing, code rotation, limits and synthetic 120 fps / 50 Mbps packetization.
- `src/macos/Checks/run.sh transport` tests the production transport on localhost. Pass `--load` to include real-time 120 fps / 50 Mbps transport load. It binds only to loopback.
- `src/macos/Checks/run.sh media` checks VideoToolbox video and Opus audio with generated samples.
- On two Macs, check IPv4/IPv6, correct and incorrect codes across all three modes, fingerprint mismatch, spoken audio and moving video, click/drag/keyboard, and live bitrate and frame-rate changes. Close the host's settings window during a session and verify the menu bar can disconnect it. With a physical host, check login item approval, login relaunch, screen lock, sleep, permission revocation, and reconnect after unlocking. Repeat on macOS 14 and an Intel Mac.

## Android viewer

Open `src/android` in Android Studio with JDK 17+ and Android SDK 36 installed. Run `./gradlew :app:assembleDebug :app:testDebugUnitTest` from that directory. The APK is written to `app/build/outputs/apk/debug/app-debug.apk` and runs on Android 14 or later.

The Kotlin and Miuix Compose app acts as the viewer. Connect to an enabled macOS host using its address, UDP port and access code. Compare the SHA-256 fingerprint on first connection.

- **设备列表** shows devices after a successful connection, with the most recently connected at the top. Tap a device to fill its address and port in **远程协助**. Deleting it also removes its trusted fingerprint.
- **远程协助** contains the connection form and stream quality settings. **我的** is reserved for future use.

Tap the floating button in the full-screen viewer to open the side menu. Drag the button to reposition it or move it to the opposite edge. The menu holds input mode, keyboard, stream quality, audio and disconnect controls.

- **触控** maps taps and drags to the desktop under your finger. Long-press for a right click.
- **鼠标** uses the screen as a trackpad. Slide to move the cursor, tap to click, and hold before sliding to drag.
- Both modes support double tap, two-finger scrolling and two-finger tap for right click. A physical mouse and keyboard also work in the viewer. In mouse mode, pinch to zoom the local view up to 4×. Use the side menu to reset the view.
- **键盘** in the side menu opens a docked input bar. **输入法** shows Android’s system IME and sends committed text to a host that supports `text-input`. **键盘** shows the built-in HID keyboard with modifier, function and navigation keys.

The wire protocol and fixtures live in [docs/protocol](docs/protocol/krdesk-1.md).
