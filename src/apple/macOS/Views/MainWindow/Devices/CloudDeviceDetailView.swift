import SwiftUI

struct CloudDeviceDetailView: View {
    let device: CloudDevice
    let cloud: CloudModel
    let connections: RemoteConnections
    let client: ClientController
    @Environment(\.openWindow) private var openWindow
    @State private var showingRename = false
    @State private var showingDelete = false
    @State private var showingPlaceholder = false
    @State private var newName = ""

    private var isConnectionTarget: Bool { connections.viewerDeviceID == device.id }
    private var isConnectingToDevice: Bool { isConnectionTarget && connections.connecting }
    private var isOnline: Bool { device.isOnline == true }

    private var connectionUnavailableReason: LocalizedStringKey? {
        if cloud.localDevice?.id == device.id { return "这是本机" }
        if !device.supportsHosting { return "暂不支持作为被控端" }
        if cloud.signaling == nil { return "当前云平台地址不支持云直连" }
        if isOnline, !device.canConnect { return "对方未允许同账号设备连接" }
        if !device.canConnect { return "设备暂不可连接" }
        if connections.connecting || client.connecting || client.canShowViewer { return "已有远程连接正在使用" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            desktopCard
                .disabled(!isOnline && !isConnectingToDevice)
                .grayscale(isOnline ? 0 : 1)
                .opacity(isOnline ? 1 : 0.58)
            if let error = cloud.error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            if isConnectionTarget, let error = connections.viewerError {
                Text(error).font(.callout).foregroundStyle(.red)
            }
        }
        .toolbar {
            DetailTitleToolbar(title: device.name, online: isOnline) { deviceMenu }
        }
        .sheet(isPresented: $showingRename) { renameSheet }
        .alert("删除设备？", isPresented: $showingDelete) {
            Button("取消", role: .cancel) {}
            Button("删除设备", role: .destructive) { cloud.delete(device) }
        } message: {
            Text("“\(device.name)”将从当前帐号的设备列表中移除。")
        }
    }

    private var deviceMenu: some View {
        Menu {
            Button("刷新", systemImage: "arrow.clockwise", action: cloud.refresh)
                .disabled(cloud.loading)
            Button("重命名", systemImage: "pencil") {
                newName = device.name
                showingRename = true
            }
            .disabled(cloud.isMutating)
            Divider()
            Button("删除设备", systemImage: "trash", role: .destructive) { showingDelete = true }
                .disabled(cloud.isMutating)
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("设备操作")
    }

    private var desktopCard: some View {
        let shape = RoundedRectangle(cornerRadius: 17)

        return HStack(spacing: 0) {
            desktopPreview
            remoteTools
                .disabled(!isOnline)
                .frame(width: 208)
                .frame(maxHeight: .infinity, alignment: .top)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(.quaternary)
                        .frame(width: 1)
                        .allowsHitTesting(false)
                }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(.quaternary, lineWidth: 1).allowsHitTesting(false)
        }
    }

    private var desktopPreview: some View {
        let unavailableReason = connectionUnavailableReason

        return Button {
            connections.connect(device) { openWindow(id: AppWindow.viewer) }
        } label: {
            Color.clear
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottomTrailing) {
                    if !isConnectingToDevice {
                        HStack(spacing: 6) {
                            Text("进入桌面")
                            Image(systemName: "arrow.right").accessibilityHidden(true)
                        }
                        .font(.headline)
                        .foregroundStyle(.white.opacity(unavailableReason == nil ? 1 : 0.55))
                        .padding(16)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(unavailableReason != nil)
        .help(Text(unavailableReason ?? "进入桌面"))
        .accessibilityLabel("进入桌面")
        .accessibilityHint(Text(unavailableReason ?? "连接到此设备"))
        .accessibilityHidden(isConnectingToDevice)
        .background {
            // Keep the artwork outside the button's disabled-state appearance.
            Color.clear
                .overlay { Image("DeviceWallpaper").resizable().scaledToFill() }
                .clipped()
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 84)
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .topLeading) {
            Text("示例壁纸")
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.black.opacity(0.55), in: .capsule)
                .padding(12)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomTrailing) {
            if isConnectingToDevice {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text("正在建立连接…").foregroundStyle(.white)
                    Button("取消", action: connections.cancelOutgoing).buttonStyle(.bordered)
                }
                .padding(12)
                .environment(\.colorScheme, .dark)
            }
        }
    }

    private var remoteTools: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label {
                Text("远程工具").accessibilityAddTraits(.isHeader)
            } icon: {
                Image(systemName: "square.grid.2x2")
                    .foregroundStyle(DeskStyle.accent)
            }
            .font(.headline)

            VStack(spacing: 0) {
                toolRow("文件传输", icon: "folder") {
                    connections.connect(device, service: .files) { openWindow(id: AppWindow.viewer) }
                }
                .disabled(connectionUnavailableReason != nil)
                Divider()
                toolRow("端口映射", icon: "arrow.left.arrow.right")
                Divider()
                toolRow("终端", icon: "terminal")
                Divider()
                toolRow("关机", icon: "power")
                Divider()
                toolRow("重启", icon: "arrow.clockwise")
            }
        }
        .padding(16)
        .alert("施工中", isPresented: $showingPlaceholder) {
            Button("好", role: .cancel) {}
        }
    }

    private func toolRow(_ title: LocalizedStringKey, icon: String, action: (() -> Void)? = nil) -> some View {
        Button(action: action ?? { showingPlaceholder = true }) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .foregroundStyle(DeskStyle.accent)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(title)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var renameSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("重命名设备").font(.title2.bold())
            TextField("设备名称", text: $newName)
                .onSubmit(saveName)
            HStack {
                Spacer()
                Button("取消") { showingRename = false }.keyboardShortcut(.cancelAction)
                Button("保存", action: saveName).keyboardShortcut(.defaultAction)
                    .disabled(!canSaveName)
            }
        }
        .padding(24)
        .frame(width: 360)
    }

    private var canSaveName: Bool {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name.unicodeScalars.count <= 80 &&
            !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) && !cloud.isMutating
    }

    private func saveName() {
        guard canSaveName else { return }
        cloud.rename(device, to: newName)
        showingRename = false
    }
}
