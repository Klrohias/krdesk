import AVFAudio
import SwiftUI

@main
struct KRDeskApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var client = ClientController()

    var body: some Scene {
        WindowGroup {
            ConnectionsView(client: client)
                .task {
                    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .inactive { client.input(.init(.releaseAll)) }
                    if phase == .background { client.disconnect() }
                }
        }
    }
}
