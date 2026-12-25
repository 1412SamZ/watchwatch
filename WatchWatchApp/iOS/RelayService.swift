import CryptoKit
import Foundation
import Network
import Security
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
    @Published var host: String = "127.0.0.1"
    @Published var fallbackHostsText: String = ""
    @Published var portText: String = "\(WatchWatchProtocol.defaultPort)"
    @Published var useTLS: Bool = false
    @Published var pinnedFingerprintHex: String = ""
    @Published var activeHost: String = "127.0.0.1"
    @Published var activeChannelLabel: String = "本机回环"

    @Published var discoveredServices: [String] = []
    @Published var transportLabel: String = "待机（保留缓存）"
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
    private var ageTimer: Timer?

    private var retryAttempt = 0
    private var userRequestedStop = false
    private var isAppInBackground = false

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

        // Auto-connect to saved relay server on launch via Happy Eyeballs racing.
        connect()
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
            transportLabel = "已加载缓存（静默待续）"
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

    private func loadStoredPin() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: pinKeychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let str = String(data: data, encoding: .utf8) {
            pinnedFingerprintHex = str
        }
    }

    func saveStoredPin(_ fingerprint: String) {
        let normalized = fingerprint.replacingOccurrences(of: ":", with: "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        pinnedFingerprintHex = normalized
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
                if hadNone && !entries.isEmpty && !service.isConnected && !service.isAppInBackground && !service.userRequestedStop && service.useTLS && !service.pinnedFingerprintHex.isEmpty {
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
                guard changed, satisfied, !service.isAppInBackground, !service.userRequestedStop else { return }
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
            return
        }
        saveConnectionSettings()

        let targets = buildRaceTargets(port: port)
        guard !targets.isEmpty else {
            lastError = "未配置主机地址"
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
        isAppInBackground = false
        dataAgeLabel = stateMachine.ageLabel()
        refreshWatchFlags()
        if userRequestedStop { return }
        if !isConnected {
            retryAttempt = 0
            connect(advanceEndpoint: false)
        } else {
            sendPingProbe(timeoutSeconds: 3.0)
        }
    }

    func handleAppDidEnterBackground() {
        isAppInBackground = true
        retryTask?.cancel()
        retryTask = nil
        cancelActiveRace()
        cancelWinningConnection()
        isConnected = false
        isSwitchingChannel = false
        transportLabel = "后台静默保留缓存"
    }

    private func handleConnectionState(_ state: NWConnection.State, id: ObjectIdentifier, generation: UInt64) {
        guard generation == waveGeneration else { return }

        if let active = connection, ObjectIdentifier(active) == id {
            switch state {
            case .failed(let err):
                handleActiveDrop(errorText: "\(activeHost): \(err.localizedDescription)")
            case .waiting(let err):
                lastTransientError = "\(activeHost): \(err.localizedDescription)"
                sendPingProbe(timeoutSeconds: 3.0)
            case .cancelled:
                if !userRequestedStop && !isAppInBackground {
                    handleActiveDrop(errorText: lastTransientError ?? "\(activeHost): 连接已断开")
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
            failCandidate(id: id, generation: generation, errorText: "\(raceAttempts[id]?.target.displayHost ?? ""): \(err.localizedDescription)")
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
        retryAttempt = 0
        isConnected = true
        isSwitchingChannel = false
        lastTransientError = nil
        lastError = nil
        lastInboundAt = Date()
        transportLabel = useTLS ? "已连接（TLS · \(activeChannelLabel)）" : "已连接（\(activeChannelLabel)）"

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
            scheduleBackoffReconnect(errorText: lastTransientError)
        }
    }

    private func handleActiveDrop(errorText: String) {
        guard !userRequestedStop, !isAppInBackground else { return }
        cancelWinningConnection()
        isConnected = false
        lastTransientError = errorText
        scheduleBackoffReconnect(errorText: errorText)
    }

    private func scheduleBackoffReconnect(errorText: String?) {
        guard !userRequestedStop, !isAppInBackground else { return }
        isSwitchingChannel = false
        stateMachine.recordPhysicalSocketDrop()
        syncCounters()
        if let errorText, !errorText.isEmpty {
            lastError = errorText
        }
        let jitter = Double.random(in: 0...1)
        let delay = RelayEndpointPlan.backoffDelay(attempt: retryAttempt, jitterSample: jitter)
        retryAttempt += 1
        transportLabel = "后台静默续传（保留缓存）"

        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.isAppInBackground, !self.userRequestedStop else { return }
            self.connect(advanceEndpoint: false)
        }
    }

    private func startPingLoop() {
        pingTask?.cancel()
        pingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(WatchWatchProtocol.pingIntervalSeconds))
                guard !Task.isCancelled, let self, self.isConnected, !self.isAppInBackground else { break }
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
                self.handleActiveDrop(errorText: "\(self.activeHost): 心跳超时，正在切换通道")
            }
        }
    }

    private func sendResumeFrame() {
        let req = stateMachine.makeResumeRequest(clientName: "iPhone-Relay")
        guard let line = try? req.encodeLine(), let conn = connection else { return }
        Self.sendData(line, on: conn, service: self)
    }

    nonisolated private static func sendData(_ data: Data, on conn: NWConnection, service: RelayService) {
        conn.send(content: data, completion: .contentProcessed { [weak service, weak conn] error in
            guard let error else { return }
            Task { @MainActor [weak service, weak conn] in
                guard let service, let conn, conn === service.connection else { return }
                service.handleActiveDrop(errorText: "\(service.activeHost): 发送失败 \(error.localizedDescription)")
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
                    service.pongTimeoutTask?.cancel()
                    service.pongTimeoutTask = nil
                    service.receiveBuffer.append(data)
                    if service.receiveBuffer.count > WatchWatchProtocol.maxLineBytes {
                        service.receiveBuffer.removeAll(keepingCapacity: false)
                        service.handleActiveDrop(errorText: "下行帧超出上限（\(WatchWatchProtocol.maxLineBytes)B），正在重连")
                        return
                    }
                    service.drainLines()
                }
                if isComplete || error != nil {
                    service.handleActiveDrop(errorText: error.map { "\(service.activeHost): \($0.localizedDescription)" } ?? "\(service.activeHost): 对端关闭连接")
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
            case .snapshot(let env):
                switch stateMachine.apply(envelope: env) {
                case .applied(let summary):
                    latestSummary = summary
                    saveCachedState(summary)
                    saveSessionProgress()
                    pushToWatch(summary)
                    sendAlertsIfNeeded(summary)
                    transportLabel = useTLS ? "已连接（TLS · \(activeChannelLabel)）" : "已连接（\(activeChannelLabel)）"
                    dataAgeLabel = stateMachine.ageLabel()
                case .ignoredStale:
                    break
                case .incompatibleVersion(let v):
                    lastError = "协议版本不兼容：服务端 v\(v)"
                }
                syncCounters()
            case .unknown:
                break
            }
        }
    }

    /// Dual-path WatchConnectivity delivery:
    /// - `sendMessage` fast path when Watch app is reachable in foreground (~50-150ms)
    /// - `updateApplicationContext` durable latest-state backup across sleep/background
    func pushToWatch(_ summary: WatchSummary) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        let session = WCSession.default
        guard let context = try? summary.toApplicationContextDictionary() else { return }
        do {
            try session.updateApplicationContext(context)
            watchPushCount += 1
        } catch {
            // Transient WC background/not-installed errors should not alarm when app is unreachable.
            if session.isWatchAppInstalled {
                lastTransientError = "Watch 上下文待补推"
            }
        }
        if session.isReachable {
            session.sendMessage(context, replyHandler: nil) { _ in }
        }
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
            transportLabel = "已扫码配对（\(parsed.plan.hosts.count) 个通道），正在并发建连…"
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
        Task { @MainActor in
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

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.refreshWatchFlags()
            if reachable, let summary = self.latestSummary {
                self.pushToWatch(summary)
            }
        }
    }
}
