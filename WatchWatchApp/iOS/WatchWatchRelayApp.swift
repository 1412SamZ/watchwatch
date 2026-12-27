import SwiftUI
import UIKit

@MainActor
final class RelayAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Ensure WCSession delegate is registered at the earliest launch point so
        // Watch reverse-wake `sendMessage` calls succeed when iOS wakes the app in background.
        _ = RelayService.shared
        return true
    }
}

@main
struct WatchWatchRelayApp: App {
    @UIApplicationDelegateAdaptor(RelayAppDelegate.self) private var appDelegate
    @ObservedObject private var relay = RelayService.shared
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
