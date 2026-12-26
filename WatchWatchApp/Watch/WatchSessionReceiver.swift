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
    @Published var showcaseCharacters: [ChibiCharacterData] = []
    @Published var availableDLCs: [ChibiCharacterData] = []
    @Published var enabledDLCIds: Set<String> {
        didSet {
            UserDefaults.standard.set(Array(enabledDLCIds).sorted(), forKey: enabledDLCIdsKey)
            renderer?.enabledDLCIds = enabledDLCIds
            redrawNow()
        }
    }
    @Published var allowDLCForUnmatched: Bool {
        didSet {
            UserDefaults.standard.set(allowDLCForUnmatched, forKey: allowDLCUnmatchedKey)
            renderer?.allowDLCForUnmatched = allowDLCForUnmatched
            redrawNow()
        }
    }
    @Published var isShowcaseEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isShowcaseEnabled, forKey: showcaseEnabledKey)
        }
    }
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
    private let enabledDLCIdsKey = "watchwatch.watch.enabled_dlc_ids"
    private let allowDLCUnmatchedKey = "watchwatch.watch.allow_dlc_unmatched"
    private let showcaseEnabledKey = "watchwatch.watch.showcase_enabled"

    override init() {
        var initial: WatchSummary
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode(WatchSummary.self, from: data) {
            initial = cached
        } else {
            initial = WatchSummary.demoSnapshot()
        }
        let chibiPack = ChibiCharacterPack.loadFromBundle(.main)
        let showcase = ChibiCharacterPack.loadShowcaseFromBundle(.main)
        // Derive selectable DLCs from the deduplicated loaded pack + any extra showcase DLCs,
        // keeping showcase ordering independent for Cover Flow.
        var seenDLCIds: Set<String> = []
        let mergedDLCs = ((chibiPack?.dlcCharacters ?? []) + showcase.filter { $0.isDLC })
            .filter { $0.isValidGrid && seenDLCIds.insert($0.id).inserted }
        let validDLCIds = Set(mergedDLCs.map { $0.id })

        var initialEnabledDLCIds: Set<String>
        if let saved = UserDefaults.standard.stringArray(forKey: enabledDLCIdsKey) {
            initialEnabledDLCIds = Set(saved).intersection(validDLCIds)
        } else {
            initialEnabledDLCIds = validDLCIds.contains("deepseek") ? ["deepseek"] : []
        }
        var initialAllowUnmatched = UserDefaults.standard.bool(forKey: allowDLCUnmatchedKey)

        var debugFixture = false
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-wwDemoSnapshot") {
            initial = Self.debugMixedDLCDemoSnapshot()
            debugFixture = true
        }
        if let idx = args.firstIndex(of: "-wwDLCMode"), idx + 1 < args.count {
            let mode = args[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch mode {
            case "none":
                initialEnabledDLCIds = []
            case "all":
                initialEnabledDLCIds = validDLCIds
            default:
                let picked = mode.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                initialEnabledDLCIds = Set(picked).intersection(validDLCIds)
            }
        }
        if let idx = args.firstIndex(of: "-wwDLCUnmatched"), idx + 1 < args.count {
            let flag = args[idx + 1].lowercased()
            initialAllowUnmatched = (flag == "1" || flag == "true" || flag == "yes")
        }
        #endif
        let initialShowcaseEnabled = (UserDefaults.standard.object(forKey: showcaseEnabledKey) as? Bool) ?? true
        self.summary = initial
        self.showcaseCharacters = showcase
        self.availableDLCs = mergedDLCs
        self.enabledDLCIds = initialEnabledDLCIds
        self.allowDLCForUnmatched = initialAllowUnmatched
        self.isShowcaseEnabled = initialShowcaseEnabled
        super.init()

        displayState.receive(initial)
        if let pack = PixtuoidSpritePack.loadFromBundle(.main) {
            let r = PixelOfficeRenderer(pack: pack, chibiPack: chibiPack, extraShowcaseDLCs: showcase)
            r.enabledDLCIds = initialEnabledDLCIds
            r.allowDLCForUnmatched = initialAllowUnmatched
            self.renderer = r
        }
        syncCounters()
        if !debugFixture {
            activateWatchConnectivity()
        }
        redrawNow()
        restartTickerIfNeeded()
    }

    func setDLCEnabled(_ id: String, enabled: Bool) {
        if enabled {
            enabledDLCIds.insert(id)
        } else {
            enabledDLCIds.remove(id)
        }
    }

    func setAllDLCsEnabled(_ enabled: Bool) {
        enabledDLCIds = enabled ? Set(availableDLCs.map { $0.id }) : []
    }

    #if DEBUG
    private static func debugMixedDLCDemoSnapshot() -> WatchSummary {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let agents: [AgentSnapshot] = [
            AgentSnapshot(id: 0x1011, source: "deepseek-cli", cwdBasename: "solver", activity: AgentActivity(state: .running, tool: .bash), stateSinceMs: nowMs - 8_000, createdMs: nowMs - 120_000, toolCalls: 9, tokens: 4_200),
            AgentSnapshot(id: 0x2022, source: "codex", cwdBasename: "api", activity: AgentActivity(state: .requiresAction), stateSinceMs: nowMs - 40_000, createdMs: nowMs - 300_000, toolCalls: 14, tokens: 12_100),
            AgentSnapshot(id: 0x3033, source: "claude-code", cwdBasename: "watch", activity: AgentActivity(state: .running, tool: .edit), stateSinceMs: nowMs - 15_000, createdMs: nowMs - 240_000, toolCalls: 11, tokens: 8_900),
            AgentSnapshot(id: 0x4044, source: "copilot", cwdBasename: "docs", activity: AgentActivity(state: .running, tool: .search), stateSinceMs: nowMs - 20_000, createdMs: nowMs - 180_000, toolCalls: 6, tokens: 3_100),
            AgentSnapshot(id: 0x5055, source: "opencode", cwdBasename: "scripts", activity: AgentActivity(state: .idle), stateSinceMs: nowMs - 90_000, createdMs: nowMs - 500_000, toolCalls: 7, tokens: 5_400),
            AgentSnapshot(id: 0x6066, source: "local-agent", cwdBasename: "tests", activity: AgentActivity(state: .idle), stateSinceMs: nowMs - 150_000, createdMs: nowMs - 600_000, toolCalls: 4, tokens: 2_300),
        ]
        return SnapshotEnvelope(
            sessionId: "ww-dlc-debug",
            seq: 1,
            nowMs: nowMs,
            machine: MachineInfo(name: "studio-mac", os: .macos),
            agents: agents,
            today: TodaySummary(day: "2026-12-27", tokens: 36_000, toolCalls: 51)
        ).toWatchSummary(isDemo: true)
    }
    #endif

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
