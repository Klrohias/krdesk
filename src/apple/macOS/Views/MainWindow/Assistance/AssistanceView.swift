import SwiftUI

struct AssistanceView: View {
    static let connectionFormID = "direct-connection-form"

    let host: HostController
    let client: ClientController
    let cloud: CloudModel
    let connections: RemoteConnections
    let openSettings: () -> Void
    let revealConnectionForm: () -> Void
    @State private var focusAddress = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("允许他人连接这台 Mac，或发起到另一台设备的远程连接。")
                .font(.callout)
                .foregroundStyle(.secondary)

            IncomingAssistanceCard(host: host, cloud: cloud, connections: connections, openSettings: openSettings)

            ConnectView(client: client, cloud: cloud, connections: connections, focusAddress: $focusAddress)
                .id(Self.connectionFormID)

            RecentDevicesView(client: client) { target in
                guard !connections.connecting, client.prepareConnection(to: target) else { return }
                revealConnectionForm()
                focusAddress = true
            }
        }
    }
}
