import Foundation
import Network
import Security
import WatchWatchCore

struct ServerConfig {
    var port: UInt16 = WatchWatchProtocol.defaultPort
    var sessionId: String = "ww-studio-01"
    var machineName: String = Host.current().localizedName ?? "studio-mac"
    var coalesceSeconds: TimeInterval = WatchWatchProtocol.defaultCoalesceSeconds
    var heartbeatSeconds: TimeInterval = WatchWatchProtocol.defaultHeartbeatSeconds
    var scenario: String = "demo"
    var agentsFilePath: String?
    var flightLogPath: String?
    var localLookbackHours: Double = 24
    var localActiveSeconds: TimeInterval = 120
    var loopbackOnly: Bool = true
    var tlsP12Path: String?
    var tlsPassword: String = ""
    var seqFilePath: String?
    var advertiseBonjour: Bool = true
    var injectSilenceSeconds: TimeInterval = 0
    var injectDropRate: Double = 0.0
    var injectDisconnectAfter: Int = 0
    var maxSnapshots: Int = 0

    static func parse(_ args: [String]) -> ServerConfig {
        var cfg = ServerConfig()
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--port":
                i += 1; cfg.port = UInt16(args[i]) ?? cfg.port
            case "--session-id":
                i += 1; cfg.sessionId = args[i]
            case "--name":
                i += 1; cfg.machineName = args[i]
            case "--coalesce":
                i += 1; cfg.coalesceSeconds = Double(args[i]) ?? cfg.coalesceSeconds
            case "--heartbeat":
                i += 1; cfg.heartbeatSeconds = Double(args[i]) ?? cfg.heartbeatSeconds
            case "--scenario":
                i += 1; cfg.scenario = args[i]
            case "--agents-file":
                i += 1; cfg.agentsFilePath = args[i]
            case "--flight-log":
                i += 1; cfg.flightLogPath = args[i]
            case "--local-hours":
                i += 1; cfg.localLookbackHours = Double(args[i]) ?? cfg.localLookbackHours
            case "--local-active-sec":
                i += 1; cfg.localActiveSeconds = Double(args[i]) ?? cfg.localActiveSeconds
            case "--lan":
                cfg.loopbackOnly = false
            case "--loopback":
                cfg.loopbackOnly = true
            case "--no-bonjour":
                cfg.advertiseBonjour = false
            case "--tls-p12":
                i += 1; cfg.tlsP12Path = args[i]
            case "--tls-password":
                i += 1; cfg.tlsPassword = args[i]
            case "--tls-password-file":
                i += 1
                guard i < args.count,
                      let pw = try? String(contentsOfFile: args[i], encoding: .utf8) else {
                    fputs("ERROR: Failed to read --tls-password-file\n", stderr)
                    exit(1)
                }
                cfg.tlsPassword = pw.trimmingCharacters(in: .whitespacesAndNewlines)
            case "--seq-file":
                i += 1; cfg.seqFilePath = args[i]
            case "--inject-silence-sec":
                i += 1; cfg.injectSilenceSeconds = Double(args[i]) ?? 0
            case "--inject-drop-rate":
                i += 1; cfg.injectDropRate = Double(args[i]) ?? 0
            case "--inject-disconnect-after":
                i += 1; cfg.injectDisconnectAfter = Int(args[i]) ?? 0
            case "--max-snapshots":
                i += 1; cfg.maxSnapshots = Int(args[i]) ?? 0
            case "--help", "-h":
                print("""
                watchwatch-server — WatchWatch zero-reinit desktop status server (v2)
                  --port <u16>                  Default: \(WatchWatchProtocol.defaultPort)
                  --session-id <str>            Persistent logical session ID (default: ww-studio-01)
                  --coalesce <sec>              Dirty merge window (default: 5)
                  --heartbeat <sec>             Sparse heartbeat interval (default: 60)
                  --scenario <local|file|demo|quiet|busy>  Agent data source ('file' reads --agents-file from agent_sim.py)
                  --agents-file <path>                JSON file with {"frozen":bool,"agents":[...]} for --scenario file
                  --flight-log <path>                 Append zero-secret JSONL flight log events
                  --local-hours <num>                 Lookback window for --scenario local (default: 24)
                  --local-active-sec <sec>            Idle timeout for --scenario local (default: 120)
                  --loopback | --lan            Bind to 127.0.0.1 (default) or all LAN interfaces
                  --tls-p12 <path>              Enable TLS with PKCS#12 server identity
                  --tls-password <pw>           PKCS#12 password
                  --tls-password-file <path>    Read PKCS#12 password from a restricted file (avoids argv exposure)
                  --seq-file <path>             Persist per-session seq counter across server restarts
                  --no-bonjour                  Disable DNS-SD advertisement
                  --inject-silence-sec <sec>    Skip sends after seq 1 for fault testing
                  --inject-drop-rate <0..1>     Randomly drop outbound snapshots
                  --inject-disconnect-after <n> Drop client TCP socket after n sends (tests resume)
                  --max-snapshots <n>           Exit cleanly after n emitted snapshots
                """)
                exit(0)
            default:
                fputs("Unknown arg: \(args[i])\n", stderr)
            }
            i += 1
        }
        return cfg
    }
}

func loadTLSOptions(p12Path: String, password: String) -> NWProtocolTLS.Options {
    let data = try! Data(contentsOf: URL(fileURLWithPath: p12Path))
    var items: CFArray?
    var options: [String: Any] = [kSecImportExportPassphrase as String: password]
    if #available(macOS 15.0, *) {
        options[kSecImportToMemoryOnly as String] = true
    }
    let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
    guard status == errSecSuccess,
          let array = items as? [[String: Any]],
          let first = array.first,
          let identity = first[kSecImportItemIdentity as String]
    else {
        fputs("ERROR: Failed to load TLS identity from \(p12Path) (OSStatus \(status))\n", stderr)
        exit(1)
    }
    let tls = NWProtocolTLS.Options()
    let secIdentity = identity as! SecIdentity
    if let secIdentityRef = sec_identity_create(secIdentity) {
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secIdentityRef)
    }
    return tls
}

final class WatchWatchServer: @unchecked Sendable {
    let cfg: ServerConfig
    let queue = DispatchQueue(label: "watchwatch.server")
    let scanQueue = DispatchQueue(label: "watchwatch.scanner", qos: .utility)
    var listener: NWListener?
    var connections: [ObjectIdentifier: NWConnection] = [:]
    var readyConnections: Set<ObjectIdentifier> = []
    var connHadReady: Set<ObjectIdentifier> = []
    var connCreatedAt: [ObjectIdentifier: Date] = [:]
    var connStartMono: [ObjectIdentifier: ContinuousClock.Instant] = [:]
    var recvBuffers: [ObjectIdentifier: Data] = [:]
    var sentPerConn: [ObjectIdentifier: Int] = [:]
    var queuedSendPerConn: [ObjectIdentifier: Int] = [:]
    var clientHeartbeatSec: [ObjectIdentifier: Int] = [:]
    var lastFrameSentPerConn: [ObjectIdentifier: ContinuousClock.Instant] = [:]
    let clock = ContinuousClock()
    var lastLocalScanAt: ContinuousClock.Instant?
    var lastScanCompletedAt: ContinuousClock.Instant?
    var seq: Int = 0
    var emittedTotal: Int = 0
    var timer: DispatchSourceTimer?
    var lastPushTime: Date = .distantPast
    var startTime: Date = Date()
    var lastVisualKey: String = ""
    var cachedAgents: [AgentSnapshot]?
    var isScanning: Bool = false
    var scanGeneration: UInt64 = 0
    var minScanGenPerClient: [ObjectIdentifier: UInt64] = [:]
    var pendingForceAdvanceClients: Set<ObjectIdentifier> = []
    var forcePushAfterScan: Bool = false
    var pendingRescanAfterScan: Bool = false
    let localScanner: LocalAgentScanner
    let flightLog: FlightLog?

    private var usesScannedSource: Bool {
        cfg.scenario == "local" || cfg.scenario == "file"
    }

    init(cfg: ServerConfig) {
        self.cfg = cfg
        self.localScanner = LocalAgentScanner(options: .init(
            lookbackSeconds: cfg.localLookbackHours * 3600,
            activeThresholdSeconds: cfg.localActiveSeconds,
            maxSessions: 12
        ))
        self.flightLog = cfg.flightLogPath.map { FlightLog(url: URL(fileURLWithPath: $0), end: "mac_srv", maxBytes: 524_288) }
        self.seq = Self.loadPersistedSeq(path: cfg.seqFilePath, sessionId: cfg.sessionId)
    }

    private struct SimAgentsFile: Decodable {
        let frozen: Bool?
        let agents: [AgentSnapshot]
    }

    private static func loadAgentsFile(path: String?) -> (agents: [AgentSnapshot], frozen: Bool)? {
        guard let path, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let dec = JSONDecoder()
        if let wrapped = try? dec.decode(SimAgentsFile.self, from: data) {
            return (wrapped.agents, wrapped.frozen ?? false)
        }
        if let list = try? dec.decode([AgentSnapshot].self, from: data) {
            return (list, false)
        }
        return nil
    }

    private static let maxResumeSeq: Int = 1_000_000_000_000
    private static let maxPersistedSeq: Int = Int.max - 1_000_000_000
    private static let maxOutboundLineBytes: Int = WatchWatchProtocol.maxLineBytes - 1_024

    private static func loadPersistedSeq(path: String?, sessionId: String) -> Int {
        guard let path, let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let map = try? JSONDecoder().decode([String: Int].self, from: data),
              let raw = map[sessionId] else {
            return 0
        }
        if raw < 0 || raw > maxPersistedSeq {
            fputs("SERVER WARN: ignoring poisoned persisted seq (out of safe range); resetting to 0\n", stderr)
            return 0
        }
        return raw
    }

    private func persistSeqIfConfigured() {
        guard let path = cfg.seqFilePath else { return }
        let url = URL(fileURLWithPath: path)
        var map: [String: Int] = [:]
        if let data = try? Data(contentsOf: url),
           let existing = try? JSONDecoder().decode([String: Int].self, from: data) {
            map = existing
        }
        let existingSeq = map[cfg.sessionId] ?? 0
        if existingSeq < seq || existingSeq < 0 || existingSeq > Self.maxPersistedSeq {
            map[cfg.sessionId] = seq
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let encoded = try? JSONEncoder().encode(map) {
                try? encoded.write(to: url, options: .atomic)
            }
        }
    }

    func start() throws {
        guard cfg.sessionId.utf8.count <= 256 else {
            fputs("ERROR: --session-id exceeds 256 UTF-8 bytes\n", stderr)
            exit(1)
        }
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30

        let params: NWParameters
        if let p12 = cfg.tlsP12Path {
            let tls = loadTLSOptions(p12Path: p12, password: cfg.tlsPassword)
            params = NWParameters(tls: tls, tcp: tcp)
        } else {
            params = NWParameters(tls: nil, tcp: tcp)
        }

        if cfg.loopbackOnly {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host("127.0.0.1"),
                port: NWEndpoint.Port(rawValue: cfg.port)!
            )
        }

        let listener: NWListener
        if cfg.loopbackOnly {
            listener = try NWListener(using: params)
        } else {
            listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: cfg.port)!)
        }

        if cfg.advertiseBonjour && !cfg.loopbackOnly {
            listener.service = NWListener.Service(name: cfg.machineName, type: WatchWatchProtocol.bonjourType)
        }

        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let mode = self.cfg.tlsP12Path != nil ? "TLS" : "PLAIN"
                let bind = self.cfg.loopbackOnly ? "127.0.0.1" : "0.0.0.0"
                print("watchwatch-server READY [\(mode)] \(bind):\(self.cfg.port) session=\(self.cfg.sessionId) scenario=\(self.cfg.scenario) coalesce=\(self.cfg.coalesceSeconds)s heartbeat=\(Int(self.cfg.heartbeatSeconds))s")
                fflush(stdout)
                self.flightLog?.log("server_ready", seq: self.seq, extra: "sc=\(self.cfg.scenario) co=\(self.cfg.coalesceSeconds)s")
            case .failed(let err):
                fputs("Listener failed: \(err)\n", stderr)
                exit(1)
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }

        self.listener = listener
        listener.start(queue: queue)
        if usesScannedSource {
            triggerBackgroundScan(pushImmediatelyToNewClient: false)
        }
        startTicker()
    }

    private func handleConnection(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        connections[id] = conn
        connCreatedAt[id] = Date()
        connStartMono[id] = clock.now
        recvBuffers[id] = Data()
        sentPerConn[id] = 0

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .ready:
                guard self.connections[id] === conn else { return }
                self.readyConnections.insert(id)
                self.connHadReady.insert(id)
                self.connCreatedAt.removeValue(forKey: id)
                print("CLIENT CONNECTED \(id) (ready=\(self.readyConnections.count)/\(self.connections.count))")
                fflush(stdout)
                self.flightLog?.log("client_conn", extra: "ready=\(self.readyConnections.count)")
                self.receiveLine(conn)
                if self.usesScannedSource {
                    // Require a scan that starts after this client became ready so pre-connection scans aren't misread as fresh.
                    self.minScanGenPerClient[id] = self.scanGeneration + 1
                    self.triggerBackgroundScan(pushImmediatelyToNewClient: true)
                } else {
                    self.pushSnapshot(to: conn, id: id, envelope: self.buildEnvelope(advanceSeq: self.seq == 0))
                }
            case .failed(let err):
                self.cleanupConnection(conn, id: id, closeReason: "failed:\(err)")
            case .cancelled:
                self.cleanupConnection(conn, id: id, closeReason: "cancelled")
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func cleanupConnection(_ conn: NWConnection, id: ObjectIdentifier, closeReason: String) {
        guard connections[id] === conn else { return }
        conn.stateUpdateHandler = nil
        let hadReady = connHadReady.remove(id) != nil
        let sent = sentPerConn.removeValue(forKey: id) ?? 0
        queuedSendPerConn.removeValue(forKey: id)
        let hbText = clientHeartbeatSec.removeValue(forKey: id).map(String.init) ?? "off"
        let uptimeMs = connStartMono.removeValue(forKey: id).map { max(0, Int(elapsedSeconds(from: $0, to: clock.now) * 1000)) } ?? 0
        let scanHealth = currentScanHealth(now: clock.now)
        let scanAgeText = scanHealth.ageSec.map { "\($0)s" } ?? "n/a"
        connections.removeValue(forKey: id)
        readyConnections.remove(id)
        connCreatedAt.removeValue(forKey: id)
        recvBuffers.removeValue(forKey: id)
        lastFrameSentPerConn.removeValue(forKey: id)
        minScanGenPerClient.removeValue(forKey: id)
        pendingForceAdvanceClients.remove(id)
        print("CLIENT DISCONNECTED \(id) reason=\(closeReason) ready=\(hadReady) sent=\(sent) hb=\(hbText) scan_age=\(scanAgeText) uptime_ms=\(uptimeMs) (remaining=\(connections.count))")
        fflush(stdout)
        flightLog?.log("client_disc", hb: hbText == "off" ? nil : Int(hbText), scanOk: scanHealth.ok, reason: closeReason, extra: "sent=\(sent) up=\(uptimeMs)ms scan=\(scanAgeText)")
    }

    private func receiveLine(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn else { return }
            guard self.connections[id] === conn else { return }
            if let data, !data.isEmpty {
                var buf = self.recvBuffers[id] ?? Data()
                buf.append(data)
                if buf.count > WatchWatchProtocol.maxLineBytes {
                    fputs("CLIENT ERR \(id): line buffer exceeded \(WatchWatchProtocol.maxLineBytes)B, closing.\n", stderr)
                    self.recvBuffers.removeValue(forKey: id)
                    conn.cancel()
                    return
                }
                while let nl = buf.firstIndex(of: 0x0A) {
                    let lineData = Data(buf.prefix(upTo: nl))
                    buf.removeSubrange(...nl)
                    if !lineData.isEmpty {
                        self.handleClientLine(lineData, conn: conn, id: id)
                    }
                }
                self.recvBuffers[id] = buf
            }
            if isComplete || error != nil {
                conn.cancel()
                return
            }
            self.receiveLine(conn)
        }
    }

    private func handleClientLine(_ data: Data, conn: NWConnection, id: ObjectIdentifier) {
        switch ClientWireMessage.decodeLine(data) {
        case .ping(let tsMs):
            if let line = try? PongMessage(tsMs: tsMs).encodeLine() {
                conn.send(content: line, completion: .contentProcessed { _ in })
            }
        case .resume(let req):
            let negotiatedHb = WatchSyncMode.clampHeartbeatSec(req.heartbeatSec)
            if let negotiatedHb {
                clientHeartbeatSec[id] = negotiatedHb
            } else {
                clientHeartbeatSec.removeValue(forKey: id)
            }
            print("CLIENT RESUME \(id) session=\(req.sessionId ?? "nil") last_seq=\(req.lastSeq) server_seq=\(seq) hb=\(negotiatedHb.map(String.init) ?? "off")")
            fflush(stdout)
            flightLog?.log("resume_rx", seq: req.lastSeq, hb: negotiatedHb, extra: "srv=\(seq)")
            if req.sessionId == cfg.sessionId && req.lastSeq > Self.maxResumeSeq {
                fputs("CLIENT WARN \(id): rejected out-of-range last_seq (exceeds \(Self.maxResumeSeq))\n", stderr)
                flightLog?.log("resume_rej", hb: negotiatedHb, reason: "seq_range", extra: "srv=\(seq)")
                if let negotiatedHb {
                    sendHeartbeat(to: conn, id: id, effectiveHbSec: negotiatedHb)
                }
                return
            }
            if req.sessionId == cfg.sessionId && req.lastSeq >= seq {
                // Fast-forward monotonically so restarting the server never stalls the client on ignoredStale.
                let jumped = req.lastSeq > seq
                seq = req.lastSeq
                if jumped {
                    persistSeqIfConfigured()
                    print("SEQ FAST-FORWARD -> \(seq)")
                    fflush(stdout)
                }
                if usesScannedSource {
                    // Wait for a scan strictly newer than this resume request and advance seq so client applies it.
                    minScanGenPerClient[id] = scanGeneration + 1
                    pendingForceAdvanceClients.insert(id)
                    triggerBackgroundScan(pushImmediatelyToNewClient: true)
                } else {
                    pushSnapshot(to: conn, id: id, envelope: buildEnvelope(advanceSeq: true))
                }
            } else if let negotiatedHb {
                // Acknowledge effective_hb_sec immediately even when no snapshot push is required.
                sendHeartbeat(to: conn, id: id, effectiveHbSec: negotiatedHb)
            }
        case .unknown:
            break
        }
    }

    private func startTicker() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval: Double = (cfg.scenario == "file") ? 0.25 : 1.0
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.tick()
        }
        timer.resume()
        self.timer = timer
    }

    private func tick() {
        // Evict stale half-open handshakes that never completed TLS within handshakeTimeoutSeconds.
        let now = Date()
        for (id, createdAt) in connCreatedAt where now.timeIntervalSince(createdAt) > WatchWatchProtocol.handshakeTimeoutSeconds {
            connCreatedAt.removeValue(forKey: id)
            if let conn = connections[id] {
                print("HANDSHAKE TIMEOUT \(id), canceling.")
                fflush(stdout)
                conn.cancel()
            }
        }
        guard !readyConnections.isEmpty else { return }
        if usesScannedSource {
            let monoNow = clock.now
            let scanDue = (cfg.scenario == "file") ? true : (lastLocalScanAt.map { elapsedSeconds(from: $0, to: monoNow) >= 2.0 } ?? true)
            if scanDue {
                lastLocalScanAt = monoNow
                triggerBackgroundScan(pushImmediatelyToNewClient: false)
            }
            emitHeartbeatsIfDue(now: monoNow)
            return
        }
        let elapsed = now.timeIntervalSince(startTime)
        if cfg.injectSilenceSeconds > 0 && seq >= 1 && elapsed < cfg.injectSilenceSeconds {
            return
        }
        let probe = buildEnvelope(advanceSeq: false)
        maybeBroadcast(agents: probe.agents, forceInitial: false)
        emitHeartbeatsIfDue(now: clock.now)
    }

    private func elapsedSeconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> TimeInterval {
        let d = start.duration(to: end)
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    private func emitHeartbeatsIfDue(now: ContinuousClock.Instant) {
        guard seq > 0 else { return }
        for id in readyConnections {
            guard let hbSec = clientHeartbeatSec[id], let conn = connections[id] else { continue }
            let elapsed = lastFrameSentPerConn[id].map { elapsedSeconds(from: $0, to: now) } ?? Double(hbSec)
            guard elapsed >= Double(hbSec) else { continue }
            sendHeartbeat(to: conn, id: id, effectiveHbSec: hbSec)
        }
    }

    private func currentScanHealth(now: ContinuousClock.Instant) -> (ageSec: Int?, ok: Bool?) {
        guard usesScannedSource else { return (nil, nil) }
        guard let completedAt = lastScanCompletedAt else { return (nil, false) }
        let exactAge = max(0, elapsedSeconds(from: completedAt, to: now))
        return (Int(exactAge), exactAge <= Double(WatchStreamPolicy.maxScanAgeSeconds))
    }

    private func sendHeartbeat(to conn: NWConnection, id: ObjectIdentifier, effectiveHbSec: Int) {
        if cfg.injectDisconnectAfter > 0 && (queuedSendPerConn[id] ?? 0) >= cfg.injectDisconnectAfter {
            return
        }
        let now = clock.now
        let health = currentScanHealth(now: now)
        let msg = HeartbeatMessage(
            sessionId: cfg.sessionId,
            seq: max(0, seq),
            effectiveHbSec: effectiveHbSec,
            lastScanAgeSec: health.ageSec,
            scanOk: health.ok
        )
        guard let line = try? msg.encodeLine() else { return }
        lastFrameSentPerConn[id] = now
        flightLog?.log("hb_tx", seq: max(0, seq), hb: effectiveHbSec, scanOk: health.ok, extra: health.ageSec.map { "scan=\($0)s" })
        conn.send(content: line, completion: .contentProcessed { err in
            if let err {
                print("HB SEND ERR \(id): \(err)")
            }
        })
    }

    private func triggerBackgroundScan(pushImmediatelyToNewClient: Bool) {
        if pushImmediatelyToNewClient {
            forcePushAfterScan = true
        }
        guard !isScanning else {
            if pushImmediatelyToNewClient {
                pendingRescanAfterScan = true
            }
            return
        }
        isScanning = true
        scanGeneration &+= 1
        let completedGen = scanGeneration
        let scanner = self.localScanner
        let isFileMode = (cfg.scenario == "file")
        let agentsPath = cfg.agentsFilePath
        let fallbackCached = self.cachedAgents ?? []
        scanQueue.async { [weak self] in
            let scanned: [AgentSnapshot]
            let frozen: Bool
            if isFileMode {
                if let loaded = Self.loadAgentsFile(path: agentsPath) {
                    scanned = loaded.agents
                    frozen = loaded.frozen
                } else {
                    scanned = fallbackCached
                    frozen = true
                }
            } else {
                scanned = scanner.scan()
                frozen = false
            }
            guard let self else { return }
            let completedAt = self.clock.now
            self.queue.async {
                self.isScanning = false
                if !frozen {
                    self.lastScanCompletedAt = completedAt
                }
                let wasEmpty = (self.cachedAgents == nil)
                self.cachedAgents = scanned
                let forcePush = self.forcePushAfterScan
                self.forcePushAfterScan = false
                let needRescan = self.pendingRescanAfterScan
                self.pendingRescanAfterScan = false
                if !self.readyConnections.isEmpty {
                    // Publish completed scans ONLY to clients eligible for `completedGen` (prevents both starvation and stale initial frames).
                    let eligible = self.readyConnections.filter { (self.minScanGenPerClient[$0] ?? 0) <= completedGen }
                    let newEligible = eligible.filter { self.minScanGenPerClient[$0] != nil }
                    let forceAdvanceEligible = eligible.contains { self.pendingForceAdvanceClients.contains($0) }
                    let pendingNewClients = self.readyConnections.filter { (self.minScanGenPerClient[$0] ?? 0) > completedGen }
                    if !eligible.isEmpty {
                        self.maybeBroadcast(
                            agents: scanned,
                            forceInitial: forcePush || wasEmpty,
                            forceAdvanceSeq: forceAdvanceEligible,
                            targets: eligible,
                            initialTargets: newEligible
                        )
                        for id in eligible {
                            if let reqGen = self.minScanGenPerClient[id], reqGen <= completedGen {
                                self.minScanGenPerClient.removeValue(forKey: id)
                            }
                            self.pendingForceAdvanceClients.remove(id)
                        }
                    }
                    if !pendingNewClients.isEmpty {
                        self.forcePushAfterScan = true
                    }
                }
                if needRescan {
                    self.triggerBackgroundScan(pushImmediatelyToNewClient: true)
                }
            }
        }
    }

    private func maybeBroadcast(
        agents: [AgentSnapshot],
        forceInitial: Bool,
        forceAdvanceSeq: Bool = false,
        targets: Set<ObjectIdentifier>? = nil,
        initialTargets: Set<ObjectIdentifier>? = nil
    ) {
        let now = Date()
        let elapsed = now.timeIntervalSince(startTime)

        // Fault injection: simulate long silence after initial frame
        if cfg.injectSilenceSeconds > 0 && seq >= 1 && elapsed < cfg.injectSilenceSeconds {
            return
        }

        let visualKey = agents.map { "\($0.id):\($0.label ?? ""):\($0.activity.state.rawValue):\($0.activity.tool?.kind.rawValue ?? "-")" }.joined(separator: ",")
        let visualChanged = (visualKey != lastVisualKey)
        let sinceLast = now.timeIntervalSince(lastPushTime)

        let dirtyReady = visualChanged && (sinceLast >= cfg.coalesceSeconds)
        let heartbeatDue = sinceLast >= cfg.heartbeatSeconds
        let mustAdvance = (seq == 0) || forceAdvanceSeq || dirtyReady || heartbeatDue || (forceInitial && visualChanged)

        guard mustAdvance || forceInitial else { return }

        let sendTargets: Set<ObjectIdentifier>
        if mustAdvance {
            lastVisualKey = visualKey
            lastPushTime = now
            sendTargets = targets ?? readyConnections
        } else {
            // Unchanged reconnect (e.g. ping-only probe): send current snapshot ONLY to newly-ready client(s)
            // without advancing global seq, resetting coalesce timers, or writing server-seq.json.
            sendTargets = initialTargets ?? (targets ?? readyConnections)
            guard !sendTargets.isEmpty else { return }
        }

        let envelope = makeEnvelope(agents: agents, advanceSeq: mustAdvance)
        if mustAdvance {
            emittedTotal += 1
        }

        // Fault injection: packet drop
        if cfg.injectDropRate > 0 && Double.random(in: 0..<1) < cfg.injectDropRate && envelope.seq > 1 {
            print("FAULT DROP seq=\(envelope.seq)")
            fflush(stdout)
            return
        }

        for id in sendTargets {
            if let conn = connections[id] {
                pushSnapshot(to: conn, id: id, envelope: envelope)
            }
        }

        if mustAdvance && cfg.maxSnapshots > 0 && emittedTotal >= cfg.maxSnapshots {
            print("Reached maxSnapshots=\(cfg.maxSnapshots), exiting cleanly.")
            fflush(stdout)
            exit(0)
        }
    }

    private func pushSnapshot(to conn: NWConnection, id: ObjectIdentifier, envelope: SnapshotEnvelope) {
        if cfg.injectDisconnectAfter > 0 {
            let queued = queuedSendPerConn[id] ?? 0
            guard queued < cfg.injectDisconnectAfter else { return }
            queuedSendPerConn[id] = queued + 1
        }
        let now = clock.now
        let health = currentScanHealth(now: now)
        let perClientEnvelope = SnapshotEnvelope(
            v: envelope.v,
            type: envelope.type,
            sessionId: envelope.sessionId,
            seq: envelope.seq,
            nowMs: envelope.nowMs,
            machine: envelope.machine,
            agents: envelope.agents,
            today: envelope.today,
            effectiveHbSec: clientHeartbeatSec[id],
            lastScanAgeSec: health.ageSec,
            scanOk: health.ok
        )
        guard let line = try? perClientEnvelope.encodeLine() else { return }
        guard line.count <= WatchWatchProtocol.maxLineBytes else {
            fputs("SERVER ERR: dropping outbound snapshot (\(line.count)B > \(WatchWatchProtocol.maxLineBytes)B)\n", stderr)
            flightLog?.log("snap_drop", seq: perClientEnvelope.seq, reason: "oversize", extra: "b=\(line.count)")
            return
        }
        lastFrameSentPerConn[id] = now
        conn.send(content: line, completion: .contentProcessed { [weak self, weak conn] err in
            guard let self, let conn else { return }
            if let err {
                print("SEND ERR \(id): \(err)")
                return
            }
            let count = (self.sentPerConn[id] ?? 0) + 1
            self.sentPerConn[id] = count
            print("EMIT seq=\(envelope.seq) agents=\(envelope.agents.count) bytes=\(line.count) -> \(id) (#\(count))")
            fflush(stdout)
            self.flightLog?.log("emit_snap", seq: envelope.seq, hb: perClientEnvelope.effectiveHbSec, scanOk: perClientEnvelope.scanOk, extra: "n=\(envelope.agents.count) b=\(line.count)")
            if self.cfg.injectDisconnectAfter > 0 && count >= self.cfg.injectDisconnectAfter {
                print("FAULT DISCONNECT \(id) after \(count) sends")
                fflush(stdout)
                conn.cancel()
            }
        })
    }

    private func buildEnvelope(advanceSeq: Bool) -> SnapshotEnvelope {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let phase = Int(Date().timeIntervalSince(startTime) / 10.0) % 4

        let agents: [AgentSnapshot]
        switch cfg.scenario {
        case "local":
            agents = localScanner.scan()
        case "file":
            agents = Self.loadAgentsFile(path: cfg.agentsFilePath)?.agents ?? (cachedAgents ?? [])
        case "quiet":
            agents = [
                AgentSnapshot(id: 0x1693, source: "codex", cwdBasename: "core", activity: AgentActivity(state: .idle), stateSinceMs: nowMs - 300_000, createdMs: nowMs - 900_000, toolCalls: 26, tokens: 31_200),
                AgentSnapshot(id: 0xae93, source: "claude-code", cwdBasename: "docs", activity: AgentActivity(state: .idle), stateSinceMs: nowMs - 240_000, createdMs: nowMs - 700_000, toolCalls: 9, tokens: 8_900),
            ]
        case "busy":
            agents = [
                AgentSnapshot(id: 0x87a5, source: "codex", cwdBasename: "api", activity: AgentActivity(state: .requiresAction), stateSinceMs: nowMs - 25_000, createdMs: nowMs - 600_000, toolCalls: 19 + phase, tokens: 18_400 + phase * 1_000),
                AgentSnapshot(id: 0x9aff, source: "claude-code", cwdBasename: "watch", activity: AgentActivity(state: .running, tool: phase % 2 == 0 ? .edit : .bash), stateSinceMs: nowMs - 10_000, createdMs: nowMs - 520_000, toolCalls: 14 + phase, tokens: 12_100 + phase * 800),
                AgentSnapshot(id: 0xf10e, source: "antigravity", cwdBasename: "infra", activity: AgentActivity(state: .running, tool: .bash), stateSinceMs: nowMs - 8_000, createdMs: nowMs - 410_000, toolCalls: 7 + phase, tokens: 6_800),
                AgentSnapshot(id: 0x063f, parent: 0x9aff, source: "claude-code", cwdBasename: "tests", activity: AgentActivity(state: .running, tool: .read), stateSinceMs: nowMs - 5_000, createdMs: nowMs - 210_000, toolCalls: 4 + phase, tokens: 4_300),
                AgentSnapshot(id: 0x2453, source: "copilot", cwdBasename: "docs", activity: AgentActivity(state: .running, tool: .search), stateSinceMs: nowMs - 12_000, createdMs: nowMs - 300_000, toolCalls: 5, tokens: 3_100),
                AgentSnapshot(id: 0x14a7, source: "antigravity", cwdBasename: "assets", activity: AgentActivity(state: .requiresAction), stateSinceMs: nowMs - 65_000, createdMs: nowMs - 800_000, toolCalls: 11, tokens: 10_500),
            ]
        default: // demo
            let apiState: AgentState = (phase == 3) ? .running : .requiresAction
            let docsState: AgentState = (phase % 2 == 0) ? .idle : .running
            agents = [
                AgentSnapshot(id: 0x87a5, source: "codex", cwdBasename: "api", activity: AgentActivity(state: apiState, tool: apiState == .running ? .edit : nil), stateSinceMs: nowMs - 45_000, createdMs: nowMs - 600_000, toolCalls: 19 + seq, tokens: 18_400 + seq * 400),
                AgentSnapshot(id: 0x9aff, source: "claude-code", cwdBasename: "watch", activity: AgentActivity(state: .running, tool: phase % 2 == 0 ? .edit : .read), stateSinceMs: nowMs - 12_000, createdMs: nowMs - 520_000, toolCalls: 14 + seq, tokens: 12_100 + seq * 300),
                AgentSnapshot(id: 0xf10e, source: "antigravity", cwdBasename: "infra", activity: AgentActivity(state: .running, tool: .bash), stateSinceMs: nowMs - 8_000, createdMs: nowMs - 410_000, toolCalls: 7 + seq, tokens: 6_800 + seq * 200),
                AgentSnapshot(id: 0x063f, parent: 0x9aff, source: "claude-code", cwdBasename: "tests", activity: AgentActivity(state: .running, tool: .read), stateSinceMs: nowMs - 5_000, createdMs: nowMs - 210_000, toolCalls: 4 + seq, tokens: 4_300),
                AgentSnapshot(id: 0x2453, source: "copilot", cwdBasename: "docs", activity: AgentActivity(state: docsState, tool: docsState == .running ? .search : nil), stateSinceMs: nowMs - 22_000, createdMs: nowMs - 300_000, toolCalls: 5, tokens: 3_100),
                AgentSnapshot(id: 0x1693, source: "codex", cwdBasename: "core", activity: AgentActivity(state: .idle), stateSinceMs: nowMs - 180_000, createdMs: nowMs - 900_000, toolCalls: 26, tokens: 31_200),
                AgentSnapshot(id: 0xae93, source: "opencode", cwdBasename: "scripts", activity: AgentActivity(state: .idle), stateSinceMs: nowMs - 240_000, createdMs: nowMs - 700_000, toolCalls: 9, tokens: 8_900),
                AgentSnapshot(id: 0x14a7, source: "antigravity", cwdBasename: "assets", activity: AgentActivity(state: .requiresAction), stateSinceMs: nowMs - 65_000, createdMs: nowMs - 800_000, toolCalls: 11, tokens: 10_500),
            ]
        }
        return makeEnvelope(agents: agents, advanceSeq: advanceSeq)
    }

    private func makeEnvelope(agents: [AgentSnapshot], advanceSeq: Bool) -> SnapshotEnvelope {
        if advanceSeq && seq < Int.max {
            seq += 1
            persistSeqIfConfigured()
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let machine = MachineInfo(name: cfg.machineName, os: .macos)
        let totalTokens = agents.reduce(0) { $0 + $1.tokens }
        let totalCalls = agents.reduce(0) { $0 + $1.toolCalls }
        let today = TodaySummary(day: "2026-12-25", tokens: totalTokens, toolCalls: totalCalls)
        let clampedSeq = max(1, seq)
        let candidate = SnapshotEnvelope(
            sessionId: cfg.sessionId,
            seq: clampedSeq,
            nowMs: nowMs,
            machine: machine,
            agents: agents,
            today: today
        )
        if let encoded = try? candidate.encodeLine(), encoded.count <= Self.maxOutboundLineBytes {
            return candidate
        }
        // Keep outbound JSONL frames strictly within RelayService's 64KB line cap by prioritizing active alerts.
        let ordered = agents.sorted { a, b in
            if a.activity.state.priorityRank != b.activity.state.priorityRank {
                return a.activity.state.priorityRank < b.activity.state.priorityRank
            }
            return a.stateSinceMs > b.stateSinceMs
        }
        var lo = 0
        var hi = ordered.count
        var best: SnapshotEnvelope?
        while lo <= hi {
            let mid = (lo + hi) / 2
            let trial = SnapshotEnvelope(
                sessionId: cfg.sessionId,
                seq: clampedSeq,
                nowMs: nowMs,
                machine: machine,
                agents: Array(ordered.prefix(mid)),
                today: today
            )
            if let line = try? trial.encodeLine(), line.count <= Self.maxOutboundLineBytes {
                best = trial
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        if let best {
            fputs("SERVER WARN: trimmed outbound snapshot from \(agents.count) to \(best.agents.count) agents to stay within \(Self.maxOutboundLineBytes)B\n", stderr)
            return best
        }
        // Even an empty snapshot exceeded the budget (e.g. extreme machineName); emit a minimal safe fallback.
        let safeMachine = MachineInfo(name: String(cfg.machineName.prefix(64)), os: .macos)
        let fallback = SnapshotEnvelope(sessionId: cfg.sessionId, seq: clampedSeq, nowMs: nowMs, machine: safeMachine, agents: [], today: today)
        if let line = try? fallback.encodeLine(), line.count <= Self.maxOutboundLineBytes {
            fputs("SERVER WARN: empty snapshot exceeded \(Self.maxOutboundLineBytes)B; truncating machine name and omitting agents\n", stderr)
            return fallback
        }
        let bare = SnapshotEnvelope(sessionId: cfg.sessionId, seq: clampedSeq, nowMs: nowMs, machine: MachineInfo(name: "", os: .macos), agents: [], today: today)
        fputs("SERVER WARN: empty snapshot exceeded \(Self.maxOutboundLineBytes)B even after prefix(64); using empty machine name\n", stderr)
        return bare
    }
}

let config = ServerConfig.parse(CommandLine.arguments)
let server = WatchWatchServer(cfg: config)
do {
    try server.start()
} catch {
    fputs("Failed to start server: \(error)\n", stderr)
    exit(1)
}
dispatchMain()
