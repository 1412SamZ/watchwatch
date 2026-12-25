import SwiftUI

@main
struct WatchWatchWatchApp: App {
    @StateObject private var store = WatchSessionReceiver()

    var body: some Scene {
        WindowGroup {
            OfficeMainView(store: store)
                .preferredColorScheme(.dark)
        }
    }
}
