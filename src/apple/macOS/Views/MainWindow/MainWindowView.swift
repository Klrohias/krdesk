import SwiftUI

struct MainWindowView: View {
    let host: HostController
    let client: ClientController
    let cloud: CloudModel
    let connections: RemoteConnections
    @State private var destination: Destination? = .assistance
    @State private var devicesExpanded = true
    @State private var showingAccount = false
    @Environment(\.openWindow) private var openWindow

    private enum Destination: Hashable {
        case device(UUID)
        case assistance
        case settings
    }

    private var selectedDevice: CloudDevice? {
        guard case let .device(id)? = destination, cloud.available, cloud.session != nil else { return nil }
        return cloud.devices.first { $0.id == id }
    }

    private var pageTitle: String {
        if let device = selectedDevice { return device.name }
        return destination == .settings ? String(localized: "设置") : String(localized: "远程协助")
    }

    private var shouldRefreshDevices: Bool {
        cloud.available && cloud.session != nil && (devicesExpanded || selectedDevice != nil)
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            ScrollViewReader { scroll in
                ScrollView {
                    Group {
                        if let device = selectedDevice {
                            CloudDeviceDetailView(device: device, cloud: cloud, connections: connections, client: client)
                        } else if destination == .settings {
                            SettingsView(host: host, client: client, cloud: cloud, connections: connections)
                        } else {
                            AssistanceView(host: host, client: client, cloud: cloud, connections: connections,
                                           openSettings: { destination = .settings }) {
                                scroll.scrollTo(AssistanceView.connectionFormID, anchor: .top)
                            }
                        }
                    }
                    .frame(maxWidth: 980)
                    .padding(DeskStyle.pageInset)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
            }
            .id(destination ?? .assistance)
            .navigationTitle(pageTitle)
            .toolbar {
                if selectedDevice == nil {
                    DetailTitleToolbar(title: pageTitle) { EmptyView() }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 860, minHeight: 580)
        .tint(DeskStyle.accent)
        .onChange(of: selectedDevice?.id) { _, id in
            if id == nil, case .device? = destination { destination = .assistance }
        }
        .onChange(of: cloud.available) { _, available in
            if !available { showingAccount = false }
        }
        .task(id: shouldRefreshDevices) {
            guard shouldRefreshDevices else { return }
            while !Task.isCancelled {
                cloud.refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .sheet(isPresented: $showingAccount) {
            CloudAccountView(cloud: cloud)
        }
        .sheet(isPresented: Binding(get: { client.deviceConfirmation != nil }, set: { presented in
            if !presented { client.cancelDeviceConfirmation() }
        })) {
            if let device = client.deviceConfirmation {
                DeviceTrustView(device: device, cancel: client.cancelDeviceConfirmation) {
                    if client.confirmDevice() { openWindow(id: AppWindow.viewer) }
                }
            }
        }
    }

    private var sidebar: some View {
        List(selection: $destination) {
            if cloud.available {
                Section(isExpanded: $devicesExpanded) {
                    if cloud.session == nil {
                        Text("登录后查看设备").foregroundStyle(.secondary)
                    } else if cloud.devices.isEmpty {
                        if cloud.loading && !cloud.hasDeviceList {
                            ProgressView("正在读取设备…").controlSize(.small)
                        } else if cloud.error != nil {
                            Button("重试读取设备", systemImage: "arrow.clockwise", action: cloud.refresh)
                                .buttonStyle(.plain)
                        } else {
                            Text("暂无设备").foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(cloud.devices) { device in
                            deviceRow(device)
                                .tag(Destination.device(device.id))
                        }
                    }
                } header: {
                    Text("我的设备")
                }
            }

            Section {
                Label("远程协助", systemImage: "display.2").tag(Destination.assistance)
                Label("设置", systemImage: "gearshape").tag(Destination.settings)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if cloud.available {
                VStack(spacing: 0) {
                    Divider()
                    Button { showingAccount = true } label: {
                        Label(cloud.session?.account.username ?? "登录", systemImage: "person.crop.circle")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(8)
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 165, ideal: 190, max: 235)
    }

    private func deviceRow(_ device: CloudDevice) -> some View {
        let status: LocalizedStringKey = switch device.isOnline {
        case true?: "在线"
        case false?: "离线"
        case nil: "待确认"
        }
        let statusColor: Color = if destination == .device(device.id) {
            .primary
        } else {
            device.isOnline == true ? DeskStyle.accent : .secondary
        }
        return HStack(spacing: 6) {
            Label(device.name, systemImage: device.icon)
                .lineLimit(1)
            Spacer(minLength: 0)
            Text(status)
                .foregroundStyle(statusColor)
                .font(.caption)
                .fixedSize()
        }
        .help(device.name)
    }
}

private extension CloudDevice {
    var icon: String {
        switch platform {
        case "macos": "laptopcomputer"
        case "android", "ios": "smartphone"
        case "ipados": "ipad"
        case "web": "globe"
        default: "display"
        }
    }
}
