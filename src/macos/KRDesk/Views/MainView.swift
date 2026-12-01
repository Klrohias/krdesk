import SwiftUI

struct MainView: View {
    let host: HostController
    let client: ClientController
    @State private var destination = Destination.assistance
    @Environment(\.openWindow) private var openWindow

    private enum Destination: String, CaseIterable, Identifiable {
        case assistance = "远程协助"
        case settings = "设置"

        var id: Self { self }
        var icon: String { self == .assistance ? "display.2" : "gearshape" }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            ScrollView {
                Group {
                    switch destination {
                    case .assistance:
                        AssistanceView(host: host, client: client) { destination = .settings }
                    case .settings:
                        SettingsView(host: host, client: client)
                    }
                }
                .frame(maxWidth: 980)
                .padding(32)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 860, minHeight: 580)
        .tint(DeskStyle.accent)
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
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Image(systemName: "display")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(DeskStyle.accent.gradient, in: .rect(cornerRadius: 11))
                    .accessibilityHidden(true)
                Text("krdesk").font(.system(size: 22, weight: .bold))
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 32)

            ForEach(Destination.allCases) { item in
                Button {
                    destination = item
                } label: {
                    HStack(spacing: 11) {
                        Image(systemName: item.icon)
                            .font(.system(size: 16))
                            .frame(width: 22)
                            .accessibilityHidden(true)
                        Text(item.rawValue)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 14, weight: destination == item ? .semibold : .medium))
                    .foregroundStyle(destination == item ? DeskStyle.accent : Color.primary)
                    .padding(.horizontal, 11)
                    .frame(height: 42)
                    .background(destination == item ? DeskStyle.accent.opacity(0.13) : .clear,
                                in: .rect(cornerRadius: 10))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(destination == item ? .isSelected : [])
                .padding(.bottom, 4)
            }
            Spacer()
        }
        .padding(.horizontal, 15)
        .padding(.top, 27)
        .frame(width: 178)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial)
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
