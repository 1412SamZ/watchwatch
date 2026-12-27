import CryptoKit
import Foundation
import Network
import Security
#if canImport(UIKit)
import UIKit
#endif
import UserNotifications
import WatchConnectivity
#if canImport(WatchWatchCore)
import WatchWatchCore
#endif

/// Thin iPhone transport/relay node.
/// Uses Happy Eyeballs staggered parallel racing (LAN / USB / Tailscale / Bonjour) with
/// pinned TLS SHA-256 verification, NWPathMonitor fast recovery, app-level ping/pong
/// dead-peer detection, zero-reinit resume, and dual-path WatchConnectivity delivery.
@MainActor
final class RelayService: NSObject, ObservableObject {
    static let shared = RelayService()

    @Published var host: String = "127.0.0.1"
    @Published var fallbackHostsText: String = ""
    @Published var portText: String = "\(WatchWatchProtocol.defaultPort)"
    @Published var useTLS: Bool = false
    @Published var pinnedFingerprintHex: String = ""
    @Published var activeHost: String = "127.0.0.1"
    @Published var activeChannelLabel: String = "本机回环"

    @Published var discoveredServices: [String] = []
    @Published var transportLabel: String = "待机"
    @Published var isConnected: Bool = false
    @Published var isSwitchingChannel: Bool = false
    @Published var lastError: String?

    @Published var appliedCount: Int = 0
    @Published var ignoredStaleCount: Int = 0
    @Published var physicalResumeCount: Int = 0
    @Published var sessionReinitCount: Int = 0
    @Published var falseReconnectCount: Int = 0
    @Published var watchPushCount: Int = 0
    @Published var alertSentCount: Int = 0

    @Published var watchPaired: Bool = false
    @Published var watchInstalled: Bool = false
    @Published var watchReachable: Bool = false
    @Published var latestSummary: WatchSummary?
    @Published var dataAgeLabel: String = "--"

    private enum RaceTarget {
        case host(String, NWEndpoint.Port)
        case bonjour(NWEndpoint, String)

        var displayHost: String {
            switch self {
            case .host(let h, _): return h
            case .bonjour(_, let name): return "Bonjour:\(name)"
            }
        }

        var channelLabel: String {
            switch self {
            case .host(let h, _): return RelayEndpointPlan.channelLabel(for: h)
            case .bonjour: return "Bonjour 局域网"
            }
        }

        var endpoint: NWEndpoint {
            switch self {
            case .host(let h, let port): return .hostPort(host: NWEndpoint.Host(h), port: port)
            case .bonjour(let ep, _): return ep
            }
        }

        var persistableHost: String? {
            switch self {
            case .host(let h, _): return h
            case .bonjour: return nil
            }
        }
    }

    private struct RaceAttempt {
        let conn: NWConnection
        let target: RaceTarget
        let timeoutTask: Task<Void, Never>
    }

    private let stateMachine = RelayStateMachine(silenceLimitSeconds: WatchWatchProtocol.defaultSilenceLimitSeconds)
    private var dedup = WatchNotificationDeduplicator()
    private let netQueue = DispatchQueue(label: "watchwatch.ios.relay")

    private var connection: NWConnection?
    private var browser: NWBrowser?
    private var pathMonitor: NWPathMonitor?
    private var discoveredEndpoints: [(name: String, endpoint: NWEndpoint)] = []
    private var lastPathSignature: String?

    private var raceAttempts: [ObjectIdentifier: RaceAttempt] = [:]
    private var raceLaunchTasks: [Task<Void, Never>] = []
    private var remainingLaunchesInWave = 0
    private var waveGeneration: UInt64 = 0

    private var receiveBuffer = Data()
    private var retryTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var pongTimeoutTask: Task<Void, Never>?
    private var lastInboundAt: Date = .distantPast
    private let monoClock = ContinuousClock()
    private var lastInboundMono: ContinuousClock.Instant?
    private var ageTimer: Timer?

    private var retryAttempt = 0
    private var userRequestedStop = false
    private var isAppInBackground = false

    private var bgGraceTaskID: UIBackgroundTaskIdentifier = .invalid
    private var bgGraceGeneration: UInt64 = 0
    private var bgGraceTask: Task<Void, Never>?
    private var bgRefreshTaskID: UIBackgroundTaskIdentifier = .invalid
    private var bgRefreshGeneration: UInt64 = 0
    private var streamWindowTask: Task<Void, Never>?
    private var activeStreamLeaseTask: Task<Void, Never>?
    private var isWatchStreamingInBackground = false
    private var refreshTimeoutTask: Task<Void, Never>?
    private var refreshQueue = WatchRefreshQueue()
    private var watchSessionGate = RelayWatchSessionGate()
    private let relayEpoch = String(UUID().uuidString.prefix(8))
    private var activeWatchHeartbeatSec: Int?
    private var negotiatedHeartbeatSec: Int?
    private var latestScanAgeSec: Int?
    private var latestScanOk: Bool?
    private var latestUpstreamGen: UInt64 = 0
    private var pinLoadBlockedByLock: Bool = false
    private var watchIdentityGuard = WatchIdentityGuard()
    private var pendingContextSummary: WatchSummary?
    private var contextRetryTask: Task<Void, Never>?
    private var contextRetryBudget = WatchContextRetryBudget()
    private var lastContextRetryAt: ContinuousClock.Instant?
    private let flightLog = FlightLog.appContainer(end: "ios")
    private let backgroundGraceSeconds: TimeInterval = 20.0
    private let watchRefreshTimeoutSeconds: TimeInterval = 6.0
    private let watchStreamWindowSeconds: TimeInterval = 18.0

    private let cacheKey = "watchwatch.relay.cached_summary"
    private let pinKeychainAccount = "watchwatch.tls.pin"
    private let hostKey = "watchwatch.relay.host"
    private let fallbackHostsKey = "watchwatch.relay.fallback_hosts"
    private let lastGoodHostKey = "watchwatch.relay.last_good_host"
    private let sessionIdKey = "watchwatch.relay.session_id"
    private let lastSeqKey = "watchwatch.relay.last_seq"
    private let lastNowMsKey = "watchwatch.relay.last_now_ms"
    private let lastReceivedAtKey = "watchwatch.relay.last_received_at"
    private let portKey = "watchwatch.relay.port"
    private let useTLSKey = "watchwatch.relay.use_tls"

    private var lastGoodHost: String?
    private var lastTransientError: String?

    var candidateHosts: [String] {
        RelayEndpointPlan.parse(primary: host, fallbackCSV: fallbackHostsText).hosts
    }

    override init() {
        super.init()
        loadCachedState()
        loadConnectionSettings()
        loadStoredPin()
        configureWatchConnectivity()
        requestNotificationPermission()
        startAgeTimer()
        startBonjourBrowser()
        startPathMonitor()

        #if canImport(UIKit)
        // Treat non-active launch or bounded backgroundTimeRemaining (iOS 27.2 headless Watch wake may keep
        // applicationState as `.active`) as background standby until `didBecomeActive` actually fires.
        isAppInBackground = (UIApplication.shared.applicationState != .active) || (bgRemainSec() != nil)
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleAppDidBecomeActive() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleAppDidEnterBackground() }
        }
        #endif
        flightLog.log("app_launch", bg: isEffectivelyInBackground, bgRem: bgRemainSec(), extra: useTLS ? "tls=1" : "tls=0")
        if isEffectivelyInBackground {
            transportLabel = "后台待命"
        } else {
            // Auto-connect to saved relay server on foreground launch via Happy Eyeballs racing.
            connect()
        }
    }

    private func loadConnectionSettings() {
        if let savedHost = UserDefaults.standard.string(forKey: hostKey), !savedHost.isEmpty {
            host = savedHost
        }
        if let savedFallback = UserDefaults.standard.string(forKey: fallbackHostsKey) {
            fallbackHostsText = savedFallback
        }
        if let savedGood = UserDefaults.standard.string(forKey: lastGoodHostKey), !savedGood.isEmpty {
            lastGoodHost = savedGood
        }
        if let savedPort = UserDefaults.standard.string(forKey: portKey), !savedPort.isEmpty {
            portText = savedPort
        }
        if UserDefaults.standard.object(forKey: useTLSKey) != nil {
            useTLS = UserDefaults.standard.bool(forKey: useTLSKey)
        }
    }

    private func saveConnectionSettings() {
        UserDefaults.standard.set(host, forKey: hostKey)
        UserDefaults.standard.set(fallbackHostsText, forKey: fallbackHostsKey)
        UserDefaults.standard.set(portText, forKey: portKey)
        UserDefaults.standard.set(useTLS, forKey: useTLSKey)
    }

    private func saveSessionProgress() {
        UserDefaults.standard.set(stateMachine.sessionId, forKey: sessionIdKey)
        UserDefaults.standard.set(stateMachine.lastSeq, forKey: lastSeqKey)
        UserDefaults.standard.set(stateMachine.lastNowMs, forKey: lastNowMsKey)
        if let dt = stateMachine.lastReceivedAt {
            UserDefaults.standard.set(dt.timeIntervalSince1970, forKey: lastReceivedAtKey)
        }
    }

    private func loadCachedState() {
        var cachedSummary: WatchSummary?
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode(WatchSummary.self, from: data) {
            cachedSummary = cached
            latestSummary = cached
            transportLabel = "先显示上次画面"
        }
        let savedSession = UserDefaults.standard.string(forKey: sessionIdKey)
        let savedSeq = UserDefaults.standard.integer(forKey: lastSeqKey)
        let savedNowMs = Int64(UserDefaults.standard.double(forKey: lastNowMsKey))
        let savedAtTs = UserDefaults.standard.double(forKey: lastReceivedAtKey)
        let savedAt = savedAtTs > 0 ? Date(timeIntervalSince1970: savedAtTs) : nil
        if savedSession != nil || cachedSummary != nil {
            stateMachine.restore(
                sessionId: savedSession ?? cachedSummary?.sessionId,
                lastSeq: max(savedSeq, cachedSummary?.seq ?? 0),
                lastNowMs: max(savedNowMs, cachedSummary?.nowMs ?? 0),
                receivedAt: savedAt,
                summary: cachedSummary
            )
            dataAgeLabel = stateMachine.ageLabel()
        }
    }

    private func saveCachedState(_ summary: WatchSummary) {
        if let data = try? JSONEncoder().encode(summary) {
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
    }

    private func bgRemainSec() -> Int? {
        #if canImport(UIKit)
        return WatchStreamPolicy.safeBackgroundRemainingSeconds(UIApplication.shared.backgroundTimeRemaining)
        #else
        return nil
        #endif
    }

    /// iOS 27.2 can leave `applicationState == .active` on headless Watch wakes without firing `didEnterBackground`;
    /// a finite `backgroundTimeRemaining` (0...3600s) reliably detects background execution budget.
    private var isEffectivelyInBackground: Bool {
        #if canImport(UIKit)
        return isAppInBackground || UIApplication.shared.applicationState == .background || bgRemainSec() != nil
        #else
        return isAppInBackground
        #endif
    }

    private func currentUpstreamAgeSec() -> Int? {
        guard isConnected, connection != nil, let lastInboundMono else { return nil }
        let d = lastInboundMono.duration(to: monoClock.now)
        let secs = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        return max(0, Int(min(3600.0, secs)))
    }

    private func debugLog(_ event: String, connectionId: ObjectIdentifier? = nil, closeReason: String? = nil, stopSource: String? = nil) {
        let bg = isEffectivelyInBackground
        let bgRem = bgRemainSec()
        flightLog.log(event, sid: watchSessionGate.activeSessionId, req: watchSessionGate.activeReqId > 0 ? watchSessionGate.activeReqId : nil, bg: bg, bgRem: bgRem, reason: closeReason ?? stopSource)
        #if DEBUG
        let connTag = connectionId.map { String(format: "%llx", UInt(bitPattern: $0) & 0xFFFF) } ?? (connection.map { String(format: "%llx", UInt(bitPattern: ObjectIdentifier($0)) & 0xFFFF) } ?? "none")
        let bgRemainText = bgRem.map { "\($0)s" } ?? "inf"
        print("[WW-Relay] \(event) conn=\(connTag) bg=\(bg) bgRem=\(bgRemainText) reason=\(closeReason ?? "-") stopSrc=\(stopSource ?? "-")")
        #endif
    }

    private func loadStoredPin() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: pinKeychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            pinLoadBlockedByLock = false
            if let data = result as? Data, let str = String(data: data, encoding: .utf8) {
                pinnedFingerprintHex = str
            }
        case errSecItemNotFound:
            pinLoadBlockedByLock = false
        case errSecInteractionNotAllowed:
            // Device is still before first unlock: preserve pairing state and never wipe pin.
            pinLoadBlockedByLock = true
            lastTransientError = "请先解锁手机"
            lastError = "请先解锁手机以读取配对信息"
            debugLog("keychain_locked", closeReason: "errSecInteractionNotAllowed")
        default:
            lastTransientError = "无法读取配对信息"
            debugLog("keychain_err", closeReason: "OSStatus:\(status)")
        }
    }

    func saveStoredPin(_ fingerprint: String) {
        let normalized = fingerprint.replacingOccurrences(of: ":", with: "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        pinnedFingerprintHex = normalized
        pinLoadBlockedByLock = false
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: pinKeychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
        guard !normalized.isEmpty else { return }
        var addQuery = query
        addQuery[kSecValueData as String] = Data(normalized.utf8)
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private func configureWatchConnectivity() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        refreshWatchFlags()
    }

    private func refreshWatchFlags() {
        guard WCSession.isSupported() else { return }
        let s = WCSession.default
        watchPaired = s.isPaired
        watchInstalled = s.isWatchAppInstalled
        watchReachable = s.isReachable
        let wasPendingUninstall = watchIdentityGuard.pendingUninstallVerification
        let dirPath = (s.isPaired && s.isWatchAppInstalled) ? (s.watchDirectoryURL?.path ?? "") : ""
        let decision = watchIdentityGuard.evaluate(
            isActivated: s.activationState == .activated,
            isPaired: s.isPaired,
            isWatchAppInstalled: s.isWatchAppInstalled,
            watchDirectoryPath: dirPath
        )
        switch decision {
        case .ignore:
            return
        case .ok:
            if s.isWatchAppInstalled && pendingContextSummary != nil {
                flushPendingContextIfReady(force: wasPendingUninstall)
            }
        case .pendingUninstall:
            // Do NOT retire active Watch session on a transient/stuck `isWatchAppInstalled == false` reading
            // (observed on iOS 27.2 right after Watch becomes unreachable while Watch RPC remains alive).
            if !wasPendingUninstall {
                flightLog.log(
                    "watch_install_suspect",
                    sid: watchSessionGate.activeSessionId,
                    req: watchSessionGate.activeReqId > 0 ? watchSessionGate.activeReqId : nil,
                    bg: isEffectivelyInBackground,
                    reason: "inst=0",
                    extra: "paired=\(s.isPaired ? 1 : 0) r=\(s.isReachable ? 1 : 0)"
                )
            }
        case .retire(let reason):
            handlePairedWatchChanged(reason: reason)
        }
    }

    private func handlePairedWatchChanged(reason: String) {
        clearPendingContextRetry()
        let oldSession = watchSessionGate.activeSessionId
        let oldReq = watchSessionGate.activeReqId
        watchSessionGate.retireCurrentSession()
        activeStreamLeaseTask?.cancel()
        activeStreamLeaseTask = nil
        activeWatchHeartbeatSec = nil
        negotiatedHeartbeatSec = nil
        latestScanAgeSec = nil
        latestScanOk = nil
        if !refreshQueue.isEmpty {
            refreshTimeoutTask?.cancel()
            refreshTimeoutTask = nil
            _ = refreshQueue.complete(
                status: .ignored,
                summary: nil,
                watchSessionId: oldSession,
                reqId: oldReq > 0 ? oldReq : nil,
                effectiveHbSec: nil,
                relayEpoch: relayEpoch
            )
        }
        if isConnected, connection != nil, !isEffectivelyInBackground {
            sendResumeFrame()
        }
        stopWatchStreamWindow(tearDownIfBackground: true, forceDropGrace: true)
        debugLog("paired_watch_changed", closeReason: reason, stopSource: "watch_switch")
    }

    private func requestNotificationPermission() {
        Self.requestNotifications()
    }

    nonisolated private static func requestNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func startAgeTimer() {
        ageTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.dataAgeLabel = self.stateMachine.ageLabel()
                self.refreshWatchFlags()
            }
        }
    }

    private func startBonjourBrowser() {
        browser = Self.makeBonjourBrowser(queue: netQueue, service: self)
    }

    nonisolated private static func makeBonjourBrowser(queue: DispatchQueue, service: RelayService) -> NWBrowser {
        let params = NWParameters.tcp
        let browser = NWBrowser(for: .bonjour(type: WatchWatchProtocol.bonjourType, domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak service] results, _ in
            let entries = results.compactMap { result -> (String, NWEndpoint)? in
                if case .service(let name, _, _, _) = result.endpoint {
                    return (name, result.endpoint)
                }
                return nil
            }.sorted { $0.0 < $1.0 }
            Task { @MainActor [weak service] in
                guard let service else { return }
                let hadNone = service.discoveredEndpoints.isEmpty
                service.discoveredEndpoints = entries
                service.discoveredServices = entries.map(\.0)
                // If disconnected and a pinned-TLS Bonjour peer suddenly appears, race immediately.
                if hadNone && !entries.isEmpty && !service.isConnected && !service.isEffectivelyInBackground && !service.userRequestedStop && service.useTLS && !service.pinnedFingerprintHex.isEmpty {
                    service.retryAttempt = 0
                    service.connect(advanceEndpoint: false)
                }
            }
        }
        browser.start(queue: queue)
        return browser
    }

    private func startPathMonitor() {
        pathMonitor = Self.makePathMonitor(queue: netQueue, service: self)
    }

    nonisolated private static func makePathMonitor(queue: DispatchQueue, service: RelayService) -> NWPathMonitor {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak service] path in
            let sig = "\(path.status)|w=\(path.usesInterfaceType(.wifi))|c=\(path.usesInterfaceType(.cellular))|e=\(path.usesInterfaceType(.wiredEthernet))"
            let satisfied = (path.status == .satisfied)
            Task { @MainActor [weak service] in
                guard let service else { return }
                let changed = (service.lastPathSignature != sig)
                service.lastPathSignature = sig
                guard changed, satisfied, !service.isEffectivelyInBackground, !service.userRequestedStop else { return }
                if !service.isConnected {
                    service.retryAttempt = 0
                    service.connect(advanceEndpoint: false)
                } else {
                    service.sendPingProbe(timeoutSeconds: 3.0)
                }
            }
        }
        monitor.start(queue: queue)
        return monitor
    }

    private func buildRaceTargets(port: NWEndpoint.Port) -> [RaceTarget] {
        let plan = RelayEndpointPlan.parse(primary: host, fallbackCSV: fallbackHostsText)
        let ordered = plan.orderedForRace(preferring: lastGoodHost)
        var targets: [RaceTarget] = ordered.map { .host($0, port) }
        // Add Bonjour .service endpoints ONLY when strict SHA-256 TLS pinning is active.
        if useTLS && !pinnedFingerprintHex.isEmpty {
            for entry in discoveredEndpoints {
                targets.append(.bonjour(entry.endpoint, entry.name))
            }
        }
        return targets
    }

    private func cancelActiveRace() {
        for task in raceLaunchTasks { task.cancel() }
        raceLaunchTasks.removeAll()
        remainingLaunchesInWave = 0
        for (_, attempt) in raceAttempts {
            attempt.timeoutTask.cancel()
            attempt.conn.stateUpdateHandler = nil
            attempt.conn.viabilityUpdateHandler = nil
            attempt.conn.betterPathUpdateHandler = nil
            attempt.conn.cancel()
        }
        raceAttempts.removeAll()
    }

    private func cancelWinningConnection() {
        pingTask?.cancel()
        pingTask = nil
        pongTimeoutTask?.cancel()
        pongTimeoutTask = nil
        if let old = connection {
            old.stateUpdateHandler = nil
            old.viabilityUpdateHandler = nil
            old.betterPathUpdateHandler = nil
            old.cancel()
            connection = nil
        }
    }

    private func makeConnectionParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.connectionTimeout = Int(WatchWatchProtocol.connectAttemptTimeoutSeconds)

        if useTLS {
            let expectedPin = pinnedFingerprintHex.replacingOccurrences(of: ":", with: "").lowercased()
            let tls = Self.makeTLSOptions(expectedPin: expectedPin, queue: netQueue)
            return NWParameters(tls: tls, tcp: tcp)
        }
        return NWParameters(tls: nil, tcp: tcp)
    }

    func connect(advanceEndpoint: Bool = false) {
        _ = advanceEndpoint
        userRequestedStop = false
        retryTask?.cancel()
        retryTask = nil
        cancelActiveRace()
        cancelWinningConnection()
        isConnected = false
        receiveBuffer.removeAll(keepingCapacity: true)

        guard let portNum = UInt16(portText), let port = NWEndpoint.Port(rawValue: portNum) else {
            lastError = "端口无效"
            if !refreshQueue.isEmpty {
                completePendingRefreshes(with: latestSummary, status: .invalidConfig)
            }
            return
        }
        if useTLS && pinnedFingerprintHex.isEmpty && pinLoadBlockedByLock {
            loadStoredPin()
        }
        if useTLS && pinnedFingerprintHex.isEmpty && pinLoadBlockedByLock {
            lastError = "请先解锁手机以读取配对信息"
            transportLabel = "等待解锁"
            if !refreshQueue.isEmpty {
                completePendingRefreshes(with: latestSummary, status: .offline)
            }
            return
        }
        saveConnectionSettings()

        let targets = buildRaceTargets(port: port)
        guard !targets.isEmpty else {
            lastError = "未配置主机地址"
            if !refreshQueue.isEmpty {
                completePendingRefreshes(with: latestSummary, status: .invalidConfig)
            }
            return
        }

        waveGeneration &+= 1
        let gen = waveGeneration
        lastTransientError = nil
        isSwitchingChannel = targets.count > 1
        activeHost = targets[0].displayHost
        activeChannelLabel = targets[0].channelLabel
        transportLabel = latestSummary == nil
            ? (targets.count > 1 ? "并发竞速建连（\(targets.count) 路）" : "连接中（\(activeChannelLabel)）")
            : "后台静默续传（竞速 \(targets.count) 路）"

        // Happy Eyeballs: launch candidate 0 immediately; stagger backups by 150ms each.
        remainingLaunchesInWave = targets.count
        for (idx, target) in targets.enumerated() {
            if idx == 0 {
                launchCandidate(target, generation: gen)
            } else {
                let delay = WatchWatchProtocol.happyEyeballsStaggerSeconds * Double(idx)
                let task = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let self, self.waveGeneration == gen, !self.isConnected else { return }
                    self.launchCandidate(target, generation: gen)
                }
                raceLaunchTasks.append(task)
            }
        }
    }

    private func launchCandidate(_ target: RaceTarget, generation: UInt64) {
        guard waveGeneration == generation, !isConnected else { return }
        if remainingLaunchesInWave > 0 { remainingLaunchesInWave -= 1 }

        let params = makeConnectionParameters()
        let conn = NWConnection(to: target.endpoint, using: params)
        let id = ObjectIdentifier(conn)
        let timeoutTask = Task { @MainActor [weak self, weak conn] in
            try? await Task.sleep(for: .seconds(WatchWatchProtocol.connectAttemptTimeoutSeconds))
            guard !Task.isCancelled, let self, let conn else { return }
            self.failCandidate(id: ObjectIdentifier(conn), generation: generation, errorText: "\(target.displayHost) 连接超时")
        }
        raceAttempts[id] = RaceAttempt(conn: conn, target: target, timeoutTask: timeoutTask)
        Self.startCandidateConnection(conn, id: id, generation: generation, queue: netQueue, service: self)
    }

    nonisolated private static func makeTLSOptions(expectedPin: String, queue: DispatchQueue) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                  let leaf = chain.first else {
                complete(false)
                return
            }
            let certData = SecCertificateCopyData(leaf) as Data
            let digest = SHA256.hash(data: certData).map { String(format: "%02x", $0) }.joined()
            let ok = !expectedPin.isEmpty && digest == expectedPin
            complete(ok)
        }, queue)
        return tls
    }

    nonisolated private static func startCandidateConnection(_ conn: NWConnection, id: ObjectIdentifier, generation: UInt64, queue: DispatchQueue, service: RelayService) {
        conn.stateUpdateHandler = { [weak service] state in
            Task { @MainActor [weak service] in
                service?.handleConnectionState(state, id: id, generation: generation)
            }
        }
        conn.viabilityUpdateHandler = { [weak service] isViable in
            Task { @MainActor [weak service] in
                guard let service, let active = service.connection, ObjectIdentifier(active) == id else { return }
                if !isViable {
                    service.sendPingProbe(timeoutSeconds: 3.0)
                }
            }
        }
        conn.betterPathUpdateHandler = { [weak service] hasBetter in
            Task { @MainActor [weak service] in
                guard let service, let active = service.connection, ObjectIdentifier(active) == id, hasBetter else { return }
                service.sendPingProbe(timeoutSeconds: 3.0)
            }
        }
        conn.start(queue: queue)
    }

    func handleAppDidBecomeActive() {
        let wasBg = isAppInBackground
        isAppInBackground = false
        if wasBg {
            flightLog.log("app_active", bg: false, extra: isConnected ? "conn=1" : "conn=0")
        }
        cancelBackgroundGrace()
        stopWatchStreamWindow(tearDownIfBackground: false)
        dataAgeLabel = stateMachine.ageLabel()
        refreshWatchFlags()
        flushPendingContextIfReady(force: false)
        if pinLoadBlockedByLock {
            loadStoredPin()
        }
        if userRequestedStop { return }
        if !isConnected {
            retryAttempt = 0
            connect(advanceEndpoint: false)
        } else {
            startPingLoop()
            sendPingProbe(timeoutSeconds: 3.0)
        }
    }

    func handleAppDidEnterBackground() {
        let wasFg = !isAppInBackground
        isAppInBackground = true
        if wasFg {
            flightLog.log("app_bg", bg: true, bgRem: bgRemainSec(), extra: refreshQueue.isEmpty ? "q=0" : "q=\(refreshQueue.count)")
        }
        retryTask?.cancel()
        retryTask = nil
        cancelBackgroundGrace()

        if !refreshQueue.isEmpty {
            beginRefreshBackgroundTaskIfNeeded()
            #if canImport(UIKit)
            if bgRefreshTaskID != .invalid {
                // Skip grace so ownership stays with the Watch-driven 18s streaming task.
                return
            }
            #endif
        }

        let graceGen = bgGraceGeneration
        #if canImport(UIKit)
        bgGraceTaskID = Self.beginBackgroundTask(
            name: "watchwatch.bg.grace",
            generation: graceGen,
            service: self,
            isRefresh: false
        )
        #endif
        bgGraceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(self?.backgroundGraceSeconds ?? 20.0))
            guard !Task.isCancelled, let self, self.isAppInBackground, self.bgGraceGeneration == graceGen else { return }
            self.suspendTransportForBackground(fromExpiration: false)
        }
        #if canImport(UIKit)
        if bgGraceTaskID == .invalid && bgRefreshTaskID == .invalid {
            suspendTransportForBackground(fromExpiration: true)
        }
        #endif
    }

    private func cancelBackgroundGrace() {
        bgGraceGeneration &+= 1
        bgGraceTask?.cancel()
        bgGraceTask = nil
        #if canImport(UIKit)
        if bgGraceTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bgGraceTaskID)
            bgGraceTaskID = .invalid
        }
        #endif
    }

    private func suspendTransportForBackground(fromExpiration: Bool = false) {
        cancelBackgroundGrace()
        guard isEffectivelyInBackground else { return }
        if !refreshQueue.isEmpty {
            if !fromExpiration {
                beginRefreshBackgroundTaskIfNeeded()
                #if canImport(UIKit)
                if bgRefreshTaskID != .invalid {
                    return
                }
                #else
                return
                #endif
            }
            // No background execution time remains; reply & tear down transport immediately.
            completePendingRefreshes(with: latestSummary, status: .timeout)
            return
        }
        retryTask?.cancel()
        retryTask = nil
        retireActiveWatchStream()
        cancelActiveRace()
        cancelWinningConnection()
        isConnected = false
        isSwitchingChannel = false
        transportLabel = "已休眠，保留上次画面"
    }

    private func beginRefreshBackgroundTaskIfNeeded() {
        #if canImport(UIKit)
        guard isEffectivelyInBackground, bgRefreshTaskID == .invalid else { return }
        bgRefreshGeneration &+= 1
        let refreshGen = bgRefreshGeneration
        bgRefreshTaskID = Self.beginBackgroundTask(
            name: "watchwatch.wc.refresh",
            generation: refreshGen,
            service: self,
            isRefresh: true
        )
        #endif
    }

    #if canImport(UIKit)
    nonisolated private static func beginBackgroundTask(
        name: String,
        generation: UInt64,
        service: RelayService,
        isRefresh: Bool
    ) -> UIBackgroundTaskIdentifier {
        // UIKit requires `endBackgroundTask` to run synchronously before the expiration handler returns.
        UIApplication.shared.beginBackgroundTask(withName: name) { [weak service] in
            let cleanup: @MainActor () -> Void = { [weak service] in
                guard let service else { return }
                if isRefresh {
                    guard service.bgRefreshGeneration == generation, service.bgRefreshTaskID != .invalid else { return }
                    service.debugLog("bg_task_expired", closeReason: "bg_refresh_expired", stopSource: "bg_task_expired")
                    service.completePendingRefreshes(with: service.latestSummary, status: .timeout)
                } else {
                    guard service.bgGraceGeneration == generation, service.bgGraceTaskID != .invalid else { return }
                    service.debugLog("bg_grace_expired", closeReason: "bg_grace_expired", stopSource: "bg_task_expired")
                    service.suspendTransportForBackground(fromExpiration: true)
                }
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { cleanup() }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { cleanup() }
                }
            }
        }
    }
    #endif

    private func endRefreshBackgroundTaskIfNeeded() {
        bgRefreshGeneration &+= 1
        streamWindowTask?.cancel()
        streamWindowTask = nil
        isWatchStreamingInBackground = false
        #if canImport(UIKit)
        if bgRefreshTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bgRefreshTaskID)
            bgRefreshTaskID = .invalid
        }
        #endif
    }

    private func retireActiveWatchStream() {
        activeStreamLeaseTask?.cancel()
        activeStreamLeaseTask = nil
        watchSessionGate.deactivateLease()
        activeWatchHeartbeatSec = nil
        negotiatedHeartbeatSec = nil
        latestScanAgeSec = nil
        latestScanOk = nil
    }

    private func startIndependentStreamLeaseIfNeeded(sessionId: String, reqId: UInt64) {
        guard activeStreamLeaseTask == nil else { return }
        activeStreamLeaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(self?.watchStreamWindowSeconds ?? 18.0))
            guard !Task.isCancelled, let self, self.watchSessionGate.matchesActive(sessionId: sessionId, reqId: reqId) else { return }
            self.activeStreamLeaseTask = nil
            self.debugLog("lease_expired", closeReason: "18s_window", stopSource: "lease_expired")
            // Fixed 18s lease expired: deactivate lease and stop upstream heartbeats;
            // Watch's next `sync` receives `.stopped` and rotates cleanly with `req_id + 1`.
            self.retireActiveWatchStream()
            if self.isEffectivelyInBackground {
                self.stopWatchStreamWindow(tearDownIfBackground: true)
            } else if self.isConnected, self.connection != nil {
                self.sendResumeFrame()
            }
        }
    }

    private func startWatchStreamWindowIfBackgrounded() {
        guard isEffectivelyInBackground, bgGraceTaskID == .invalid else { return }
        guard !isWatchStreamingInBackground else { return }
        guard let sessionId = watchSessionGate.activeSessionId, watchSessionGate.isLeaseActive else { return }
        let reqId = watchSessionGate.activeReqId
        #if canImport(UIKit)
        guard bgRefreshTaskID != .invalid else {
            stopWatchStreamWindow(tearDownIfBackground: true)
            return
        }
        #endif
        isWatchStreamingInBackground = true
        let gen = bgRefreshGeneration
        streamWindowTask?.cancel()
        streamWindowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(self?.watchStreamWindowSeconds ?? 18.0))
            guard !Task.isCancelled, let self, self.bgRefreshGeneration == gen else { return }
            if self.watchSessionGate.matchesActive(sessionId: sessionId, reqId: reqId) {
                self.debugLog("bg_stream_expired", closeReason: "18s_bg_window", stopSource: "lease_expired")
            }
            self.stopWatchStreamWindow(tearDownIfBackground: true)
        }
        transportLabel = "正在为手表更新（\(activeChannelLabel)）"
    }

    func handleWatchStopRequest(replyBox: WatchReplyBox? = nil, watchSessionId: String? = nil, reqId: UInt64? = nil) {
        let stoppedSession: String
        let stoppedReqId: UInt64
        switch watchSessionGate.evaluateStop(sessionId: watchSessionId, reqId: reqId) {
        case .ignore:
            replyBox?.reply(WatchRefreshProtocol.makeReply(
                status: .ignored,
                summary: nil,
                watchSessionId: watchSessionId,
                reqId: reqId,
                relayEpoch: relayEpoch
            ))
            return
        case .preStopped(let sid, let rid):
            watchIdentityGuard.confirmWatchAlive()
            debugLog("watch_prestop", closeReason: "cross_session", stopSource: "watch_stop")
            replyBox?.reply(WatchRefreshProtocol.makeReply(
                status: .stopped,
                summary: nil,
                watchSessionId: sid,
                reqId: rid,
                effectiveHbSec: nil,
                relayEpoch: relayEpoch
            ))
            return
        case .stop(let sid, let rid):
            watchIdentityGuard.confirmWatchAlive()
            stoppedSession = sid
            stoppedReqId = rid
        }
        debugLog("watch_stop", closeReason: "watch_inactive", stopSource: "watch_stop")
        retireActiveWatchStream()
        if isConnected, connection != nil, !isEffectivelyInBackground {
            sendResumeFrame()
        }
        if !refreshQueue.isEmpty {
            _ = refreshQueue.complete(
                status: .stopped,
                summary: latestSummary,
                watchSessionId: stoppedSession,
                reqId: stoppedReqId,
                effectiveHbSec: nil,
                relayEpoch: relayEpoch
            )
        }
        stopWatchStreamWindow(tearDownIfBackground: true, forceDropGrace: true)
        replyBox?.reply(WatchRefreshProtocol.makeReply(
            status: .stopped,
            summary: nil,
            watchSessionId: stoppedSession,
            reqId: stoppedReqId,
            effectiveHbSec: nil,
            relayEpoch: relayEpoch
        ))
    }

    private func stopWatchStreamWindow(tearDownIfBackground: Bool, forceDropGrace: Bool = false) {
        streamWindowTask?.cancel()
        streamWindowTask = nil
        isWatchStreamingInBackground = false
        if tearDownIfBackground && isEffectivelyInBackground {
            let sid = watchSessionGate.activeSessionId
            let rid = watchSessionGate.activeReqId > 0 ? watchSessionGate.activeReqId : nil
            if !refreshQueue.isEmpty {
                _ = refreshQueue.complete(
                    status: .timeout,
                    summary: latestSummary,
                    watchSessionId: sid,
                    reqId: rid,
                    effectiveHbSec: nil,
                    relayEpoch: relayEpoch
                )
            }
            refreshTimeoutTask?.cancel()
            refreshTimeoutTask = nil
            if forceDropGrace {
                cancelBackgroundGrace()
            }
            if bgGraceTaskID == .invalid {
                debugLog("bg_teardown", closeReason: "stream_window_end", stopSource: forceDropGrace ? "watch_stop" : "bg_teardown")
                retireActiveWatchStream()
                cancelActiveRace()
                cancelWinningConnection()
                isConnected = false
                isSwitchingChannel = false
                transportLabel = "已休眠，保留上次画面"
            }
        }
        endRefreshBackgroundTaskIfNeeded()
    }

    /// Unified Watch -> iPhone `sync` RPC.
    /// - New `req_id` (wake / manual / mode change / post-`.stopped` renewal): opens or resumes the TLS stream
    ///   for `watchStreamWindowSeconds` (18s) and waits for a fresh server frame + heartbeat negotiation.
    /// - Reused active `req_id` (periodic Balanced `sync`): zero-reconnect in-memory snapshot +
    ///   `upstream_age_sec` + `upstream_gen` + `scan_ok` reply.
    func handleWatchSyncRequest(replyBox: WatchReplyBox, watchSessionId: String? = nil, reqId: UInt64? = nil, heartbeatSec: Int? = nil) {
        if userRequestedStop {
            replyBox.reply(WatchRefreshProtocol.makeReply(
                status: .unpaired,
                summary: nil,
                watchSessionId: watchSessionId,
                reqId: reqId,
                effectiveHbSec: nil,
                relayEpoch: relayEpoch
            ))
            return
        }

        let prevSession = watchSessionGate.activeSessionId
        let prevReqId = watchSessionGate.activeReqId
        let bg = isEffectivelyInBackground
        let decision = watchSessionGate.evaluateRefresh(sessionId: watchSessionId, reqId: reqId)
        let decTag: String = {
            switch decision {
            case .accept(let sup): return sup ? "accept_sup" : "accept"
            case .idempotent: return "idempotent"
            case .ignore: return "ignore"
            }
        }()
        flightLog.log("sync_rx", sid: watchSessionId, req: reqId, hb: heartbeatSec, bg: bg, bgRem: bgRemainSec(), reason: decTag)
        switch decision {
        case .ignore:
            let expiredActive = (watchSessionId == watchSessionGate.activeSessionId
                && reqId == watchSessionGate.activeReqId
                && !watchSessionGate.isLeaseActive)
            replyBox.reply(WatchRefreshProtocol.makeReply(
                status: expiredActive ? .stopped : .ignored,
                summary: nil,
                watchSessionId: watchSessionId,
                reqId: reqId,
                relayEpoch: relayEpoch
            ))
            return
        case .idempotent:
            watchIdentityGuard.confirmWatchAlive()
            flushPendingContextIfReady(force: false)
            let live = isConnected && connection != nil && activeStreamLeaseTask != nil
            guard refreshQueue.isEmpty else {
                replyBox.reply(WatchRefreshProtocol.makeReply(
                    status: .ignored,
                    summary: nil,
                    watchSessionId: watchSessionId,
                    reqId: reqId,
                    relayEpoch: relayEpoch
                ))
                return
            }
            let status: WatchRefreshStatus = live ? .live : .dropped
            let upstreamAge = live ? currentUpstreamAgeSec() : nil
            let gen = (live && latestUpstreamGen > 0) ? latestUpstreamGen : nil
            flightLog.log("sync_reply", sid: watchSessionId, req: reqId, seq: live ? latestSummary?.seq : nil, hb: live ? negotiatedHeartbeatSec : nil, scanOk: live ? latestScanOk : nil, bg: bg, bgRem: bgRemainSec(), reason: "idem_\(status.rawValue)", extra: upstreamAge.map { "up=\($0)s g=\(latestUpstreamGen)" })
            replyBox.reply(WatchRefreshProtocol.makeReply(
                status: status,
                summary: live ? latestSummary : nil,
                watchSessionId: watchSessionId,
                reqId: reqId,
                effectiveHbSec: live ? negotiatedHeartbeatSec : nil,
                lastScanAgeSec: live ? latestScanAgeSec : nil,
                scanOk: live ? latestScanOk : nil,
                upstreamAgeSec: upstreamAge,
                upstreamGen: gen,
                relayEpoch: relayEpoch
            ))
            return
        case .accept(let supersedePrevious):
            watchIdentityGuard.confirmWatchAlive()
            flushPendingContextIfReady(force: false)
            if supersedePrevious {
                activeStreamLeaseTask?.cancel()
                activeStreamLeaseTask = nil
                if !refreshQueue.isEmpty {
                    refreshTimeoutTask?.cancel()
                    refreshTimeoutTask = nil
                    _ = refreshQueue.complete(
                        status: .ignored,
                        summary: nil,
                        watchSessionId: prevSession,
                        reqId: prevReqId > 0 ? prevReqId : nil,
                        effectiveHbSec: nil,
                        relayEpoch: relayEpoch
                    )
                }
            }
        }

        negotiatedHeartbeatSec = nil
        latestScanAgeSec = nil
        latestScanOk = nil
        activeWatchHeartbeatSec = WatchSyncMode.clampHeartbeatSec(heartbeatSec)

        if bg && isWatchStreamingInBackground {
            // Rotate to a freshly bounded background task once per Watch-initiated 18s window.
            endRefreshBackgroundTaskIfNeeded()
        }
        beginRefreshBackgroundTaskIfNeeded()
        #if canImport(UIKit)
        if bg {
            if bgRefreshTaskID == .invalid && bgGraceTaskID == .invalid {
                let sid = watchSessionGate.activeSessionId
                let rid = watchSessionGate.activeReqId > 0 ? watchSessionGate.activeReqId : nil
                replyBox.reply(WatchRefreshProtocol.makeReply(
                    status: .timeout,
                    summary: latestSummary,
                    watchSessionId: sid,
                    reqId: rid,
                    effectiveHbSec: nil,
                    relayEpoch: relayEpoch
                ))
                completePendingRefreshes(with: latestSummary, status: .timeout)
                return
            }
            if bgRefreshTaskID != .invalid && bgGraceTaskID != .invalid {
                cancelBackgroundGrace()
            }
        }
        #endif
        let waveToken = refreshQueue.enqueue(replyBox)
        refreshTimeoutTask?.cancel()
        refreshTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(self?.watchRefreshTimeoutSeconds ?? 6.0))
            guard !Task.isCancelled, let self else { return }
            let sid = self.watchSessionGate.activeSessionId
            let rid = self.watchSessionGate.activeReqId > 0 ? self.watchSessionGate.activeReqId : nil
            if self.refreshQueue.completeIfCurrent(
                token: waveToken,
                status: .timeout,
                summary: self.latestSummary,
                watchSessionId: sid,
                reqId: rid,
                effectiveHbSec: nil,
                relayEpoch: self.relayEpoch
            ) {
                self.debugLog("refresh_timeout", closeReason: "6s_timeout", stopSource: "refresh_timeout")
                self.retireActiveWatchStream()
                if !self.isEffectivelyInBackground, self.isConnected, self.connection != nil {
                    self.sendResumeFrame()
                }
                self.finalizeRefreshTransportIfBackgrounded(keepStreamAlive: false)
            }
        }

        if isConnected, connection != nil {
            sendResumeFrame()
        } else if raceAttempts.isEmpty && remainingLaunchesInWave == 0 {
            connect(advanceEndpoint: false)
        }
    }

    private func completePendingRefreshes(with summary: WatchSummary?, status: WatchRefreshStatus) {
        refreshTimeoutTask?.cancel()
        refreshTimeoutTask = nil
        let isLive = (status == .live)
        let sid = watchSessionGate.activeSessionId
        let rid = watchSessionGate.activeReqId > 0 ? watchSessionGate.activeReqId : nil
        let hb = isLive ? negotiatedHeartbeatSec : nil
        let scanAge = isLive ? latestScanAgeSec : nil
        let scanOk = isLive ? latestScanOk : nil
        let upstreamAge = isLive ? currentUpstreamAgeSec() : nil
        let gen = (isLive && latestUpstreamGen > 0) ? latestUpstreamGen : nil
        if !isLive {
            retireActiveWatchStream()
        } else if let sid, let rid {
            startIndependentStreamLeaseIfNeeded(sessionId: sid, reqId: rid)
        }
        _ = refreshQueue.complete(
            status: status,
            summary: summary,
            watchSessionId: sid,
            reqId: rid,
            effectiveHbSec: hb,
            lastScanAgeSec: scanAge,
            scanOk: scanOk,
            upstreamAgeSec: upstreamAge,
            upstreamGen: gen,
            relayEpoch: relayEpoch
        )
        flightLog.log("sync_reply", sid: sid, req: rid, seq: summary?.seq, hb: hb, scanOk: scanOk, bg: isEffectivelyInBackground, bgRem: bgRemainSec(), reason: status.rawValue, extra: upstreamAge.map { "up=\($0)s g=\(latestUpstreamGen)" })
        finalizeRefreshTransportIfBackgrounded(keepStreamAlive: isLive)
    }

    private func finalizeRefreshTransportIfBackgrounded(keepStreamAlive: Bool) {
        refreshTimeoutTask?.cancel()
        refreshTimeoutTask = nil
        if isEffectivelyInBackground && bgGraceTaskID == .invalid {
            if keepStreamAlive {
                startWatchStreamWindowIfBackgrounded()
                return
            }
            stopWatchStreamWindow(tearDownIfBackground: true)
            return
        }
        endRefreshBackgroundTaskIfNeeded()
    }

    private func handleConnectionState(_ state: NWConnection.State, id: ObjectIdentifier, generation: UInt64) {
        guard generation == waveGeneration else { return }

        if let active = connection, ObjectIdentifier(active) == id {
            switch state {
            case .failed(let err):
                handleActiveDrop(errorText: "\(activeHost): \(err.localizedDescription)", expectedConnectionId: id, stopSource: "conn_failed")
            case .waiting(let err):
                lastTransientError = "\(activeHost): \(err.localizedDescription)"
                sendPingProbe(timeoutSeconds: 3.0)
            case .cancelled:
                if !userRequestedStop {
                    handleActiveDrop(errorText: lastTransientError ?? "\(activeHost): 连接已断开", expectedConnectionId: id, stopSource: "conn_cancelled")
                }
            default:
                break
            }
            return
        }

        // Otherwise this event belongs to an active Happy Eyeballs racing candidate.
        guard raceAttempts[id] != nil else { return }
        switch state {
        case .ready:
            promoteWinningCandidate(id: id, generation: generation)
        case .waiting(let err):
            // Briefly transient on Wi-Fi wake / Tailscale VPN setup; let the 4s candidate timeout bound it.
            lastTransientError = "\(raceAttempts[id]?.target.displayHost ?? ""): \(err.localizedDescription)"
        case .failed(let err):
            failCandidate(id: id, generation: generation, errorText: "\(raceAttempts[id]?.target.displayHost ?? ""): \(err.localizedDescription)")
        case .cancelled:
            failCandidate(id: id, generation: generation, errorText: nil)
        default:
            break
        }
    }

    private func promoteWinningCandidate(id: ObjectIdentifier, generation: UInt64) {
        guard generation == waveGeneration, let winner = raceAttempts.removeValue(forKey: id) else { return }
        winner.timeoutTask.cancel()
        cancelActiveRace() // immediately abort slower candidates & pending stagger launches

        connection = winner.conn
        activeHost = winner.target.displayHost
        activeChannelLabel = winner.target.channelLabel
        if let persisted = winner.target.persistableHost {
            lastGoodHost = persisted
            UserDefaults.standard.set(persisted, forKey: lastGoodHostKey)
        }
        isConnected = true
        isSwitchingChannel = false
        lastTransientError = nil
        lastError = nil
        lastInboundAt = Date()
        lastInboundMono = monoClock.now
        flightLog.log("conn_ready", bg: isEffectivelyInBackground, bgRem: bgRemainSec(), extra: useTLS ? "tls=1" : "tls=0")
        transportLabel = "已连接 · \(activeChannelLabel)"

        sendResumeFrame()
        startReceiving()
        startPingLoop()
    }

    private func failCandidate(id: ObjectIdentifier, generation: UInt64, errorText: String?) {
        guard generation == waveGeneration, let attempt = raceAttempts.removeValue(forKey: id) else { return }
        attempt.timeoutTask.cancel()
        attempt.conn.stateUpdateHandler = nil
        attempt.conn.viabilityUpdateHandler = nil
        attempt.conn.betterPathUpdateHandler = nil
        attempt.conn.cancel()

        if let errorText, !errorText.isEmpty {
            lastTransientError = errorText
        }

        // Only record a drop & enter backoff once EVERY candidate in the race wave has failed.
        if !isConnected && raceAttempts.isEmpty && remainingLaunchesInWave == 0 {
            flightLog.log("race_fail", bg: isEffectivelyInBackground, bgRem: bgRemainSec(), reason: "all_candidates_failed")
            if !refreshQueue.isEmpty {
                completePendingRefreshes(with: latestSummary, status: .offline)
            }
            if !isEffectivelyInBackground {
                scheduleBackoffReconnect(errorText: lastTransientError)
            }
        }
    }

    private func handleActiveDrop(errorText: String, expectedConnectionId: ObjectIdentifier? = nil, stopSource: String = "error") {
        let activeId = connection.map { ObjectIdentifier($0) }
        if let expectedConnectionId, activeId != expectedConnectionId {
            return
        }
        debugLog("active_drop", connectionId: activeId, closeReason: stopSource, stopSource: stopSource)
        cancelWinningConnection()
        isConnected = false
        negotiatedHeartbeatSec = nil
        latestScanAgeSec = nil
        latestScanOk = nil
        lastTransientError = errorText
        if !refreshQueue.isEmpty {
            completePendingRefreshes(with: latestSummary, status: .offline)
            if isEffectivelyInBackground { return }
        }
        if isEffectivelyInBackground && isWatchStreamingInBackground {
            retireActiveWatchStream()
            stopWatchStreamWindow(tearDownIfBackground: true)
            return
        }
        if watchSessionGate.hasActiveLease {
            retireActiveWatchStream()
        }
        guard !userRequestedStop, !isEffectivelyInBackground else { return }
        scheduleBackoffReconnect(errorText: errorText)
    }

    private func scheduleBackoffReconnect(errorText: String?) {
        guard !userRequestedStop, !isEffectivelyInBackground else { return }
        isSwitchingChannel = false
        stateMachine.recordPhysicalSocketDrop()
        syncCounters()
        if let errorText, !errorText.isEmpty {
            lastError = errorText
        }
        let jitter = Double.random(in: 0...1)
        let delay = RelayEndpointPlan.backoffDelay(attempt: retryAttempt, jitterSample: jitter)
        retryAttempt += 1
        transportLabel = "准备重新连接…"

        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.isEffectivelyInBackground, !self.userRequestedStop else { return }
            self.connect(advanceEndpoint: false)
        }
    }

    private func startPingLoop() {
        pingTask?.cancel()
        pingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(WatchWatchProtocol.pingIntervalSeconds))
                guard !Task.isCancelled, let self, self.isConnected, !self.isEffectivelyInBackground else { break }
                if Date().timeIntervalSince(self.lastInboundAt) >= WatchWatchProtocol.pingIntervalSeconds {
                    self.sendPingProbe(timeoutSeconds: WatchWatchProtocol.pingTimeoutSeconds)
                }
            }
        }
    }

    private func sendPingProbe(timeoutSeconds: TimeInterval) {
        guard isConnected, let conn = connection else { return }
        guard let line = try? PingMessage().encodeLine() else { return }
        Self.sendData(line, on: conn, service: self)
        pongTimeoutTask?.cancel()
        let sentAt = Date()
        pongTimeoutTask = Task { @MainActor [weak self, weak conn] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard !Task.isCancelled, let self, let conn, conn === self.connection else { return }
            if self.lastInboundAt < sentAt {
                self.handleActiveDrop(errorText: "\(self.activeHost): 心跳超时，正在切换通道", expectedConnectionId: ObjectIdentifier(conn), stopSource: "ping_timeout")
            }
        }
    }

    private func sendResumeFrame() {
        let req = stateMachine.makeResumeRequest(clientName: "iPhone-Relay", heartbeatSec: activeWatchHeartbeatSec)
        guard let line = try? req.encodeLine(), let conn = connection else { return }
        flightLog.log("resume_tx", sid: watchSessionGate.activeSessionId, req: watchSessionGate.activeReqId > 0 ? watchSessionGate.activeReqId : nil, seq: req.lastSeq, hb: req.heartbeatSec, bg: isEffectivelyInBackground)
        Self.sendData(line, on: conn, service: self)
    }

    nonisolated private static func sendData(_ data: Data, on conn: NWConnection, service: RelayService) {
        conn.send(content: data, completion: .contentProcessed { [weak service, weak conn] error in
            guard let error else { return }
            Task { @MainActor [weak service, weak conn] in
                guard let service, let conn, conn === service.connection else { return }
                service.handleActiveDrop(errorText: "\(service.activeHost): 发送失败 \(error.localizedDescription)", expectedConnectionId: ObjectIdentifier(conn), stopSource: "send_err")
            }
        })
    }

    private func startReceiving() {
        guard let conn = connection else { return }
        Self.receiveNext(on: conn, service: self)
    }

    nonisolated private static func receiveNext(on conn: NWConnection, service: RelayService) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak service, weak conn] data, _, isComplete, error in
            Task { @MainActor [weak service, weak conn] in
                guard let service, let conn, conn === service.connection else { return }
                if let data, !data.isEmpty {
                    service.lastInboundAt = Date()
                    service.lastInboundMono = service.monoClock.now
                    service.pongTimeoutTask?.cancel()
                    service.pongTimeoutTask = nil
                    service.receiveBuffer.append(data)
                    if service.receiveBuffer.count > WatchWatchProtocol.maxLineBytes {
                        service.receiveBuffer.removeAll(keepingCapacity: false)
                        service.handleActiveDrop(errorText: "下行帧超出上限（\(WatchWatchProtocol.maxLineBytes)B），正在重连", expectedConnectionId: ObjectIdentifier(conn), stopSource: "oversize")
                        return
                    }
                    service.drainLines()
                }
                if isComplete || error != nil {
                    service.handleActiveDrop(errorText: error.map { "\(service.activeHost): \($0.localizedDescription)" } ?? "\(service.activeHost): 对端关闭连接", expectedConnectionId: ObjectIdentifier(conn), stopSource: error != nil ? "recv_err" : "peer_eof")
                    return
                }
                Self.receiveNext(on: conn, service: service)
            }
        }
    }

    private func drainLines() {
        while let newline = receiveBuffer.firstIndex(of: 0x0A) {
            let lineData = Data(receiveBuffer.prefix(upTo: newline))
            receiveBuffer.removeSubrange(...newline)
            guard !lineData.isEmpty else { continue }
            switch ServerWireMessage.decodeLine(lineData) {
            case .pong:
                break
            case .hb(let hb):
                // Lightweight heartbeat: never advances seq, never writes disk/UserDefaults/applicationContext,
                // and never extends a fixed stream lease.
                let effective = WatchSyncMode.clampHeartbeatSec(hb.effectiveHbSec)
                negotiatedHeartbeatSec = effective
                latestScanAgeSec = hb.lastScanAgeSec
                latestScanOk = hb.scanOk
                latestUpstreamGen &+= 1
                flightLog.log("hb_rx", sid: watchSessionGate.activeSessionId, req: watchSessionGate.activeReqId > 0 ? watchSessionGate.activeReqId : nil, seq: hb.seq, hb: effective, scanOk: hb.scanOk, bg: isEffectivelyInBackground)
            case .snapshot(let env):
                switch stateMachine.apply(envelope: env) {
                case .applied(let summary):
                    negotiatedHeartbeatSec = WatchSyncMode.clampHeartbeatSec(env.effectiveHbSec)
                    latestScanAgeSec = env.lastScanAgeSec
                    latestScanOk = env.scanOk
                    latestUpstreamGen &+= 1
                    retryAttempt = 0
                    latestSummary = summary
                    saveCachedState(summary)
                    saveSessionProgress()
                    flightLog.log("snap_apply", sid: watchSessionGate.activeSessionId, req: watchSessionGate.activeReqId > 0 ? watchSessionGate.activeReqId : nil, seq: summary.seq, hb: negotiatedHeartbeatSec, scanOk: env.scanOk, bg: isEffectivelyInBackground, extra: "n=\(summary.agents.count)")
                    pushToWatch(summary)
                    sendAlertsIfNeeded(summary)
                    transportLabel = "已连接 · \(activeChannelLabel)"
                    dataAgeLabel = stateMachine.ageLabel()
                    if !refreshQueue.isEmpty {
                        completePendingRefreshes(with: summary, status: .live)
                    }
                case .ignoredStale:
                    flightLog.log("snap_stale", seq: env.seq, bg: isEffectivelyInBackground)
                    break
                case .incompatibleVersion(let v):
                    lastError = "电脑端版本过旧，请更新后再连"
                }
                syncCounters()
            case .unknown:
                break
            }
        }
    }

    /// Durable WatchConnectivity context update (works even when Watch sleeps / `isReachable == false`).
    /// Passive `sendMessage` pushes were removed because iOS background execution rarely delivers them.
    func pushToWatch(_ summary: WatchSummary) {
        guard WCSession.isSupported() else {
            flightLog.log("ctx_skip", seq: summary.seq, bg: isEffectivelyInBackground, reason: "unsupported")
            return
        }
        let session = WCSession.default
        guard session.activationState == .activated else {
            pendingContextSummary = summary
            flightLog.log("ctx_skip", sid: watchSessionGate.activeSessionId, req: watchSessionGate.activeReqId > 0 ? watchSessionGate.activeReqId : nil, seq: summary.seq, bg: isEffectivelyInBackground, reason: "st=\(session.activationState.rawValue)")
            scheduleContextRetryIfNeeded()
            return
        }
        let context: [String: Any]
        do {
            context = try summary.toApplicationContextDictionary()
        } catch {
            flightLog.log("ctx_skip", sid: watchSessionGate.activeSessionId, req: watchSessionGate.activeReqId > 0 ? watchSessionGate.activeReqId : nil, seq: summary.seq, bg: isEffectivelyInBackground, reason: "encode_e=\((error as NSError).code)")
            return
        }
        do {
            try session.updateApplicationContext(context)
            clearPendingContextRetry()
            watchPushCount += 1
            flightLog.log("ctx_tx", sid: watchSessionGate.activeSessionId, req: watchSessionGate.activeReqId > 0 ? watchSessionGate.activeReqId : nil, seq: summary.seq, bg: isEffectivelyInBackground)
        } catch {
            let code = (error as NSError).code
            flightLog.log(
                "ctx_err",
                sid: watchSessionGate.activeSessionId,
                req: watchSessionGate.activeReqId > 0 ? watchSessionGate.activeReqId : nil,
                seq: summary.seq,
                bg: isEffectivelyInBackground,
                reason: "e=\(code)",
                extra: "paired=\(session.isPaired ? 1 : 0) inst=\(session.isWatchAppInstalled ? 1 : 0) r=\(session.isReachable ? 1 : 0)"
            )
            if code == WCError.Code.watchAppNotInstalled.rawValue {
                pendingContextSummary = summary
                lastContextRetryAt = monoClock.now
                scheduleContextRetryIfNeeded()
            }
            // Transient WC background/not-installed errors should not alarm when app is unreachable.
            if session.isWatchAppInstalled {
                lastTransientError = "正在同步到手表"
            }
        }
    }

    private func clearPendingContextRetry() {
        pendingContextSummary = nil
        contextRetryTask?.cancel()
        contextRetryTask = nil
        contextRetryBudget.clear()
        lastContextRetryAt = nil
    }

    private func scheduleContextRetryIfNeeded() {
        guard pendingContextSummary != nil, contextRetryTask == nil else { return }
        guard let delay = contextRetryBudget.recordFailureAndNextDelay() else { return }
        contextRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.contextRetryTask = nil
            guard let latest = self.pendingContextSummary else { return }
            self.pushToWatch(latest)
        }
    }

    private func flushPendingContextIfReady(force: Bool) {
        guard let latest = pendingContextSummary else { return }
        let elapsed: TimeInterval? = lastContextRetryAt.map { last in
            let d = last.duration(to: monoClock.now)
            return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        }
        guard contextRetryBudget.consumeFlush(forceRecovery: force, elapsedSinceLastAttemptSec: elapsed) else {
            return
        }
        contextRetryTask?.cancel()
        contextRetryTask = nil
        pushToWatch(latest)
    }

    func pushDemoSnapshotToWatch() {
        let demo = WatchSummary.demoSnapshot()
        latestSummary = demo
        pushToWatch(demo)
        sendAlertsIfNeeded(demo)
    }

    func resetPairing() {
        userRequestedStop = true
        retryAttempt = 0
        retryTask?.cancel()
        retryTask = nil
        clearPendingContextRetry()
        cancelBackgroundGrace()
        completePendingRefreshes(with: nil, status: .unpaired)
        cancelActiveRace()
        cancelWinningConnection()
        saveStoredPin("")
        stateMachine.resetPairing()
        UserDefaults.standard.removeObject(forKey: cacheKey)
        UserDefaults.standard.removeObject(forKey: hostKey)
        UserDefaults.standard.removeObject(forKey: fallbackHostsKey)
        UserDefaults.standard.removeObject(forKey: lastGoodHostKey)
        UserDefaults.standard.removeObject(forKey: sessionIdKey)
        UserDefaults.standard.removeObject(forKey: lastSeqKey)
        UserDefaults.standard.removeObject(forKey: lastNowMsKey)
        UserDefaults.standard.removeObject(forKey: lastReceivedAtKey)
        UserDefaults.standard.removeObject(forKey: portKey)
        UserDefaults.standard.removeObject(forKey: useTLSKey)
        lastGoodHost = nil
        lastTransientError = nil
        lastError = nil
        isConnected = false
        isSwitchingChannel = false
        host = "127.0.0.1"
        fallbackHostsText = ""
        activeHost = "127.0.0.1"
        activeChannelLabel = "本机回环"
        portText = "\(WatchWatchProtocol.defaultPort)"
        useTLS = false
        latestSummary = nil
        syncCounters()
        transportLabel = "已重置配对"
    }

    /// Handles `watchwatch://pair?host=<ip>&hosts=<csv>&port=<port>&tls=1&pin=<sha256hex>` scanned from system Camera.
    @discardableResult
    func handlePairingURL(_ url: URL) -> Bool {
        switch RelayEndpointPlan.fromPairingURL(url, defaultPort: WatchWatchProtocol.defaultPort) {
        case .failure(let err):
            guard url.scheme?.lowercased() == "watchwatch", url.host?.lowercased() == "pair" else {
                return false
            }
            lastError = err.message
            return false
        case .success(let parsed):
            if parsed.useTLS, let pin = parsed.pinnedFingerprintHex {
                saveStoredPin(pin)
            }
            host = parsed.plan.primary
            fallbackHostsText = parsed.plan.fallbackCSV
            portText = "\(parsed.port)"
            useTLS = parsed.useTLS
            retryAttempt = 0
            saveConnectionSettings()
            lastError = nil
            transportLabel = "已扫码配对，正在连接…"
            connect(advanceEndpoint: false)
            return true
        }
    }

    private func sendAlertsIfNeeded(_ summary: WatchSummary) {
        let fresh = dedup.newAlerts(in: summary)
        guard !fresh.isEmpty else { return }
        for agent in fresh {
            let content = UNMutableNotificationContent()
            content.title = "Agent 等待处理"
            content.body = "\(agent.badgeTitle) 需要你确认"
            content.sound = .default
            let req = UNNotificationRequest(
                identifier: "ww.\(agent.id).\(agent.stateSinceMs)",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(req)
            alertSentCount += 1

            // Edge alert via transferUserInfo (background-safe, no polling).
            if WCSession.isSupported(), WCSession.default.activationState == .activated,
               let dict = try? summary.toApplicationContextDictionary() {
                WCSession.default.transferUserInfo(dict)
            }
        }
    }

    private func syncCounters() {
        appliedCount = stateMachine.appliedCount
        ignoredStaleCount = stateMachine.ignoredStaleCount
        physicalResumeCount = stateMachine.physicalResumeCount
        sessionReinitCount = stateMachine.sessionReinitCount
        falseReconnectCount = stateMachine.falseReconnectCount
    }
}

extension RelayService: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let errCode = error.map { ($0 as NSError).code }
        let stateRaw = activationState.rawValue
        let flags = (activationState == .activated)
            ? "paired=\(session.isPaired ? 1 : 0) inst=\(session.isWatchAppInstalled ? 1 : 0) r=\(session.isReachable ? 1 : 0)"
            : "paired=unk inst=unk r=unk"
        Task { @MainActor in
            self.flightLog.log("wc_act", bg: self.isEffectivelyInBackground, reason: "st=\(stateRaw)", extra: flags + (errCode.map { " e=\($0)" } ?? ""))
            self.refreshWatchFlags()
            if let summary = self.latestSummary {
                self.pushToWatch(summary)
            }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.refreshWatchFlags()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.flightLog.log("reach_change", bg: self.isEffectivelyInBackground, reason: reachable ? "reachable" : "unreachable")
            self.refreshWatchFlags()
            if reachable {
                self.flushPendingContextIfReady(force: false)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let box = WatchReplyBox(replyHandler)
        let action = message[WatchRefreshProtocol.actionKey] as? String
        if action == WatchRefreshProtocol.syncAction {
            let watchSessionId = message[WatchRefreshProtocol.watchSessionIdKey] as? String
            let reqId = (message[WatchRefreshProtocol.reqIdKey] as? NSNumber)?.uint64Value
            let heartbeatSec = (message[WatchRefreshProtocol.heartbeatSecKey] as? NSNumber)?.intValue
            Task { @MainActor in
                self.handleWatchSyncRequest(replyBox: box, watchSessionId: watchSessionId, reqId: reqId, heartbeatSec: heartbeatSec)
            }
            return
        }
        if action == WatchRefreshProtocol.stopAction {
            let watchSessionId = message[WatchRefreshProtocol.watchSessionIdKey] as? String
            let reqId = (message[WatchRefreshProtocol.reqIdKey] as? NSNumber)?.uint64Value
            Task { @MainActor in
                self.handleWatchStopRequest(replyBox: box, watchSessionId: watchSessionId, reqId: reqId)
            }
            return
        }
        box.reply(WatchRefreshProtocol.makeReply(status: .ignored, summary: nil, relayEpoch: nil))
    }
}
