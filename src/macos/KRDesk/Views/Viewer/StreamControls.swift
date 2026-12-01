import SwiftUI

struct StreamControls: View {
    @Bindable var client: ClientController

    var body: some View {
        Picker("码率", selection: $client.tier) {
            ForEach(ClientController.Bitrate.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        if client.tier == .custom {
            TextField("自定义码率（Mbps）", text: $client.customMbps)
                .textFieldStyle(.roundedBorder)
        }
        Picker("帧率", selection: $client.fps) {
            Text("30 fps").tag(UInt16(30))
            Text("60 fps").tag(UInt16(60))
        }
        if client.active != nil {
            Button(client.changing ? "正在应用…" : "应用到当前会话", action: client.apply)
                .disabled(client.changing)
        }
    }
}
