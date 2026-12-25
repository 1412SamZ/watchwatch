import CoreGraphics
import Foundation
import WatchConnectivity
#if canImport(WatchWatchCore)
import WatchWatchCore
#endif

/// Zero-secret Watch display state receiver.
/// Uses ONLY WatchConnectivity cached context / userInfo — zero LAN keys, zero TLS, zero polling.
@MainActor
final class WatchSessionReceiver: NSObject, ObservableObject {
    @Published var summary: WatchSummary
    @Published var renderedFrame: CGImage?
    @Published var powerMode: RenderPowerMode = .v1Optimized {
        didSet {
            renderer?.resetMetrics()
            renderer?.invalidateCache()
            restartTickerIfNeeded()
            redrawNow()
        }
    }
    @Published var currentPage: Int = 0 {
        didSet { redrawNow() }
    }
    @Published var metrics: RenderMetrics = RenderMetrics()
    @Published var acceptedCount: Int = 0
    @Published var ignoredDuplicateCount: Int = 0
    @Published var visualChangeCount: Int = 0
    @Published var isSceneActive: Bool = true {
        didSet {
            restartTickerIfNeeded()
            if isSceneActive { redrawNow() }
        }
    }

    private var displayState = WatchDisplayState()
    private var renderer: PixelOfficeRenderer?
    private var tick: Int = 0
    private var animTimer: Timer?
    private var currentLayout: OfficeLayout = OfficeLayout.compute(viewportWidthPt: 187, viewportHeightPt: 223)

    private let cacheKey = "watchwatch.watch.last_summary"

    override init() {
        let initial: WatchSummary
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode(WatchSummary.self, from: data) {
            initial = cached
        } else {
            initial = WatchSummary.demoSnapshot()
        }
        self.summary = initial
        super.init()

        displayState.receive(initial)
        if let pack = PixtuoidSpritePack.loadFromBundle(.main) {
            self.renderer = PixelOfficeRenderer(pack: pack)
        }
        syncCounters()
        activateWatchConnectivity()
        redrawNow()
        restartTickerIfNeeded()
    }

    func updateViewport(widthPt: CGFloat, heightPt: CGFloat) {
        let newLayout = OfficeLayout.compute(
            viewportWidthPt: Int(widthPt.rounded()),
            viewportHeightPt: Int(heightPt.rounded())
        )
        guard newLayout != currentLayout else { return }
        currentLayout = newLayout
        let maxPage = max(0, pageCount - 1)
        if currentPage > maxPage { currentPage = maxPage }
        redrawNow()
    }

    var layout: OfficeLayout {
        currentLayout
    }

    var pageCount: Int {
        guard let renderer else { return 1 }
        return renderer.pageCount(for: summary, layout: currentLayout)
    }

    var isStale: Bool {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return (nowMs - summary.nowMs) > 300_000
    }

    var ageText: String {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return WatchDisplayState.formatAge(fromMs: summary.nowMs, nowMs: nowMs)
    }

    func agent(at point: CGPoint) -> AgentSnapshot? {
        guard let idx = currentLayout.agentIndex(
            at: point,
            pageIndex: currentPage,
            agentCount: summary.agents.count
        ) else {
            return nil
        }
        return summary.agents[idx]
    }

    func redrawNow() {
        guard let renderer else { return }
        renderedFrame = renderer.renderFrame(
            summary: summary,
            layout: currentLayout,
            pageIndex: currentPage,
            tick: tick,
            mode: powerMode,
            isStale: isStale,
            drawNameplates: false
        )
        metrics = renderer.metrics
    }

    private func restartTickerIfNeeded() {
        animTimer?.invalidate()
        animTimer = nil

        guard PixelOfficeRenderer.shouldAnimate(summary: summary, isSceneActive: isSceneActive, mode: powerMode) else {
            // Strictly 0 FPS when wrist-down, backgrounded, or all agents idle in v1!
            return
        }

        let interval = 1.0 / powerMode.activeTickHz
        animTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.tick &+= 1
                self.redrawNow()
            }
        }
    }

    private func activateWatchConnectivity() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    private func applyIncomingSummary(_ incoming: WatchSummary) {
        let beforeAccepted = displayState.acceptedCount
        let changed = displayState.receive(incoming)
        syncCounters()
        guard let latest = displayState.summary, displayState.acceptedCount > beforeAccepted else { return }
        summary = latest
        if let encoded = try? JSONEncoder().encode(latest) {
            UserDefaults.standard.set(encoded, forKey: cacheKey)
        }
        if changed {
            let maxPage = max(0, pageCount - 1)
            if currentPage > maxPage { currentPage = maxPage }
            restartTickerIfNeeded()
            redrawNow()
        }
    }

    private func syncCounters() {
        acceptedCount = displayState.acceptedCount
        ignoredDuplicateCount = displayState.ignoredDuplicateCount
        visualChangeCount = displayState.visualChangeCount
    }
}

extension WatchSessionReceiver: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if let incoming = WatchSummary.fromApplicationContextDictionary(session.receivedApplicationContext) {
            Task { @MainActor in
                self.applyIncomingSummary(incoming)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        if let incoming = WatchSummary.fromApplicationContextDictionary(applicationContext) {
            Task { @MainActor in
                self.applyIncomingSummary(incoming)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let incoming = WatchSummary.fromApplicationContextDictionary(userInfo) {
            Task { @MainActor in
                self.applyIncomingSummary(incoming)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        if let incoming = WatchSummary.fromApplicationContextDictionary(message) {
            Task { @MainActor in
                self.applyIncomingSummary(incoming)
            }
        }
    }
}
