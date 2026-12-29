import CoreGraphics
import Foundation
import WatchConnectivity
#if os(watchOS)
import WatchKit
#endif
#if canImport(WidgetKit)
import WidgetKit
#endif
#if canImport(WatchWatchCore)
import WatchWatchCore
#endif

/// Zero-secret Watch display state receiver.
/// Uses ONLY WatchConnectivity cached context / userInfo — zero LAN keys, zero TLS, zero polling.
@MainActor
final class WatchSessionReceiver: NSObject, ObservableObject {
    @Published var summary: WatchSummary
    @Published private(set) var activeOfficeSummary: WatchSummary
    @Published private(set) var loungeAgents: [AgentSnapshot] = []
    @Published var renderedFrame: CGImage?
    @Published var showcaseCharacters: [ChibiCharacterData] = []
    @Published var availableDLCs: [ChibiCharacterData] = []
    @Published var enabledDLCIds: Set<String> {
        didSet {
            guard oldValue != enabledDLCIds else { return }
            UserDefaults.standard.set(Array(enabledDLCIds).sorted(), forKey: enabledDLCIdsKey)
            renderer?.enabledDLCIds = enabledDLCIds
            loungeThumbCache.removeAll()
            redrawNow()
        }
    }
    @Published var allowDLCForUnmatched: Bool {
        didSet {
            guard oldValue != allowDLCForUnmatched else { return }
            UserDefaults.standard.set(allowDLCForUnmatched, forKey: allowDLCUnmatchedKey)
            renderer?.allowDLCForUnmatched = allowDLCForUnmatched
            loungeThumbCache.removeAll()
            redrawNow()
        }
    }
    @Published var pinnedDLCId: String? {
        didSet {
            guard oldValue != pinnedDLCId else { return }
            if let pinnedDLCId {
                UserDefaults.standard.set(pinnedDLCId, forKey: pinnedDLCIdKey)
            } else {
                UserDefaults.standard.removeObject(forKey: pinnedDLCIdKey)
            }
            renderer?.pinnedDLCId = pinnedDLCId
            loungeThumbCache.removeAll()
            redrawNow()
        }
    }
    @Published var hapticsEnabled: Bool {
        didSet {
            guard oldValue != hapticsEnabled else { return }
            UserDefaults.standard.set(hapticsEnabled, forKey: hapticsEnabledKey)
        }
    }
    @Published var ambientMode: AmbientTimeMode {
        didSet {
            guard oldValue != ambientMode else { return }
            UserDefaults.standard.set(ambientMode.rawValue, forKey: ambientModeKey)
            renderer?.ambientMode = ambientMode
            redrawNow()
        }
    }
    @Published var officeMode: OfficeWorkMode {
        didSet {
            guard oldValue != officeMode else { return }
            UserDefaults.standard.set(officeMode.rawValue, forKey: officeModeKey)
            recomputeLifecycleAndRedraw()
        }
    }
    @Published var idleToLoungeMinutes: Int {
        didSet {
            guard oldValue != idleToLoungeMinutes else { return }
            UserDefaults.standard.set(idleToLoungeMinutes, forKey: idleMinutesKey)
            recomputeLifecycleAndRedraw()
        }
    }
    @Published var loungeExpireHours: Int {
        didSet {
            guard oldValue != loungeExpireHours else { return }
            UserDefaults.standard.set(loungeExpireHours, forKey: loungeExpireHoursKey)
            recomputeLifecycleAndRedraw()
        }
    }
    @Published var treatRequiresActionAsUpdated: Bool {
        didSet {
            guard oldValue != treatRequiresActionAsUpdated else { return }
            UserDefaults.standard.set(treatRequiresActionAsUpdated, forKey: pinRequiresActionKey)
            recomputeLifecycleAndRedraw()
        }
    }
    @Published var isShowcaseEnabled: Bool {
        didSet {
            guard oldValue != isShowcaseEnabled else { return }
            UserDefaults.standard.set(isShowcaseEnabled, forKey: showcaseEnabledKey)
        }
    }
    @Published var powerMode: RenderPowerMode = .v1Optimized {
        didSet {
            guard oldValue != powerMode else { return }
            renderer?.resetMetrics()
            renderer?.invalidateCache()
            restartTickerIfNeeded()
            redrawNow()
        }
    }
    @Published var currentPage: Int = 0 {
        didSet {
            guard oldValue != currentPage else { return }
            redrawNow()
        }
    }
    @Published var metrics: RenderMetrics = RenderMetrics()
    @Published var acceptedCount: Int = 0
    @Published var ignoredDuplicateCount: Int = 0
    @Published var visualChangeCount: Int = 0
    @Published var isRefreshingFromPhone: Bool = false
    @Published var syncStatusText: String = ""
    @Published var syncMode: WatchSyncMode {
        didSet {
            UserDefaults.standard.set(syncMode.rawValue, forKey: syncModeKey)
            guard oldValue != syncMode, !isDebugFixture, isSceneActive else { return }
            flightLog.log("mode_set", sid: watchSessionId, hb: syncMode.heartbeatSeconds, reason: "\(oldValue.rawValue)->\(syncMode.rawValue)")
            // Retire old lease immediately so switching to Eco (even while unreachable or mid-flight)
            // cannot let a stale reply or tick resume the previous mode's periodic sync.
            retireCurrentLease()
            requestRefreshFromPhone(force: true)
        }
    }
    @Published private(set) var hudState: WatchConnectionHUDState = .offline
    @Published private(set) var hudAgeText: String = ""
    @Published private(set) var presentationPhase: WatchPresentationPhase = .ready
    @Published private(set) var wakePhrase: String = WatchPresentationPhase.wakePhrase(at: 0)
    @Published var isSceneActive: Bool = true {
        didSet {
            guard oldValue != isSceneActive else { return }
            if !isDebugFixture {
                flightLog.log(isSceneActive ? "scene_active" : "scene_inactive", sid: watchSessionId, req: leaseState.trackedReqId)
            }
            if isSceneActive {
                let nextPhase = WatchPresentationPhase.onSceneActivated(
                    isLuminanceReduced: isLuminanceReduced,
                    isDemo: summary.isDemo,
                    hasDebugPhaseOverride: hasDebugDisplayPhaseOverride,
                    current: presentationPhase
                )
                if nextPhase == .resting {
                    enterRestingPhase()
                    return
                }
                if nextPhase == .waking {
                    beginWakingPhase()
                } else {
                    if presentationPhase != nextPhase {
                        presentationPhase = nextPhase
                    }
                    recomputeLifecycleAndRedraw()
                }
                reachabilityRetryUsed = false
                requestRefreshFromPhone(force: false)
                startForegroundHUDTimerIfNeeded()
            } else {
                enterRestingPhase()
                stopForegroundStreamAndNotifyPhone()
                lifecycleTimer?.invalidate()
                lifecycleTimer = nil
                restartTickerIfNeeded()
            }
        }
    }

    let hasDebugHudOverride: Bool
    private let hasDebugDisplayPhaseOverride: Bool
    private let isDebugFixture: Bool
    private var isLuminanceReduced: Bool = false
    private var wakeGeneration: UInt64 = 0
    private var wakePhraseIndex: Int = 0
    private var wakeDisplayTask: Task<Void, Never>?
    private var pendingVisualRedrawWhileWaking: Bool = false
    private let wakeDisplayTimeoutSeconds: TimeInterval = 2.0
    private let clock = ContinuousClock()
    private var lastRefreshRequestAt: ContinuousClock.Instant?
    private var refreshRequestGeneration: UInt64 = 0
    private let watchSessionId = UUID().uuidString
    private let flightLog = FlightLog.appContainer(end: "watch")
    private var nextReqId: UInt64 = 0
    private var leaseState: WatchLeaseState = .idle
    private var lastLivenessAt: ContinuousClock.Instant?
    private var lastSyncSentAt: ContinuousClock.Instant?
    private var lastScanHealthy: Bool?
    private var lastRelayEpoch: String?
    private var lastAcceptedUpstreamGen: UInt64 = 0
    private var retryState = WatchRetryState()
    private var retryTask: Task<Void, Never>?
    private var refreshWatchdogTask: Task<Void, Never>?
    private var pendingModeRefresh: Bool = false
    private var pendingRefreshWhenReachable: Bool = false
    private var reachabilityRetryUsed: Bool = false
    private var reachabilityWaitTask: Task<Void, Never>?
    private var hudTickTimer: Timer?
    private let reachabilityWaitTimeoutSeconds: TimeInterval = 8.0
    private var displayState = WatchDisplayState()
    private var renderer: PixelOfficeRenderer?
    private var lifecycleRecords: [String: AgentLifecycleEntry] = [:]
    private var loungeThumbCache: [String: CGImage] = [:]
    private var lastRosterSignature: [String] = []
    private var lifecycleTimer: Timer?
    private var interactionClearTask: Task<Void, Never>?
    private var interactionTracker = OfficeInteractionTracker()
    private let hapticPlanner = HapticEventPlanner()
    private var lastHapticFiredMs: Int64?
    private var tick: Int = 0
    private var animTimer: Timer?
    private var currentLayout: OfficeLayout = OfficeLayout.compute(viewportWidthPt: 187, viewportHeightPt: 223)

    private let cacheKey = "watchwatch.watch.last_summary"
    private let enabledDLCIdsKey = "watchwatch.watch.enabled_dlc_ids"
    private let allowDLCUnmatchedKey = "watchwatch.watch.allow_dlc_unmatched"
    private let pinnedDLCIdKey = "watchwatch.watch.pinned_dlc_id"
    private let hapticsEnabledKey = "watchwatch.watch.haptics_enabled"
    private let ambientModeKey = "watchwatch.watch.ambient_mode"
    private let officeModeKey = "watchwatch.watch.office_mode"
    private let idleMinutesKey = "watchwatch.watch.idle_to_lounge_minutes"
    private let loungeExpireHoursKey = "watchwatch.watch.lounge_expire_hours"
    private let pinRequiresActionKey = "watchwatch.watch.pin_requires_action"
    private let lifecycleRecordsKey = "watchwatch.watch.lifecycle_records"
    private let showcaseEnabledKey = "watchwatch.watch.showcase_enabled"
    private let syncModeKey = "watchwatch.watch.sync_mode"

    override init() {
        var initial: WatchSummary
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode(WatchSummary.self, from: data) {
            initial = cached
        } else {
            initial = WatchSummary.demoSnapshot()
        }
        let chibiPack = ChibiCharacterPack.loadFromBundle(.main)
        let showcase = ChibiCharacterPack.loadShowcaseFromBundle(.main).filter { $0.isDLC }
        let modularPack = ModularPartPack.loadFromBundle(.main)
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
        var initialPinnedDLCId = UserDefaults.standard.string(forKey: pinnedDLCIdKey).flatMap { validDLCIds.contains($0) ? $0 : nil }
        let initialHapticsEnabled = (UserDefaults.standard.object(forKey: hapticsEnabledKey) as? Bool) ?? true
        var initialAmbientMode = UserDefaults.standard.string(forKey: ambientModeKey).flatMap(AmbientTimeMode.init(rawValue:)) ?? .auto
        var debugAmbientOverride: AmbientTimePhase?
        var debugInteractFirst = false
        var initialOfficeMode = UserDefaults.standard.string(forKey: officeModeKey).flatMap(OfficeWorkMode.init(rawValue:)) ?? .loungeEnabled
        let savedIdleMins = UserDefaults.standard.integer(forKey: idleMinutesKey)
        var initialIdleMins = savedIdleMins > 0 ? savedIdleMins : 30
        let savedExpireHours = UserDefaults.standard.integer(forKey: loungeExpireHoursKey)
        let initialExpireHours = savedExpireHours > 0 ? savedExpireHours : 24
        let initialPinReq = (UserDefaults.standard.object(forKey: pinRequiresActionKey) as? Bool) ?? true
        var initialRecords: [String: AgentLifecycleEntry]
        if let raw = UserDefaults.standard.data(forKey: lifecycleRecordsKey),
           let decoded = try? JSONDecoder().decode([String: AgentLifecycleEntry].self, from: raw) {
            initialRecords = decoded
        } else {
            initialRecords = [:]
        }

        var debugFixture = false
        var debugHudOverride = false
        var initialHudState: WatchConnectionHUDState = .offline
        var initialHudAgeText = ""
        var debugDisplayPhaseOverride: WatchPresentationPhase?
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-wwDisplayPhase"), idx + 1 < args.count,
           let parsedPhase = WatchPresentationPhase(rawValue: args[idx + 1].lowercased()) {
            debugDisplayPhaseOverride = parsedPhase
            debugFixture = true
        }
        if args.contains("-wwLoungeDemo") {
            initial = Self.debugLoungeDemoSnapshot()
            initialRecords = [:]
            debugFixture = true
        } else if args.contains("-wwDemoSnapshot") {
            initial = Self.debugMixedDLCDemoSnapshot()
            initialRecords = [:]
            debugFixture = true
        }
        if let idx = args.firstIndex(of: "-wwHudState"), idx + 1 < args.count,
           let parsedHud = WatchConnectionHUDState(rawValue: args[idx + 1].lowercased()) {
            initialHudState = parsedHud
            debugHudOverride = true
            debugFixture = true
        }
        if let idx = args.firstIndex(of: "-wwHudAge"), idx + 1 < args.count {
            initialHudAgeText = args[idx + 1]
        }
        if let idx = args.firstIndex(of: "-wwOfficeMode"), idx + 1 < args.count,
           let parsed = OfficeWorkMode(rawValue: args[idx + 1]) {
            initialOfficeMode = parsed
        }
        if let idx = args.firstIndex(of: "-wwIdleMins"), idx + 1 < args.count,
           let mins = Int(args[idx + 1]), mins > 0 {
            initialIdleMins = mins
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
        if let idx = args.firstIndex(of: "-wwPinnedDLC"), idx + 1 < args.count {
            let candidate = args[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if validDLCIds.contains(candidate) {
                initialPinnedDLCId = candidate
                initialEnabledDLCIds.insert(candidate)
            }
        }
        if let idx = args.firstIndex(of: "-wwAmbientPhase"), idx + 1 < args.count {
            debugAmbientOverride = AmbientTimePhase(rawValue: args[idx + 1].lowercased())
            if let debugAmbientOverride, let mode = AmbientTimeMode(rawValue: debugAmbientOverride.rawValue) {
                initialAmbientMode = mode
            }
        }
        if args.contains("-wwInteractFirst") {
            debugInteractFirst = true
        }
        #endif
        let initialShowcaseEnabled = (UserDefaults.standard.object(forKey: showcaseEnabledKey) as? Bool) ?? true
        let initialSyncMode = WatchSyncMode.fromStoredRawValue(UserDefaults.standard.string(forKey: syncModeKey))
        self.summary = initial
        self.activeOfficeSummary = initial
        self.showcaseCharacters = mergedDLCs
        self.availableDLCs = mergedDLCs
        self.enabledDLCIds = initialEnabledDLCIds
        self.allowDLCForUnmatched = initialAllowUnmatched
        self.pinnedDLCId = initialPinnedDLCId
        self.hapticsEnabled = initialHapticsEnabled
        self.ambientMode = initialAmbientMode
        self.officeMode = initialOfficeMode
        self.idleToLoungeMinutes = initialIdleMins
        self.loungeExpireHours = initialExpireHours
        self.treatRequiresActionAsUpdated = initialPinReq
        self.lifecycleRecords = initialRecords
        self.isShowcaseEnabled = initialShowcaseEnabled
        self.syncMode = initialSyncMode
        self.isDebugFixture = debugFixture
        self.hasDebugHudOverride = debugHudOverride
        self.hasDebugDisplayPhaseOverride = (debugDisplayPhaseOverride != nil)
        self.hudState = initialHudState
        self.hudAgeText = initialHudAgeText
        self.presentationPhase = debugDisplayPhaseOverride ?? ((debugFixture || initial.isDemo) ? .ready : .waking)
        super.init()

        displayState.receive(initial)
        if let pack = PixtuoidSpritePack.loadFromBundle(.main) {
            let r = PixelOfficeRenderer(pack: pack, chibiPack: chibiPack, modularPack: modularPack, extraShowcaseDLCs: showcase)
            r.enabledDLCIds = initialEnabledDLCIds
            r.allowDLCForUnmatched = initialAllowUnmatched
            r.pinnedDLCId = initialPinnedDLCId
            r.ambientMode = initialAmbientMode
            #if DEBUG
            r.ambientPhaseOverride = debugAmbientOverride
            #endif
            self.renderer = r
        }
        #if DEBUG
        if debugInteractFirst, let firstAgent = initial.agents.first {
            interactionTracker.setActive(agentId: firstAgent.id, mood: .happy)
            renderer?.activeInteractions = interactionTracker.activeMoods
        }
        #endif
        if !initial.isDemo {
            saveWidgetSnapshot(from: initial)
        }
        syncCounters()
        recomputeLifecycleAndRedraw()
        if !debugFixture {
            flightLog.log("app_launch", sid: watchSessionId, hb: initialSyncMode.heartbeatSeconds, reason: initialSyncMode.rawValue)
            activateWatchConnectivity()
            if isSceneActive {
                if !initial.isDemo {
                    beginWakingPhase()
                }
                startForegroundHUDTimerIfNeeded()
                refreshHUDState()
            }
        }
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

    func setGroupDLCsEnabled(_ group: String, enabled: Bool) {
        let ids = Set(availableDLCs.filter { ($0.packGroup ?? "扩展角色") == group }.map(\.id))
        if enabled {
            enabledDLCIds.formUnion(ids)
        } else {
            enabledDLCIds.subtract(ids)
        }
    }

    func togglePinDLC(_ id: String) {
        if pinnedDLCId == id {
            pinnedDLCId = nil
        } else {
            enabledDLCIds.insert(id)
            pinnedDLCId = id
        }
        playHaptic(.tap)
    }

    var pinnedDLCCharacter: ChibiCharacterData? {
        guard let pinnedDLCId else { return nil }
        return availableDLCs.first { $0.id == pinnedDLCId }
    }

    var groupedDLCs: [(group: String, items: [ChibiCharacterData])] {
        var order: [String] = []
        var buckets: [String: [ChibiCharacterData]] = [:]
        for ch in availableDLCs {
            let key = ch.packGroup ?? "扩展角色"
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = []
            }
            buckets[key]?.append(ch)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }

    /// First tap pats the agent (bounce + mood bubble + light click); tapping again within 1.8s opens detail view.
    func handleDeskTap(agent: AgentSnapshot) -> Bool {
        if interactionTracker.handleTap(agentId: agent.id, seed: agent.id &+ UInt64(tick)) {
            interactionClearTask?.cancel()
            interactionClearTask = nil
            renderer?.activeInteractions = interactionTracker.activeMoods
            redrawNow()
            return true
        }
        renderer?.activeInteractions = interactionTracker.activeMoods
        playHaptic(.tap)
        redrawNow()
        interactionClearTask?.cancel()
        interactionClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1800))
            guard !Task.isCancelled, let self else { return }
            self.interactionTracker.expireActive(agentId: agent.id)
            self.renderer?.activeInteractions = self.interactionTracker.activeMoods
            self.redrawNow()
        }
        return false
    }

    func playHaptic(_ cue: HapticCue) {
        guard hapticsEnabled, !isDebugFixture else { return }
        #if os(watchOS)
        let device = WKInterfaceDevice.current()
        switch cue {
        case .actionNeeded: device.play(.notification)
        case .completed: device.play(.success)
        case .failure: device.play(.failure)
        case .tap: device.play(.click)
        }
        #endif
    }

    private func saveWidgetSnapshot(from latest: WatchSummary) {
        if WidgetSnapshotStore.save(WidgetSnapshot.from(summary: latest)) {
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadTimelines(ofKind: "WatchWatchComplication")
            #endif
        }
    }

    var lifecycleConfig: OfficeLifecycleConfig {
        OfficeLifecycleConfig(
            mode: officeMode,
            idleToLoungeMinutes: idleToLoungeMinutes,
            loungeExpireHours: loungeExpireHours,
            treatRequiresActionAsUpdated: treatRequiresActionAsUpdated
        )
    }

    var lifecycleReferenceNowMs: Int64 {
        summary.isDemo ? summary.nowMs : max(summary.nowMs, Int64(Date().timeIntervalSince1970 * 1000))
    }

    var loungeSummaryText: String {
        if officeMode == .workOnly {
            return "纯上班"
        }
        return "\(loungeAgents.count) 人"
    }

    func refreshLifecycle() {
        recomputeLifecycleAndRedraw()
    }

    func avatarThumbnail(for agent: AgentSnapshot) -> CGImage? {
        guard let renderer else { return nil }
        let seedVal = renderer.seedOverrides[agent.id] ?? agent.id
        let key = "\(agent.id)|\(seedVal)|\(allowDLCForUnmatched ? 1 : 0)"
        if let cached = loungeThumbCache[key] { return cached }
        let roster = activeOfficeSummary.agents + loungeAgents
        guard let img = renderer.renderAvatarThumbnail(for: agent, in: roster) else { return nil }
        if loungeThumbCache.count >= 64 {
            loungeThumbCache.removeAll(keepingCapacity: true)
        }
        loungeThumbCache[key] = img
        return img
    }

    func updateLuminanceReduced(_ reduced: Bool) {
        guard isLuminanceReduced != reduced else { return }
        isLuminanceReduced = reduced
        guard !hasDebugDisplayPhaseOverride else { return }
        if reduced {
            enterRestingPhase()
            return
        }
        if isSceneActive && presentationPhase == .resting {
            if !isDebugFixture && !summary.isDemo {
                beginWakingPhase()
                reachabilityRetryUsed = false
                requestRefreshFromPhone(force: false)
            } else {
                presentationPhase = .ready
                restartTickerIfNeeded()
                if !isDebugFixture {
                    reachabilityRetryUsed = false
                    requestRefreshFromPhone(force: false)
                }
            }
            startForegroundHUDTimerIfNeeded()
        }
    }

    private func enterRestingPhase() {
        guard !hasDebugDisplayPhaseOverride else { return }
        wakeGeneration &+= 1
        wakeDisplayTask?.cancel()
        wakeDisplayTask = nil
        if presentationPhase != .resting {
            presentationPhase = .resting
        }
        restartTickerIfNeeded()
    }

    private func beginWakingPhase() {
        guard !hasDebugDisplayPhaseOverride else { return }
        wakeGeneration &+= 1
        let expectedGen = wakeGeneration
        wakeDisplayTask?.cancel()
        wakeDisplayTask = nil
        wakePhrase = WatchPresentationPhase.wakePhrase(at: wakePhraseIndex)
        wakePhraseIndex = (wakePhraseIndex + 1) % WatchPresentationPhase.wakePhrases.count
        recomputeLifecycleAndRedraw(deferVisualCommit: renderedFrame != nil)
        if presentationPhase != .waking {
            presentationPhase = .waking
        }
        restartTickerIfNeeded()
        let timeout = wakeDisplayTimeoutSeconds
        wakeDisplayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self else { return }
            guard self.wakeGeneration == expectedGen, self.presentationPhase == .waking else { return }
            self.finishWake(.cached)
        }
    }

    private func finishWake(_ target: WatchPresentationPhase) {
        guard !hasDebugDisplayPhaseOverride else { return }
        wakeGeneration &+= 1
        wakeDisplayTask?.cancel()
        wakeDisplayTask = nil
        guard !isDebugFixture else { return }
        if isLuminanceReduced || !isSceneActive {
            presentationPhase = .resting
            restartTickerIfNeeded()
            return
        }
        if pendingVisualRedrawWhileWaking {
            pendingVisualRedrawWhileWaking = false
            redrawNow()
        }
        refreshHUDState()
        if presentationPhase != target {
            presentationPhase = target
        }
        restartTickerIfNeeded()
    }

    private func recomputeLifecycleAndRedraw(deferVisualCommit: Bool = false) {
        lifecycleTimer?.invalidate()
        lifecycleTimer = nil

        let shouldPersist = !summary.isDemo
        let nowMs = lifecycleReferenceNowMs
        let result = OfficeLifecycleEngine.evaluate(
            agents: summary.agents,
            nowMs: nowMs,
            config: lifecycleConfig,
            records: &lifecycleRecords,
            persistChanges: shouldPersist
        )
        if shouldPersist, let encoded = try? JSONEncoder().encode(lifecycleRecords) {
            UserDefaults.standard.set(encoded, forKey: lifecycleRecordsKey)
        }
        activeOfficeSummary = OfficeLifecycleEngine.summaryWithActiveAgents(summary, activeAgents: result.activeAgents)
        loungeAgents = result.loungeAgents

        let combinedRoster = result.activeAgents + result.loungeAgents
        let rosterSig = combinedRoster.map { "\($0.id):\($0.source):\($0.cwdBasename ?? ""):\($0.createdMs)" }
        let rosterChanged = (rosterSig != lastRosterSignature)
        let seedsChanged = (renderer?.seedOverrides != result.seedOverrides)
        renderer?.assignmentRoster = combinedRoster
        if seedsChanged {
            renderer?.seedOverrides = result.seedOverrides
        }
        if rosterChanged || seedsChanged {
            lastRosterSignature = rosterSig
            loungeThumbCache.removeAll(keepingCapacity: true)
        }

        // Schedule a single one-shot refresh at the next idle/expire transition deadline (zero polling).
        if isSceneActive, !summary.isDemo, let deadlineMs = result.nextDeadlineMs {
            let delay = max(1.0, Double(deadlineMs - nowMs) / 1000.0 + 0.5)
            lifecycleTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.recomputeLifecycleAndRedraw()
                }
            }
        }

        let maxPage = max(0, pageCount - 1)
        if currentPage > maxPage { currentPage = maxPage }
        if deferVisualCommit && renderedFrame != nil {
            pendingVisualRedrawWhileWaking = true
            return
        }
        pendingVisualRedrawWhileWaking = false
        restartTickerIfNeeded()
        redrawNow()
    }

    #if DEBUG
    private static func debugLoungeDemoSnapshot() -> WatchSummary {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let agents: [AgentSnapshot] = [
            AgentSnapshot(id: 0x1011, source: "deepseek-cli", cwdBasename: "solver", activity: AgentActivity(state: .running, tool: .bash), stateSinceMs: nowMs - 8_000, createdMs: nowMs - 120_000, toolCalls: 9, tokens: 4_200),
            AgentSnapshot(id: 0x2022, source: "codex", cwdBasename: "api", activity: AgentActivity(state: .requiresAction), stateSinceMs: nowMs - 2 * 3_600_000, createdMs: nowMs - 3 * 3_600_000, toolCalls: 14, tokens: 12_100),
            AgentSnapshot(id: 0x3033, source: "claude-code", cwdBasename: "watch", activity: AgentActivity(state: .idle), stateSinceMs: nowMs - 10 * 60_000, createdMs: nowMs - 240_000, toolCalls: 11, tokens: 8_900),
            AgentSnapshot(id: 0x4044, source: "copilot", cwdBasename: "docs", activity: AgentActivity(state: .idle), stateSinceMs: nowMs - 2 * 3_600_000, createdMs: nowMs - 5 * 3_600_000, toolCalls: 6, tokens: 3_100),
            AgentSnapshot(id: 0x5055, source: "opencode", cwdBasename: "scripts", activity: AgentActivity(state: .idle), stateSinceMs: nowMs - 5 * 3_600_000, createdMs: nowMs - 8 * 3_600_000, toolCalls: 7, tokens: 5_400),
            AgentSnapshot(id: 0x6066, source: "image-generator", cwdBasename: "assets", activity: AgentActivity(state: .idle), stateSinceMs: nowMs - 12 * 3_600_000, createdMs: nowMs - 13 * 3_600_000, toolCalls: 4, tokens: 2_300),
            AgentSnapshot(id: 0x7077, source: "local-agent", cwdBasename: "old", activity: AgentActivity(state: .idle), stateSinceMs: nowMs - 30 * 3_600_000, createdMs: nowMs - 31 * 3_600_000, toolCalls: 2, tokens: 900),
        ]
        return SnapshotEnvelope(
            sessionId: "ww-lounge-debug",
            seq: 1,
            nowMs: nowMs,
            machine: MachineInfo(name: "studio-mac", os: .macos),
            agents: agents,
            today: TodaySummary(day: "2026-12-27", tokens: 36_900, toolCalls: 53)
        ).toWatchSummary(isDemo: true)
    }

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
        return renderer.pageCount(for: activeOfficeSummary, layout: currentLayout)
    }

    var isStale: Bool {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return (nowMs - summary.nowMs) > 300_000
    }

    var ageText: String {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return snapshotAgeText(nowMs: nowMs)
    }

    func snapshotAgeText(nowMs: Int64) -> String {
        WatchDisplayState.formatAge(fromMs: summary.nowMs, nowMs: nowMs)
    }

    func lastAgentActivityText(nowMs: Int64) -> String {
        guard let latestMs = summary.agents.map(\.stateSinceMs).max() else {
            return "--"
        }
        return WatchDisplayState.formatAge(fromMs: latestMs, nowMs: nowMs)
    }

    func agent(at point: CGPoint) -> AgentSnapshot? {
        guard let idx = currentLayout.agentIndex(
            at: point,
            pageIndex: currentPage,
            agentCount: activeOfficeSummary.agents.count
        ) else {
            return nil
        }
        return activeOfficeSummary.agents[idx]
    }

    func redrawNow() {
        guard let renderer else { return }
        pendingVisualRedrawWhileWaking = false
        renderedFrame = renderer.renderFrame(
            summary: activeOfficeSummary,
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

        guard presentationPhase == .ready,
              PixelOfficeRenderer.shouldAnimate(summary: activeOfficeSummary, isSceneActive: isSceneActive && !isLuminanceReduced, mode: powerMode) else {
            // Strictly 0 FPS when wrist-down, resting/waking/cached, backgrounded, or all agents idle in v1!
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

    /// Opens (or renews) a streaming session on the iPhone companion app while Watch is active.
    /// Watch remains zero-network and zero-secret; force-killed iPhone apps cannot be woken by iOS.
    func requestRefreshFromPhone(force: Bool = false) {
        guard !isDebugFixture, WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }

        let now = clock.now
        if isRefreshingFromPhone {
            // Strict single-flight: never bypass an in-flight attempt; queue one mode switch to run after completion.
            if force {
                pendingModeRefresh = true
            }
            return
        }
        if !force, let last = lastRefreshRequestAt, elapsedSeconds(from: last, to: now) < 3.0 {
            return
        }
        if !session.isReachable {
            armReachabilityWait()
            refreshHUDState()
            return
        }
        retryTask?.cancel()
        retryTask = nil
        sendSyncRequest(session: session, now: now, allowAutoWait: !force, trigger: force ? "manual" : "auto", reuseActiveReqId: false)
    }

    private func sendSyncRequest(
        session: WCSession,
        now: ContinuousClock.Instant,
        allowAutoWait: Bool,
        trigger: String,
        reuseActiveReqId: Bool
    ) {
        cancelReachabilityWait()
        refreshWatchdogTask?.cancel()
        refreshWatchdogTask = nil
        pendingRefreshWhenReachable = false
        pendingModeRefresh = false
        lastRefreshRequestAt = now
        lastSyncSentAt = now
        refreshRequestGeneration &+= 1
        let gen = refreshRequestGeneration
        let reqId: UInt64
        if reuseActiveReqId, let activeId = leaseState.activeReqId {
            reqId = activeId
        } else {
            // New stream / mode switch / post-expiry rotation: bump reqId and clear old scan health.
            lastScanHealthy = nil
            nextReqId &+= 1
            reqId = nextReqId
            leaseState = .waiting(reqId: reqId)
        }
        isRefreshingFromPhone = true
        if !reuseActiveReqId {
            syncStatusText = wakePhrase
        }
        flightLog.log("sync_tx", sid: watchSessionId, req: reqId, hb: syncMode.heartbeatSeconds, extra: reuseActiveReqId ? "\(trigger)_idem" : trigger)
        refreshHUDState()

        refreshWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(WatchStreamPolicy.watchRefreshWatchdogSeconds))
            guard !Task.isCancelled, let self else { return }
            guard self.refreshRequestGeneration == gen, self.isRefreshingFromPhone else { return }
            self.refreshWatchdogTask = nil
            self.refreshRequestGeneration &+= 1
            self.isRefreshingFromPhone = false
            self.cancelReachabilityWait()
            self.pendingRefreshWhenReachable = false
            self.retireCurrentLease()
            self.flightLog.log("watchdog", sid: self.watchSessionId, req: reqId, reason: "10s_no_cb")
            #if DEBUG
            print("[WW-Watch] watchdog_timeout session=\(self.watchSessionId.prefix(8)) req=\(reqId)")
            #endif
            self.syncStatusText = "暂时连不上手机"
            self.scheduleRetryAfterCompletion()
            self.refreshHUDState()
            if self.pendingModeRefresh && self.isSceneActive {
                self.pendingModeRefresh = false
                self.requestRefreshFromPhone(force: true)
            }
        }

        var request: [String: Any] = [
            WatchRefreshProtocol.actionKey: WatchRefreshProtocol.syncAction,
            WatchRefreshProtocol.watchSessionIdKey: watchSessionId,
            WatchRefreshProtocol.reqIdKey: reqId,
        ]
        if let hb = syncMode.heartbeatSeconds {
            request[WatchRefreshProtocol.heartbeatSecKey] = hb
        }
        Self.sendSyncMessage(
            session: session,
            request: request,
            generation: gen,
            watchSessionId: watchSessionId,
            reqId: reqId,
            sentAt: now,
            reusedActiveReqId: reuseActiveReqId,
            allowAutoWait: allowAutoWait,
            receiver: self
        )
    }

    private func armReachabilityWait(updateStatus: Bool = true) {
        pendingRefreshWhenReachable = true
        if updateStatus {
            syncStatusText = "正在找手机…"
        }
        reachabilityWaitTask?.cancel()
        let timeoutSec = reachabilityWaitTimeoutSeconds
        reachabilityWaitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSec))
            guard !Task.isCancelled, let self, self.pendingRefreshWhenReachable else { return }
            self.pendingRefreshWhenReachable = false
            if updateStatus {
                self.syncStatusText = "手机暂时不在身边"
            }
            self.scheduleRetryAfterCompletion()
            self.refreshHUDState()
        }
    }

    private func cancelReachabilityWait() {
        reachabilityWaitTask?.cancel()
        reachabilityWaitTask = nil
    }

    private func scheduleRetryAfterCompletion() {
        guard !isDebugFixture, isSceneActive else { return }
        let delay = retryState.nextDelayAfterFailure()
        retryTask?.cancel()
        let expectedGen = refreshRequestGeneration
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.isSceneActive, !self.isRefreshingFromPhone, self.refreshRequestGeneration == expectedGen else { return }
            self.retryTask = nil
            self.dispatchSyncMessageBypassingThrottle()
        }
    }

    private func startForegroundHUDTimerIfNeeded() {
        hudTickTimer?.invalidate()
        hudTickTimer = nil
        guard !isDebugFixture, isSceneActive else { return }
        hudTickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isSceneActive else { return }
                self.handleForegroundHUDTick()
            }
        }
    }

    private func handleForegroundHUDTick() {
        guard !isLuminanceReduced else { return }
        let now = clock.now
        let elapsedSinceSync = lastSyncSentAt.map { elapsedSeconds(from: $0, to: now) }
        if syncMode != .eco,
           !pendingModeRefresh,
           !pendingRefreshWhenReachable,
           WatchStreamPolicy.isSyncDue(
            isSceneActive: isSceneActive,
            hasActiveLease: leaseState.activeReqId != nil,
            isWaiting: isRefreshingFromPhone,
            cadenceSec: syncMode.heartbeatSeconds,
            elapsedSinceLastSyncSec: elapsedSinceSync
        ), WCSession.isSupported(), WCSession.default.activationState == .activated {
            if WCSession.default.isReachable {
                sendSyncRequest(session: WCSession.default, now: now, allowAutoWait: false, trigger: "tick", reuseActiveReqId: true)
                return
            }
        }
        refreshHUDState()
    }

    private func applyScanHealth(_ scanHealthy: Bool?, upstreamGen: UInt64?, allowRecoveryWithoutGen: Bool) {
        guard let scanHealthy else { return }
        if let gen = upstreamGen {
            if gen < lastAcceptedUpstreamGen {
                // Older upstream generation may only downgrade, never overwrite a newer scan failure.
                if scanHealthy == false {
                    lastScanHealthy = false
                }
                return
            }
            lastAcceptedUpstreamGen = gen
            lastScanHealthy = scanHealthy
            return
        }
        if scanHealthy == false || allowRecoveryWithoutGen {
            lastScanHealthy = scanHealthy
        }
    }

    private func refreshHUDState() {
        guard !hasDebugHudOverride else { return }
        let now = clock.now
        let hasFreshLease = (leaseState.activeReqId != nil)
        let elapsedLiveness = lastLivenessAt.map { elapsedSeconds(from: $0, to: now) }
        let isSlowOffline = retryState.inSlowMode || (!hasFreshLease && !isRefreshingFromPhone && !pendingRefreshWhenReachable && retryTask == nil && !summary.isDemo)
        let isSyncingFast = !hasFreshLease && !isSlowOffline && (isRefreshingFromPhone || pendingRefreshWhenReachable || (!retryState.inSlowMode && retryTask != nil))

        let nextState = WatchStreamPolicy.evaluateHUDState(
            hasFreshLease: hasFreshLease,
            isSyncingFast: isSyncingFast,
            isSlowOffline: isSlowOffline,
            effectiveHeartbeatSec: syncMode.heartbeatSeconds,
            elapsedSinceLivenessSec: elapsedLiveness,
            scanHealthy: lastScanHealthy
        )
        let nextAge: String
        switch nextState {
        case .stale, .offline:
            nextAge = ageText
        case .live, .syncing:
            nextAge = ""
        }
        if hudState != nextState {
            let prev = hudState
            hudState = nextState
            if !isDebugFixture {
                flightLog.log("hud_change", sid: watchSessionId, req: leaseState.trackedReqId, scanOk: lastScanHealthy, reason: "\(prev.rawValue)->\(nextState.rawValue)", extra: nextAge.isEmpty ? nil : "age=\(nextAge)")
            }
        }
        if hudAgeText != nextAge {
            hudAgeText = nextAge
        }
    }

    private func elapsedSeconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> TimeInterval {
        let d = start.duration(to: end)
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    private func applyLiveSyncReply(
        reqId: UInt64,
        sentAt: ContinuousClock.Instant,
        reusedActiveReqId: Bool,
        scanHealthy: Bool?,
        upstreamAgeSec: Int?,
        upstreamGen: UInt64?,
        relayEpoch: String?,
        resetRetry: Bool
    ) {
        if let relayEpoch, !relayEpoch.isEmpty {
            if lastRelayEpoch != relayEpoch {
                lastRelayEpoch = relayEpoch
                lastAcceptedUpstreamGen = 0
            }
        } else if !reusedActiveReqId {
            lastAcceptedUpstreamGen = 0
        }

        if resetRetry {
            retryState.resetOnFreshSnapshot()
            retryTask?.cancel()
            retryTask = nil
        }

        leaseState = .active(reqId: reqId)
        applyScanHealth(scanHealthy, upstreamGen: upstreamGen, allowRecoveryWithoutGen: !reusedActiveReqId)

        // Anchor conservatively to `sentAt` (not reply arrival) so delayed WC replies cannot create false-green windows.
        if let upstreamAgeSec {
            let realLiveness = sentAt.advanced(by: .seconds(-Double(max(0, upstreamAgeSec))))
            if let cur = lastLivenessAt, reusedActiveReqId {
                if realLiveness > cur {
                    lastLivenessAt = realLiveness
                }
            } else {
                lastLivenessAt = realLiveness
            }
        } else if !reusedActiveReqId {
            lastLivenessAt = sentAt
        }
        syncStatusText = (lastScanHealthy == false) ? "电脑状态待检查" : "已更新"
        refreshHUDState()
    }

    private func retireCurrentLease() {
        lastScanHealthy = nil
        lastSyncSentAt = nil
        lastLivenessAt = nil
        leaseState = .idle
    }

    private func stopForegroundStreamAndNotifyPhone() {
        let stoppedReqId = leaseState.trackedReqId ?? (nextReqId > 0 ? nextReqId : nil)
        if let stoppedReqId, !isDebugFixture {
            flightLog.log("stop_send", sid: watchSessionId, req: stoppedReqId, reason: "wrist_down")
        }
        #if DEBUG
        if let stoppedReqId {
            print("[WW-Watch] stop session=\(watchSessionId.prefix(8)) req=\(stoppedReqId) stopSrc=wrist_down")
        }
        #endif
        refreshWatchdogTask?.cancel()
        refreshWatchdogTask = nil
        hudTickTimer?.invalidate()
        hudTickTimer = nil
        retryTask?.cancel()
        retryTask = nil
        pendingModeRefresh = false
        retireCurrentLease()
        cancelReachabilityWait()
        pendingRefreshWhenReachable = false
        refreshRequestGeneration &+= 1
        isRefreshingFromPhone = false
        lastRefreshRequestAt = nil
        refreshHUDState()
        guard !isDebugFixture, WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        Self.sendStopMessage(session: session, watchSessionId: watchSessionId, reqId: stoppedReqId)
    }

    nonisolated private static func sendStopMessage(session: WCSession, watchSessionId: String, reqId: UInt64?) {
        var payload: [String: Any] = [
            WatchRefreshProtocol.actionKey: WatchRefreshProtocol.stopAction,
            WatchRefreshProtocol.watchSessionIdKey: watchSessionId,
        ]
        if let reqId {
            payload[WatchRefreshProtocol.reqIdKey] = reqId
        }
        session.sendMessage(payload, replyHandler: { _ in }, errorHandler: { _ in })
    }

    nonisolated private static func sendSyncMessage(
        session: WCSession,
        request: [String: Any],
        generation: UInt64,
        watchSessionId: String,
        reqId: UInt64,
        sentAt: ContinuousClock.Instant,
        reusedActiveReqId: Bool,
        allowAutoWait: Bool,
        receiver: WatchSessionReceiver
    ) {
        session.sendMessage(
            request,
            replyHandler: { [weak receiver] reply in
                let incoming = WatchSummary.fromApplicationContextDictionary(reply)
                let statusRaw = reply[WatchRefreshProtocol.statusKey] as? String
                let replySessionId = reply[WatchRefreshProtocol.watchSessionIdKey] as? String
                let replyReqId = (reply[WatchRefreshProtocol.reqIdKey] as? NSNumber)?.uint64Value
                let effectiveHb = (reply[WatchRefreshProtocol.effectiveHbSecKey] as? NSNumber)?.intValue
                let scanAge = (reply[WatchRefreshProtocol.lastScanAgeSecKey] as? NSNumber)?.intValue
                let scanOk = reply[WatchRefreshProtocol.scanOkKey] as? Bool
                let upstreamAgeSec = (reply[WatchRefreshProtocol.upstreamAgeSecKey] as? NSNumber)?.intValue
                let upstreamGen = (reply[WatchRefreshProtocol.upstreamGenKey] as? NSNumber)?.uint64Value
                let relayEpoch = reply[WatchRefreshProtocol.relayEpochKey] as? String
                let scanHealthy = WatchStreamPolicy.isScanHealthy(scanOk: scanOk, lastScanAgeSec: scanAge)
                Task { @MainActor [weak receiver] in
                    guard let receiver, receiver.refreshRequestGeneration == generation else { return }
                    receiver.refreshWatchdogTask?.cancel()
                    receiver.refreshWatchdogTask = nil
                    receiver.isRefreshingFromPhone = false
                    receiver.cancelReachabilityWait()
                    receiver.pendingRefreshWhenReachable = false

                    if (replySessionId != nil && replySessionId != watchSessionId) || (replyReqId != nil && replyReqId != reqId) {
                        receiver.retireCurrentLease()
                        receiver.syncStatusText = "稍后再看"
                        receiver.scheduleRetryAfterCompletion()
                        receiver.refreshHUDState()
                        if receiver.pendingModeRefresh && receiver.isSceneActive {
                            receiver.pendingModeRefresh = false
                            receiver.requestRefreshFromPhone(force: true)
                        }
                        return
                    }

                    let expectedState: WatchLeaseState = reusedActiveReqId ? .active(reqId: reqId) : .waiting(reqId: reqId)
                    let isEligible = (receiver.leaseState == expectedState)
                    let status = statusRaw.flatMap(WatchRefreshStatus.init(rawValue:))
                    var applied = false
                    var ctxAlreadyHadSame = false
                    if let incoming, isEligible, status == .live {
                        applied = receiver.applyIncomingSummary(incoming)
                        ctxAlreadyHadSame = (!reusedActiveReqId && incoming.sessionId == receiver.summary.sessionId && incoming.seq == receiver.summary.seq && !incoming.isDemo)
                    }
                    receiver.flightLog.log("sync_rx", sid: watchSessionId, req: reqId, seq: incoming?.seq, hb: effectiveHb, scanOk: scanHealthy, reason: status?.rawValue ?? "none", extra: "acc=\(applied ? 1 : 0) up=\(upstreamAgeSec.map(String.init) ?? "-") g=\(upstreamGen.map(String.init) ?? "-")")

                    switch status {
                    case .live:
                        guard isEligible else {
                            receiver.refreshHUDState()
                            break
                        }
                        let staleCutoff = WatchStreamPolicy.staleThresholdSeconds(effectiveHeartbeatSec: receiver.syncMode.heartbeatSeconds)
                        let rttSec = max(0, receiver.elapsedSeconds(from: sentAt, to: receiver.clock.now))
                        let upstreamIsFresh = upstreamAgeSec.map { age in
                            guard let staleCutoff else { return true }
                            return (Double(max(0, age)) + rttSec) <= staleCutoff
                        } ?? (!reusedActiveReqId)
                        // Account for WC round-trip delay so scan age near the 10s boundary cannot appear falsely healthy.
                        let effectiveScanHealthy: Bool? = {
                            if scanHealthy == true, let scanAge,
                               Double(max(0, scanAge)) + rttSec > Double(WatchStreamPolicy.maxScanAgeSeconds) {
                                return false
                            }
                            return scanHealthy
                        }()
                        let shouldResetRetry = (applied || ctxAlreadyHadSame) && upstreamIsFresh
                        receiver.applyLiveSyncReply(
                            reqId: reqId,
                            sentAt: sentAt,
                            reusedActiveReqId: reusedActiveReqId,
                            scanHealthy: effectiveScanHealthy,
                            upstreamAgeSec: upstreamAgeSec,
                            upstreamGen: upstreamGen,
                            relayEpoch: relayEpoch,
                            resetRetry: shouldResetRetry
                        )
                        if (applied || ctxAlreadyHadSame || reusedActiveReqId) && upstreamIsFresh {
                            receiver.finishWake(.ready)
                        } else if receiver.presentationPhase == .waking {
                            receiver.finishWake(.cached)
                        }
                    case .stopped:
                        // Smooth rotation after the 18s background lease ended during an active stream;
                        // if a brand-new `req_id` also receives `.stopped`, back off via retry schedule instead of stalling or tight-looping.
                        receiver.retireCurrentLease()
                        if reusedActiveReqId && receiver.isSceneActive && !receiver.pendingModeRefresh {
                            receiver.dispatchSyncMessageBypassingThrottle(trigger: "rotate")
                            return
                        }
                        if receiver.isSceneActive && !receiver.pendingModeRefresh {
                            receiver.syncStatusText = "正在重新唤醒…"
                            receiver.scheduleRetryAfterCompletion()
                        }
                        receiver.finishWake(.cached)
                        receiver.refreshHUDState()
                    case .dropped, .offline:
                        receiver.failSyncReply(statusText: "电脑暂时离线", shouldRetry: true)
                    case .timeout:
                        receiver.failSyncReply(statusText: "响应有点慢，稍后重试", shouldRetry: true)
                    case .unpaired:
                        receiver.failSyncReply(statusText: "未配对手机", shouldRetry: false)
                    case .invalidConfig:
                        receiver.failSyncReply(statusText: "请检查手机端设置", shouldRetry: false)
                    case .ignored, .none:
                        receiver.failSyncReply(statusText: "先显示上次画面", shouldRetry: false)
                    }
                    if receiver.pendingModeRefresh && receiver.isSceneActive {
                        receiver.pendingModeRefresh = false
                        receiver.requestRefreshFromPhone(force: true)
                    }
                }
            },
            errorHandler: { [weak receiver] error in
                let code = (error as NSError).code
                let isReachableNow = session.isReachable
                Task { @MainActor [weak receiver] in
                    guard let receiver, receiver.refreshRequestGeneration == generation else { return }
                    receiver.refreshWatchdogTask?.cancel()
                    receiver.refreshWatchdogTask = nil
                    receiver.isRefreshingFromPhone = false
                    receiver.retireCurrentLease()
                    receiver.flightLog.log("send_err", sid: watchSessionId, req: reqId, reason: "e\(code)")
                    #if DEBUG
                    print("[WW-Watch] send_err session=\(watchSessionId.prefix(8)) req=\(reqId) code=e\(code)")
                    #endif
                    // Retry at most once per wrist-raise on WCErrorCodeNotReachable (7007).
                    if code == WCError.Code.notReachable.rawValue && receiver.isSceneActive && allowAutoWait && !receiver.reachabilityRetryUsed {
                        receiver.reachabilityRetryUsed = true
                        receiver.armReachabilityWait(updateStatus: true)
                        receiver.refreshHUDState()
                        if isReachableNow || (WCSession.isSupported() && WCSession.default.isReachable) {
                            Task { @MainActor [weak receiver] in
                                try? await Task.sleep(for: .milliseconds(800))
                                guard let receiver, receiver.isSceneActive, receiver.pendingRefreshWhenReachable, receiver.refreshRequestGeneration == generation else { return }
                                receiver.dispatchSyncMessageBypassingThrottle()
                            }
                        }
                        return
                    }
                    receiver.pendingRefreshWhenReachable = false
                    receiver.failSyncReply(statusText: "暂时连不上手机", shouldRetry: true)
                    if receiver.pendingModeRefresh && receiver.isSceneActive {
                        receiver.pendingModeRefresh = false
                        receiver.requestRefreshFromPhone(force: true)
                    }
                }
            }
        )
    }

    private func failSyncReply(statusText: String, shouldRetry: Bool) {
        retireCurrentLease()
        syncStatusText = statusText
        if shouldRetry {
            scheduleRetryAfterCompletion()
        }
        finishWake(.cached)
        refreshHUDState()
    }

    private func dispatchSyncMessageBypassingThrottle(trigger: String = "retry") {
        guard !isDebugFixture, WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        if !session.isReachable {
            scheduleRetryAfterCompletion()
            refreshHUDState()
            return
        }
        sendSyncRequest(session: session, now: clock.now, allowAutoWait: false, trigger: trigger, reuseActiveReqId: false)
    }

    @discardableResult
    private func applyIncomingSummary(_ incoming: WatchSummary) -> Bool {
        let beforeAccepted = displayState.acceptedCount
        let prevSummary = summary
        let changed = displayState.receive(incoming)
        syncCounters()
        guard let latest = displayState.summary, displayState.acceptedCount > beforeAccepted else { return false }
        summary = latest
        if let encoded = try? JSONEncoder().encode(latest) {
            UserDefaults.standard.set(encoded, forKey: cacheKey)
        }
        if !latest.isDemo {
            saveWidgetSnapshot(from: latest)
        }
        if changed {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            if let cue = hapticPlanner.evaluateTransition(
                previous: prevSummary,
                next: latest,
                nowMs: nowMs,
                enabled: hapticsEnabled && presentationPhase != .resting,
                lastFiredMs: lastHapticFiredMs
            ) {
                lastHapticFiredMs = nowMs
                playHaptic(cue)
            }
            let deferCommit = (presentationPhase == .resting || presentationPhase == .waking)
            recomputeLifecycleAndRedraw(deferVisualCommit: deferCommit)
        }
        return true
    }

    private func syncCounters() {
        acceptedCount = displayState.acceptedCount
        ignoredDuplicateCount = displayState.ignoredDuplicateCount
        visualChangeCount = displayState.visualChangeCount
    }
}

extension WatchSessionReceiver: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let received = WatchSummary.fromApplicationContextDictionary(session.receivedApplicationContext)
        Task { @MainActor in
            if let incoming = received {
                self.applyIncomingSummary(incoming)
            }
            if activationState == .activated && self.isSceneActive {
                self.requestRefreshFromPhone(force: false)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        if let incoming = WatchSummary.fromApplicationContextDictionary(applicationContext) {
            Task { @MainActor in
                let accepted = self.applyIncomingSummary(incoming)
                if !self.isDebugFixture {
                    self.flightLog.log("ctx_rx", sid: self.watchSessionId, seq: incoming.seq, extra: "n=\(incoming.agents.count) acc=\(accepted ? 1 : 0)")
                }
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

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            if !self.isDebugFixture {
                self.flightLog.log("reach_change", sid: self.watchSessionId, reason: reachable ? "reachable" : "unreachable")
            }
            guard reachable, self.isSceneActive, self.pendingRefreshWhenReachable, !self.isRefreshingFromPhone else { return }
            self.dispatchSyncMessageBypassingThrottle()
        }
    }
}
