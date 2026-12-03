import SwiftUI

struct RecentDevicesView: View {
    let client: ClientController
    let cloud: CloudModel
    let cloudConnections: CloudConnections
    let prepareConnection: (Target) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("设备列表")
                .font(.system(size: 30, weight: .bold))
                .accessibilityAddTraits(.isHeader)

            if cloud.available, cloud.session != nil {
                CloudDevicesView(cloud: cloud, connections: cloudConnections, client: client)
            }

            DeskCard(title: "最近连接", icon: "clock.arrow.circlepath") {
                if client.recentDevices.isEmpty {
                    Text("成功发起远程连接后，设备会显示在这里。")
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(client.recentDevices) { device in
                            if device.id != client.recentDevices.first?.id { Divider() }
                            deviceRow(device)
                        }
                    }
                }
            }
        }
    }

    private func deviceRow(_ device: RecentDevice) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "display")
                .foregroundStyle(.secondary)
                .frame(width: 26)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(device.target.address).font(.body.weight(.medium)).textSelection(.enabled)
                Text(device.connectedAt, format: .dateTime.month().day().hour().minute())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("连接", systemImage: "arrow.up.right") { prepareConnection(device.target) }
                .buttonStyle(.bordered)
                .accessibilityLabel("连接到 \(device.target.address)")
                .disabled(client.connecting || client.active != nil)
        }
        .padding(.vertical, 10)
    }
}
