import SwiftUI

@main
struct WatchWatchRelayApp: App {
    @StateObject private var relay = RelayService()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RelayStatusView(relay: relay)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    _ = relay.handlePairingURL(url)
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        relay.handleAppDidBecomeActive()
                    case .background:
                        relay.handleAppDidEnterBackground()
                    default:
                        break
                    }
                }
        }
    }
}
