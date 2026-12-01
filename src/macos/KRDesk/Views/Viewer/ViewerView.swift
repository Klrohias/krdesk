import SwiftUI

struct ViewerView: View {
    let client: ClientController
    @State private var showingStreamSettings = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                ViewerCanvas(client: client, configuration: client.configuration)
                if client.configuration == nil {
                    VStack(spacing: 10) {
                        if client.connecting || client.active != nil { ProgressView().controlSize(.small).tint(.white) }
                        Text(client.error.isEmpty ? client.status : client.error).foregroundStyle(.white)
                    }
                    .padding()
                    .allowsHitTesting(false)
                }
            }
            HStack {
                Text(client.status)
                Spacer()
                if let active = client.active {
                    Text(String(format: "%g Mbps · %d fps", Double(active.bitrate) / 1_000_000, active.fps))
                }
                if client.configuration != nil, !client.error.isEmpty { Text(client.error).foregroundStyle(.red) }
                Text(client.stats)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(8)
        }
        .frame(minWidth: 750, minHeight: 340)
        .toolbar {
            ToolbarItem {
                Button {
                    client.muted.toggle()
                } label: {
                    Label(client.muted ? "恢复远程声音" : "静音",
                          systemImage: client.muted ? "speaker.slash" : "speaker.wave.2")
                }
            }
            ToolbarItem {
                Button {
                    showingStreamSettings.toggle()
                } label: {
                    Label("远程画质", systemImage: "slider.horizontal.3")
                }
                .disabled(client.active == nil)
                .popover(isPresented: $showingStreamSettings, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 12) { StreamControls(client: client) }
                        .padding()
                        .frame(width: 300)
                }
            }
            ToolbarItem {
                Button("断开连接", systemImage: "xmark.circle", action: client.disconnect)
                    .disabled(client.active == nil && !client.connecting)
            }
        }
        .onDisappear(perform: client.disconnect)
    }
}
