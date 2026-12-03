import SwiftUI

struct MainView: View {
    let host: HostController
    let client: ClientController
    let cloud: CloudModel
    let cloudConnections: CloudConnections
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
                            CloudDeviceDetailView(device: device, cloud: cloud, connections: cloudConnections, client: client)
                        } else if destination == .settings {
                            SettingsView(host: host, client: client, cloud: cloud, cloudConnections: cloudConnections)
                        } else {
                            AssistanceView(host: host, client: client, openSettings: { destination = .settings }) {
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
                            Label(device.name, systemImage: device.icon)
                                .lineLimit(1)
                                .help(device.name)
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
}

enum DeskStyle {
    static let pageInset: CGFloat = 32

    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 0.51, green: 0.62, blue: 1, alpha: 1)
        }
        return NSColor(srgbRed: 0.20, green: 0.36, blue: 0.87, alpha: 1)
    })
}

struct DeskCard<Content: View>: View {
    let title: LocalizedStringKey
    let icon: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DeskStyle.accent)
                    .frame(width: 34, height: 34)
                    .background(DeskStyle.accent.opacity(0.11), in: .rect(cornerRadius: 9))
                    .accessibilityHidden(true)
                Text(title).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
            }
            content
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 17))
        .overlay {
            RoundedRectangle(cornerRadius: 17).strokeBorder(.quaternary, lineWidth: 1)
        }
    }
}

struct DetailTitleToolbar<Actions: View>: ToolbarContent {
    let title: String
    @ViewBuilder let actions: Actions

    var body: some ToolbarContent {
        let item = ToolbarItem(placement: .navigation) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .frame(maxWidth: 280, alignment: .leading)
                    .help(title)
                    .accessibilityAddTraits(.isHeader)
                actions
            }
            .fixedSize(horizontal: true, vertical: false)
            // The navigation toolbar slot already provides a small leading inset.
            .padding(.leading, DeskStyle.pageInset - 4)
        }
        if #available(macOS 26.0, *) {
            item.sharedBackgroundVisibility(.hidden)
        } else {
            item
        }
    }
}
