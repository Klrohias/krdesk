import SwiftUI

struct MainView: View {
    let host: HostController
    let client: ClientController
    let cloud: CloudModel
    let cloudConnections: CloudConnections
    @State private var destination: Destination? = .assistance
    @State private var focusConnectionCode = false
    @State private var showingAccount = false
    @Environment(\.openWindow) private var openWindow

    private enum Destination: String, CaseIterable, Identifiable {
        case assistance = "远程协助"
        case devices = "设备列表"
        case settings = "设置"

        var id: Self { self }
        var icon: String {
            switch self {
            case .assistance: "display.2"
            case .devices: "laptopcomputer"
            case .settings: "gearshape"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $destination) {
                ForEach(Destination.allCases) { item in
                    Label(item.rawValue, systemImage: item.icon).tag(item)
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
        } detail: {
            ScrollView {
                Group {
                    switch destination ?? .assistance {
                    case .assistance:
                        AssistanceView(host: host, client: client, focusConnectionCode: $focusConnectionCode) {
                            destination = .settings
                        }
                    case .devices:
                        RecentDevicesView(client: client, cloud: cloud, cloudConnections: cloudConnections) { target in
                            guard client.prepareConnection(to: target) else { return }
                            focusConnectionCode = true
                            destination = .assistance
                        }
                    case .settings:
                        SettingsView(host: host, client: client, cloud: cloud, cloudConnections: cloudConnections)
                    }
                }
                .frame(maxWidth: 980)
                .padding(32)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 860, minHeight: 580)
        .tint(DeskStyle.accent)
        .onChange(of: destination) { _, value in
            if value == .devices { cloud.refresh() }
        }
        .onChange(of: cloud.available) { _, available in
            if !available { showingAccount = false }
        }
        .task(id: destination) {
            guard destination == .devices else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                if !Task.isCancelled { cloud.refresh() }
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
}

enum DeskStyle {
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

struct DeskPageHeading: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 30, weight: .bold)).accessibilityAddTraits(.isHeader)
            Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
