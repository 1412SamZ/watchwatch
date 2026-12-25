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
                  --scenario <local|demo|quiet|busy>  Agent data source (use 'local' for real Codex/Antigravity/Claude logs)
                  --local-hours <num>                 Lookback window for --scenario local (default: 24)
                  --local-active-sec <sec>            Idle timeout for --scenario local (default: 120)
                  --loopback | --lan            Bind to 127.0.0.1 (default) or all LAN interfaces
                  --tls-p12 <path>              Enable TLS with PKCS#12 server identity
                  --tls-password <pw>           PKCS#12 password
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
    var connCreatedAt: [ObjectIdentifier: Date] = [:]
    var recvBuffers: [ObjectIdentifier: Data] = [:]
    var sentPerConn: [ObjectIdentifier: Int] = [:]
    var seq: Int = 0
    var emittedTotal: Int = 0
    var timer: DispatchSourceTimer?
    var lastPushTime: Date = .distantPast
    var startTime: Date = Date()
    var lastVisualKey: String = ""
    var cachedAgents: [AgentSnapshot]?
    var isScanning: Bool = false
    let localScanner: LocalAgentScanner

    init(cfg: ServerConfig) {
        self.cfg = cfg
        self.localScanner = LocalAgentScanner(options: .init(
            lookbackSeconds: cfg.localLookbackHours * 3600,
            activeThresholdSeconds: cfg.localActiveSeconds,
            maxSessions: 12
        ))
        self.seq = Self.loadPersistedSeq(path: cfg.seqFilePath, sessionId: cfg.sessionId)
    }

    private static func loadPersistedSeq(path: String?, sessionId: String) -> Int {
        guard let path, let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let map = try? JSONDecoder().decode([String: Int].self, from: data) else {
            return 0
        }
        return max(0, map[sessionId] ?? 0)
    }

    private func persistSeqIfConfigured() {
        guard let path = cfg.seqFilePath else { return }
        let url = URL(fileURLWithPath: path)
        var map: [String: Int] = [:]
        if let data = try? Data(contentsOf: url),
           let existing = try? JSONDecoder().decode([String: Int].self, from: data) {
            map = existing
        }
        if (map[cfg.sessionId] ?? 0) < seq {
            map[cfg.sessionId] = seq
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let encoded = try? JSONEncoder().encode(map) {
                try? encoded.write(to: url, options: .atomic)
            }
        }
    }

    func start() throws {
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
                print("watchwatch-server READY [\(mode)] \(bind):\(self.cfg.port) session=\(self.cfg.sessionId) scenario=\(self.cfg.scenario) coalesce=\(Int(self.cfg.coalesceSeconds))s heartbeat=\(Int(self.cfg.heartbeatSeconds))s")
                fflush(stdout)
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
        if cfg.scenario == "local" {
            triggerBackgroundScan(pushImmediatelyToNewClient: false)
        }
        startTicker()
    }

    private func handleConnection(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        connections[id] = conn
        connCreatedAt[id] = Date()
        recvBuffers[id] = Data()
        sentPerConn[id] = 0

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.readyConnections.insert(id)
                self.connCreatedAt.removeValue(forKey: id)
                print("CLIENT CONNECTED \(id) (ready=\(self.readyConnections.count)/\(self.connections.count))")
                fflush(stdout)
                self.receiveLine(conn)
                if self.cfg.scenario == "local" {
                    if let cached = self.cachedAgents {
                        self.pushSnapshot(to: conn, id: id, envelope: self.makeEnvelope(agents: cached, advanceSeq: self.seq == 0))
                        self.triggerBackgroundScan(pushImmediatelyToNewClient: false)
                    } else {
                        self.triggerBackgroundScan(pushImmediatelyToNewClient: true)
                    }
                } else {
                    self.pushSnapshot(to: conn, id: id, envelope: self.buildEnvelope(advanceSeq: self.seq == 0))
                }
            case .failed, .cancelled:
                self.connections.removeValue(forKey: id)
                self.readyConnections.remove(id)
                self.connCreatedAt.removeValue(forKey: id)
                self.recvBuffers.removeValue(forKey: id)
                self.sentPerConn.removeValue(forKey: id)
                print("CLIENT DISCONNECTED \(id) (remaining=\(self.connections.count))")
                fflush(stdout)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func receiveLine(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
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
            print("CLIENT RESUME \(id) session=\(req.sessionId ?? "nil") last_seq=\(req.lastSeq) server_seq=\(seq)")
            fflush(stdout)
            if req.sessionId == cfg.sessionId && req.lastSeq >= seq {
                // Fast-forward monotonically so restarting the server never stalls the client on ignoredStale.
                let jumped = req.lastSeq > seq
                seq = req.lastSeq
                if jumped {
                    persistSeqIfConfigured()
                    print("SEQ FAST-FORWARD -> \(seq)")
                    fflush(stdout)
                }
                if cfg.scenario == "local" {
                    if let cached = cachedAgents {
                        pushSnapshot(to: conn, id: id, envelope: makeEnvelope(agents: cached, advanceSeq: true))
                    } else {
                        triggerBackgroundScan(pushImmediatelyToNewClient: true)
                    }
                } else {
                    pushSnapshot(to: conn, id: id, envelope: buildEnvelope(advanceSeq: true))
                }
            }
        case .unknown:
            break
        }
    }

    private func startTicker() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval: Double = (cfg.scenario == "local") ? 2.0 : 1.0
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
        if cfg.scenario == "local" {
            triggerBackgroundScan(pushImmediatelyToNewClient: false)
            return
        }
        let elapsed = now.timeIntervalSince(startTime)
        if cfg.injectSilenceSeconds > 0 && seq >= 1 && elapsed < cfg.injectSilenceSeconds {
            return
        }
        let probe = buildEnvelope(advanceSeq: false)
        maybeBroadcast(agents: probe.agents, forceInitial: false)
    }

    private func triggerBackgroundScan(pushImmediatelyToNewClient: Bool) {
        guard !isScanning else { return }
        isScanning = true
        let scanner = self.localScanner
        scanQueue.async { [weak self] in
            let scanned = scanner.scan()
            guard let self else { return }
            self.queue.async {
                self.isScanning = false
                let wasEmpty = (self.cachedAgents == nil)
                self.cachedAgents = scanned
                guard !self.readyConnections.isEmpty else { return }
                self.maybeBroadcast(agents: scanned, forceInitial: pushImmediatelyToNewClient || wasEmpty)
            }
        }
    }

    private func maybeBroadcast(agents: [AgentSnapshot], forceInitial: Bool) {
        let now = Date()
        let elapsed = now.timeIntervalSince(startTime)

        // Fault injection: simulate long silence after initial frame
        if cfg.injectSilenceSeconds > 0 && seq >= 1 && elapsed < cfg.injectSilenceSeconds {
            return
        }

        let visualKey = agents.map { "\($0.id):\($0.label ?? ""):\($0.activity.state.rawValue):\($0.activity.tool?.kind.rawValue ?? "-")" }.joined(separator: ",")
        let sinceLast = now.timeIntervalSince(lastPushTime)

        let dirtyReady = (visualKey != lastVisualKey) && (sinceLast >= cfg.coalesceSeconds)
        let heartbeatDue = sinceLast >= cfg.heartbeatSeconds

        guard forceInitial || dirtyReady || heartbeatDue else { return }
        lastVisualKey = visualKey
        lastPushTime = now

        let envelope = makeEnvelope(agents: agents, advanceSeq: true)
        emittedTotal += 1

        // Fault injection: packet drop
        if cfg.injectDropRate > 0 && Double.random(in: 0..<1) < cfg.injectDropRate && envelope.seq > 1 {
            print("FAULT DROP seq=\(envelope.seq)")
            fflush(stdout)
            return
        }

        for id in readyConnections {
            if let conn = connections[id] {
                pushSnapshot(to: conn, id: id, envelope: envelope)
            }
        }

        if cfg.maxSnapshots > 0 && emittedTotal >= cfg.maxSnapshots {
            print("Reached maxSnapshots=\(cfg.maxSnapshots), exiting cleanly.")
            fflush(stdout)
            exit(0)
        }
    }

    private func pushSnapshot(to conn: NWConnection, id: ObjectIdentifier, envelope: SnapshotEnvelope) {
        guard let line = try? envelope.encodeLine() else { return }
        conn.send(content: line, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            if let err {
                print("SEND ERR \(id): \(err)")
                return
            }
            let count = (self.sentPerConn[id] ?? 0) + 1
            self.sentPerConn[id] = count
            print("EMIT seq=\(envelope.seq) agents=\(envelope.agents.count) bytes=\(line.count) -> \(id) (#\(count))")
            fflush(stdout)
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
        if advanceSeq {
            seq += 1
            persistSeqIfConfigured()
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let totalTokens = agents.reduce(0) { $0 + $1.tokens }
        let totalCalls = agents.reduce(0) { $0 + $1.toolCalls }
        return SnapshotEnvelope(
            sessionId: cfg.sessionId,
            seq: max(1, seq),
            nowMs: nowMs,
            machine: MachineInfo(name: cfg.machineName, os: .macos),
            agents: agents,
            today: TodaySummary(day: "2026-12-25", tokens: totalTokens, toolCalls: totalCalls)
        )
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
