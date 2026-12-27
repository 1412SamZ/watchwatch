import Foundation

public enum WatchWatchProtocol {
    public static let version: Int = 2
    public static let bonjourType: String = "_watchwatch._tcp"
    public static let defaultPort: UInt16 = 47821

    /// Relaxed low-power timing parameters tuned for zero false reconnects.
    public static let defaultCoalesceSeconds: TimeInterval = 5
    public static let defaultHeartbeatSeconds: TimeInterval = 60
    public static let defaultSilenceLimitSeconds: TimeInterval = 300
    /// Connection racing & liveness constants (zero secret / zero polling when backgrounded).
    public static let maxLineBytes: Int = 65_536
    public static let pingIntervalSeconds: TimeInterval = 15
    public static let pingTimeoutSeconds: TimeInterval = 6
    public static let happyEyeballsStaggerSeconds: TimeInterval = 0.15
    public static let connectAttemptTimeoutSeconds: TimeInterval = 4.0
    public static let handshakeTimeoutSeconds: TimeInterval = 8.0
}

public enum OsKind: String, Codable, Sendable, Equatable, Hashable {
    case macos
    case linux
    case windows
    case other

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? "other"
        self = OsKind(rawValue: raw) ?? .other
    }
}

public struct MachineInfo: Codable, Sendable, Equatable {
    public let name: String
    public let os: OsWrapper

    public struct OsWrapper: Codable, Sendable, Equatable {
        public let kind: OsKind
        public init(kind: OsKind) { self.kind = kind }
    }

    public init(name: String, os: OsKind) {
        self.name = name
        self.os = OsWrapper(kind: os)
    }
}

public enum AgentState: String, Codable, Sendable, Equatable, Hashable {
    case requiresAction = "requires_action"
    case running
    case idle
    case unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? "unknown"
        self = AgentState(rawValue: raw) ?? .unknown
    }

    /// Priority ordering for Watch viewport allocation: alert -> active -> idle -> unknown.
    public var priorityRank: Int {
        switch self {
        case .requiresAction: return 0
        case .running: return 1
        case .idle: return 2
        case .unknown: return 3
        }
    }

    public var shortLabel: String {
        switch self {
        case .requiresAction: return "REQ"
        case .running: return "RUN"
        case .idle: return "IDLE"
        case .unknown: return "UNK"
        }
    }
}

public enum ToolKind: String, Codable, Sendable, Equatable, Hashable {
    case edit
    case read
    case bash
    case search
    case task
    case other

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? "other"
        self = ToolKind(rawValue: raw) ?? .other
    }

    public var displayName: String {
        switch self {
        case .edit: return "Edit"
        case .read: return "Read"
        case .bash: return "Bash"
        case .search: return "Grep"
        case .task: return "Task"
        case .other: return "Work"
        }
    }
}

public struct AgentActivity: Codable, Sendable, Equatable, Hashable {
    public let state: AgentState
    public let tool: ToolWrapper?

    public struct ToolWrapper: Codable, Sendable, Equatable, Hashable {
        public let kind: ToolKind
        public init(kind: ToolKind) { self.kind = kind }
    }

    public init(state: AgentState, tool: ToolKind? = nil) {
        self.state = state
        self.tool = tool.map { ToolWrapper(kind: $0) }
    }
}

public struct AgentSnapshot: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: UInt64
    public let parent: UInt64?
    public let source: String
    public let cwdBasename: String?
    public let label: String?
    public let activity: AgentActivity
    public let stateSinceMs: Int64
    public let createdMs: Int64
    public let toolCalls: Int
    public let tokens: Int

    enum CodingKeys: String, CodingKey {
        case id, parent, source, label, activity, tokens
        case cwdBasename = "cwd_basename"
        case stateSinceMs = "state_since_ms"
        case createdMs = "created_ms"
        case toolCalls = "tool_calls"
    }

    public init(
        id: UInt64,
        parent: UInt64? = nil,
        source: String,
        cwdBasename: String? = nil,
        label: String? = nil,
        activity: AgentActivity,
        stateSinceMs: Int64,
        createdMs: Int64,
        toolCalls: Int = 0,
        tokens: Int = 0
    ) {
        self.id = id
        self.parent = parent
        self.source = source
        self.cwdBasename = cwdBasename
        self.label = label
        self.activity = activity
        self.stateSinceMs = stateSinceMs
        self.createdMs = createdMs
        self.toolCalls = toolCalls
        self.tokens = tokens
    }

    public var sourcePrefix: String {
        switch source.lowercased() {
        case "claude-code", "claude": return "cc"
        case "codex": return "cx"
        case "antigravity": return "ag"
        case "copilot": return "cp"
        case "opencode": return "oc"
        case "codewhale": return "cw"
        case "reasonix": return "rx"
        default: return String(source.prefix(2)).lowercased()
        }
    }

    public var badgeTitle: String {
        if let lbl = label, !lbl.isEmpty {
            return lbl
        }
        let shortId = String(format: "%04x", id & 0xFFFF)
        if let cwd = cwdBasename, !cwd.isEmpty {
            return "\(sourcePrefix)·\(cwd)"
        }
        return "\(sourcePrefix)·\(shortId)"
    }

    /// Compact desk nameplate text (preserves real CJK/English titles over raw hex hashes).
    public var deskTitle: String {
        if let lbl = label, !lbl.isEmpty {
            return lbl
        }
        if let cwd = cwdBasename, !cwd.isEmpty {
            return cwd
        }
        return String(format: "%04X", id & 0xFFFF)
    }
}

public struct TodaySummary: Codable, Sendable, Equatable {
    public let day: String
    public let tokens: Int
    public let toolCalls: Int

    enum CodingKeys: String, CodingKey {
        case day, tokens
        case toolCalls = "tool_calls"
    }

    public init(day: String, tokens: Int, toolCalls: Int) {
        self.day = day
        self.tokens = tokens
        self.toolCalls = toolCalls
    }
}

public struct SnapshotEnvelope: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let sessionId: String
    public let seq: Int
    public let nowMs: Int64
    public let machine: MachineInfo
    public let agents: [AgentSnapshot]
    public let today: TodaySummary?
    public let effectiveHbSec: Int?
    public let lastScanAgeSec: Int?
    public let scanOk: Bool?

    enum CodingKeys: String, CodingKey {
        case v, type, seq, machine, agents, today
        case sessionId = "session_id"
        case nowMs = "now_ms"
        case effectiveHbSec = "effective_hb_sec"
        case lastScanAgeSec = "last_scan_age_sec"
        case scanOk = "scan_ok"
    }

    public init(
        v: Int = WatchWatchProtocol.version,
        type: String = "snapshot",
        sessionId: String,
        seq: Int,
        nowMs: Int64,
        machine: MachineInfo,
        agents: [AgentSnapshot],
        today: TodaySummary? = nil,
        effectiveHbSec: Int? = nil,
        lastScanAgeSec: Int? = nil,
        scanOk: Bool? = nil
    ) {
        self.v = v
        self.type = type
        self.sessionId = sessionId
        self.seq = seq
        self.nowMs = nowMs
        self.machine = machine
        self.agents = agents
        self.today = today
        self.effectiveHbSec = effectiveHbSec
        self.lastScanAgeSec = lastScanAgeSec
        self.scanOk = scanOk
    }

    public func encodeLine() throws -> Data {
        let encoder = JSONEncoder()
        var data = try encoder.encode(self)
        data.append(0x0A)
        return data
    }

    public static func decodeLine(_ data: Data) throws -> SnapshotEnvelope {
        let decoder = JSONDecoder()
        return try decoder.decode(SnapshotEnvelope.self, from: data)
    }

    public func toWatchSummary(isDemo: Bool = false) -> WatchSummary {
        let sorted = agents.sorted { a, b in
            if a.activity.state.priorityRank != b.activity.state.priorityRank {
                return a.activity.state.priorityRank < b.activity.state.priorityRank
            }
            if a.stateSinceMs != b.stateSinceMs {
                return a.stateSinceMs > b.stateSinceMs
            }
            return a.id < b.id
        }
        return WatchSummary(
            v: v,
            sessionId: sessionId,
            seq: seq,
            nowMs: nowMs,
            machineName: machine.name,
            agents: sorted,
            todayTokens: today?.tokens ?? 0,
            todayToolCalls: today?.toolCalls ?? 0,
            isDemo: isDemo
        )
    }
}

public struct ResumeRequest: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let clientName: String
    public let sessionId: String?
    public let lastSeq: Int
    public let heartbeatSec: Int?

    enum CodingKeys: String, CodingKey {
        case v, type
        case clientName = "client_name"
        case sessionId = "session_id"
        case lastSeq = "last_seq"
        case heartbeatSec = "heartbeat_sec"
    }

    public init(
        clientName: String,
        sessionId: String?,
        lastSeq: Int,
        heartbeatSec: Int? = nil
    ) {
        self.v = WatchWatchProtocol.version
        self.type = "resume"
        self.clientName = clientName
        self.sessionId = sessionId
        self.lastSeq = lastSeq
        self.heartbeatSec = WatchSyncMode.clampHeartbeatSec(heartbeatSec)
    }

    public func encodeLine() throws -> Data {
        var data = try JSONEncoder().encode(self)
        data.append(0x0A)
        return data
    }
}

/// Lightweight heartbeat frame: never advances `seq`, never writes disk/UserDefaults,
/// and never extends a fixed stream lease.
public struct HeartbeatMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let sessionId: String
    public let seq: Int
    public let effectiveHbSec: Int?
    public let lastScanAgeSec: Int?
    public let scanOk: Bool?
    public let tsMs: Int64

    enum CodingKeys: String, CodingKey {
        case v, type, seq
        case sessionId = "session_id"
        case effectiveHbSec = "effective_hb_sec"
        case lastScanAgeSec = "last_scan_age_sec"
        case scanOk = "scan_ok"
        case tsMs = "ts_ms"
    }

    public init(
        sessionId: String,
        seq: Int,
        effectiveHbSec: Int?,
        lastScanAgeSec: Int? = nil,
        scanOk: Bool? = nil,
        tsMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.v = WatchWatchProtocol.version
        self.type = "hb"
        self.sessionId = sessionId
        self.seq = seq
        self.effectiveHbSec = WatchSyncMode.clampHeartbeatSec(effectiveHbSec)
        self.lastScanAgeSec = lastScanAgeSec
        self.scanOk = scanOk
        self.tsMs = tsMs
    }

    public func encodeLine() throws -> Data {
        var data = try JSONEncoder().encode(self)
        data.append(0x0A)
        return data
    }
}

public struct PingMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let tsMs: Int64

    enum CodingKeys: String, CodingKey {
        case v, type
        case tsMs = "ts_ms"
    }

    public init(tsMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.v = WatchWatchProtocol.version
        self.type = "ping"
        self.tsMs = tsMs
    }

    public func encodeLine() throws -> Data {
        var data = try JSONEncoder().encode(self)
        data.append(0x0A)
        return data
    }
}

public struct PongMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let tsMs: Int64

    enum CodingKeys: String, CodingKey {
        case v, type
        case tsMs = "ts_ms"
    }

    public init(tsMs: Int64) {
        self.v = WatchWatchProtocol.version
        self.type = "pong"
        self.tsMs = tsMs
    }

    public func encodeLine() throws -> Data {
        var data = try JSONEncoder().encode(self)
        data.append(0x0A)
        return data
    }
}

public enum ClientWireMessage: Sendable, Equatable {
    case resume(ResumeRequest)
    case ping(Int64)
    case unknown

    public static func decodeLine(_ data: Data) -> ClientWireMessage {
        struct TypeProbe: Decodable { let type: String }
        guard let probe = try? JSONDecoder().decode(TypeProbe.self, from: data) else {
            return .unknown
        }
        switch probe.type {
        case "resume":
            if let req = try? JSONDecoder().decode(ResumeRequest.self, from: data) {
                return .resume(req)
            }
        case "ping":
            if let ping = try? JSONDecoder().decode(PingMessage.self, from: data) {
                return .ping(ping.tsMs)
            }
        default:
            break
        }
        return .unknown
    }
}

public enum ServerWireMessage: Sendable, Equatable {
    case snapshot(SnapshotEnvelope)
    case hb(HeartbeatMessage)
    case pong(Int64)
    case unknown

    public static func decodeLine(_ data: Data) -> ServerWireMessage {
        struct TypeProbe: Decodable { let type: String }
        guard let probe = try? JSONDecoder().decode(TypeProbe.self, from: data) else {
            return .unknown
        }
        switch probe.type {
        case "hb":
            if let hb = try? JSONDecoder().decode(HeartbeatMessage.self, from: data) {
                return .hb(hb)
            }
        case "snapshot":
            if let env = try? JSONDecoder().decode(SnapshotEnvelope.self, from: data) {
                return .snapshot(env)
            }
        case "pong":
            if let pong = try? JSONDecoder().decode(PongMessage.self, from: data) {
                return .pong(pong.tsMs)
            }
        default:
            break
        }
        return .unknown
    }
}

/// Sanitized, zero-secret summary transferred over WatchConnectivity.
/// Strictly omits host IPs, TLS fingerprints, pairing tokens, and transcripts.
public struct WatchSummary: Codable, Sendable, Equatable {
    public let v: Int
    public let sessionId: String
    public let seq: Int
    public let nowMs: Int64
    public let machineName: String
    public let agents: [AgentSnapshot]
    public let todayTokens: Int
    public let todayToolCalls: Int
    public let isDemo: Bool

    public init(
        v: Int = WatchWatchProtocol.version,
        sessionId: String,
        seq: Int,
        nowMs: Int64,
        machineName: String,
        agents: [AgentSnapshot],
        todayTokens: Int = 0,
        todayToolCalls: Int = 0,
        isDemo: Bool = false
    ) {
        self.v = v
        self.sessionId = sessionId
        self.seq = seq
        self.nowMs = nowMs
        self.machineName = machineName
        self.agents = agents
        self.todayTokens = todayTokens
        self.todayToolCalls = todayToolCalls
        self.isDemo = isDemo
    }

    public var requiresActionCount: Int {
        agents.reduce(0) { $0 + ($1.activity.state == .requiresAction ? 1 : 0) }
    }

    public var runningCount: Int {
        agents.reduce(0) { $0 + ($1.activity.state == .running ? 1 : 0) }
    }

    public var idleCount: Int {
        agents.reduce(0) { $0 + ($1.activity.state == .idle || $1.activity.state == .unknown ? 1 : 0) }
    }

    public func childCount(for parentId: UInt64) -> Int {
        agents.reduce(0) { $0 + ($1.parent == parentId ? 1 : 0) }
    }

    /// Compact signature of visual state; when unchanged, Watch performs 0 redundant redraws.
    public var visualSignature: String {
        let parts = agents.map { a in
            "\(a.id):\(a.label ?? ""):\(a.activity.state.rawValue):\(a.activity.tool?.kind.rawValue ?? "-"):\(a.tokens / 2000)"
        }
        return "\(sessionId)|\(parts.joined(separator: ","))"
    }

    public func toApplicationContextDictionary() throws -> [String: Any] {
        let data = try JSONEncoder().encode(self)
        return ["summary_json": data, "v": v, "seq": seq]
    }

    public static func fromApplicationContextDictionary(_ dict: [String: Any]) -> WatchSummary? {
        guard let data = dict["summary_json"] as? Data else { return nil }
        return try? JSONDecoder().decode(WatchSummary.self, from: data)
    }

    public static func demoSnapshot(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> WatchSummary {
        let agents: [AgentSnapshot] = [
            AgentSnapshot(
                id: 0x87a5,
                source: "codex",
                cwdBasename: "api",
                activity: AgentActivity(state: .requiresAction),
                stateSinceMs: nowMs - 45_000,
                createdMs: nowMs - 600_000,
                toolCalls: 19,
                tokens: 18_400
            ),
            AgentSnapshot(
                id: 0x9aff,
                source: "claude-code",
                cwdBasename: "watch",
                activity: AgentActivity(state: .running, tool: .edit),
                stateSinceMs: nowMs - 12_000,
                createdMs: nowMs - 520_000,
                toolCalls: 14,
                tokens: 12_100
            ),
            AgentSnapshot(
                id: 0xf10e,
                source: "antigravity",
                cwdBasename: "infra",
                activity: AgentActivity(state: .running, tool: .bash),
                stateSinceMs: nowMs - 8_000,
                createdMs: nowMs - 410_000,
                toolCalls: 7,
                tokens: 6_800
            ),
            AgentSnapshot(
                id: 0x063f,
                parent: 0x9aff,
                source: "claude-code",
                cwdBasename: "tests",
                activity: AgentActivity(state: .running, tool: .read),
                stateSinceMs: nowMs - 5_000,
                createdMs: nowMs - 210_000,
                toolCalls: 4,
                tokens: 4_300
            ),
            AgentSnapshot(
                id: 0x2453,
                source: "copilot",
                cwdBasename: "docs",
                activity: AgentActivity(state: .running, tool: .search),
                stateSinceMs: nowMs - 22_000,
                createdMs: nowMs - 300_000,
                toolCalls: 5,
                tokens: 3_100
            ),
            AgentSnapshot(
                id: 0x1693,
                source: "codex",
                cwdBasename: "core",
                activity: AgentActivity(state: .idle),
                stateSinceMs: nowMs - 180_000,
                createdMs: nowMs - 900_000,
                toolCalls: 26,
                tokens: 31_200
            ),
            AgentSnapshot(
                id: 0xae93,
                source: "opencode",
                cwdBasename: "scripts",
                activity: AgentActivity(state: .idle),
                stateSinceMs: nowMs - 240_000,
                createdMs: nowMs - 700_000,
                toolCalls: 9,
                tokens: 8_900
            ),
            AgentSnapshot(
                id: 0x14a7,
                source: "antigravity",
                cwdBasename: "assets",
                activity: AgentActivity(state: .requiresAction),
                stateSinceMs: nowMs - 65_000,
                createdMs: nowMs - 800_000,
                toolCalls: 11,
                tokens: 10_500
            ),
        ]
        return SnapshotEnvelope(
            sessionId: "ww-demo-01",
            seq: 1,
            nowMs: nowMs,
            machine: MachineInfo(name: "studio-mac", os: .macos),
            agents: agents,
            today: TodaySummary(day: "2026-12-25", tokens: 95_300, toolCalls: 95)
        ).toWatchSummary(isDemo: true)
    }
}

public enum WatchSyncMode: String, CaseIterable, Codable, Sendable, Equatable {
    case eco
    case balanced

    public var displayName: String {
        switch self {
        case .eco: return "省电"
        case .balanced: return "均衡"
        }
    }

    public var shortLabel: String {
        switch self {
        case .eco: return "省电"
        case .balanced: return "均衡"
        }
    }

    public var subtitle: String {
        switch self {
        case .eco: return "仅抬腕时更新"
        case .balanced: return "亮屏保持最新 · 默认"
        }
    }

    public var badgeText: String? {
        switch self {
        case .eco: return nil
        case .balanced: return "推荐"
        }
    }

    public var heartbeatSeconds: Int? {
        switch self {
        case .eco: return nil
        case .balanced: return 6
        }
    }

    /// Migrates persisted legacy values (e.g. removed `"turbo"`) safely to `.balanced`.
    public static func fromStoredRawValue(_ raw: String?) -> WatchSyncMode {
        guard let raw, let mode = WatchSyncMode(rawValue: raw) else {
            return .balanced
        }
        return mode
    }

    public static func clampHeartbeatSec(_ raw: Int?) -> Int? {
        guard let raw, raw > 0 else { return nil }
        return min(60, max(3, raw))
    }
}

public enum WatchConnectionHUDState: String, Sendable, Equatable {
    case live
    case syncing
    case stale
    case offline
}

public enum WatchStreamPolicy {
    public static let streamLeaseSeconds: TimeInterval = 18.0
    public static let foregroundRenewSeconds: TimeInterval = 20.0
    public static let fastRetryDelaySeconds: TimeInterval = 3.0
    public static let fastRetryMaxAttempts: Int = 6
    public static let slowRetryDelaySeconds: TimeInterval = 20.0
    public static let maxScanAgeSeconds: Int = 10
    public static let watchRefreshWatchdogSeconds: TimeInterval = 10.0

    /// Returns missed-heartbeat staleness threshold, or `nil` in Eco / unnegotiated mode.
    public static func staleThresholdSeconds(effectiveHeartbeatSec: Int?) -> TimeInterval? {
        guard let hb = WatchSyncMode.clampHeartbeatSec(effectiveHeartbeatSec) else { return nil }
        let grace: TimeInterval = (hb <= 3) ? 2.5 : 3.0
        return Double(hb) + grace
    }

    /// Safely converts `UIApplication.backgroundTimeRemaining` into bounded integer seconds.
    /// Returns `nil` when foregrounded (`DBL_MAX` / `.greatestFiniteMagnitude`, `.infinity`, negative, or NaN)
    /// because `DBL_MAX.isFinite` is `true` in IEEE 754 and traps `Int(...)`.
    public static func safeBackgroundRemainingSeconds(_ raw: TimeInterval) -> Int? {
        guard raw.isFinite, raw >= 0, raw <= 3600 else { return nil }
        return Int(raw.rounded())
    }

    /// Returns true when Watch should send its next periodic in-lease `sync` RPC
    /// for Balanced (6s) or any negotiated cadence. Eco / `nil` always returns `false`.
    public static func isSyncDue(
        isSceneActive: Bool,
        hasActiveLease: Bool,
        isWaiting: Bool,
        cadenceSec: Int?,
        elapsedSinceLastSyncSec: TimeInterval?
    ) -> Bool {
        guard isSceneActive, hasActiveLease, !isWaiting,
              let hb = WatchSyncMode.clampHeartbeatSec(cadenceSec),
              let elapsed = elapsedSinceLastSyncSec,
              elapsed >= Double(hb) else {
            return false
        }
        return true
    }

    /// Evaluates optional server scan-liveness proof. Returns `nil` when omitted (legacy server / non-local scenario).
    public static func isScanHealthy(scanOk: Bool?, lastScanAgeSec: Int?) -> Bool? {
        if let scanOk {
            return scanOk
        }
        if let lastScanAgeSec {
            return lastScanAgeSec <= maxScanAgeSeconds
        }
        return nil
    }

    /// Mutually exclusive HUD state derivation driven by monotonic elapsed time and optional scan liveness.
    public static func evaluateHUDState(
        hasFreshLease: Bool,
        isSyncingFast: Bool,
        isSlowOffline: Bool,
        effectiveHeartbeatSec: Int?,
        elapsedSinceLivenessSec: TimeInterval?,
        scanHealthy: Bool? = nil
    ) -> WatchConnectionHUDState {
        if hasFreshLease {
            if scanHealthy == false {
                return .stale
            }
            if let threshold = staleThresholdSeconds(effectiveHeartbeatSec: effectiveHeartbeatSec),
               let elapsed = elapsedSinceLivenessSec,
               elapsed > threshold {
                return .stale
            }
            return .live
        }
        if isSlowOffline {
            return .offline
        }
        if isSyncingFast {
            return .syncing
        }
        return .stale
    }
}

/// Minimal 3-state Watch-side lease lifecycle: idle, waiting for a new stream `sync`, or active lease.
public enum WatchLeaseState: Equatable, Sendable {
    case idle
    case waiting(reqId: UInt64)
    case active(reqId: UInt64)

    public var activeReqId: UInt64? {
        if case .active(let id) = self { return id }
        return nil
    }

    public var trackedReqId: UInt64? {
        switch self {
        case .waiting(let id), .active(let id):
            return id
        case .idle:
            return nil
        }
    }
}

/// Visual presentation phase decoupled from network HUD / watchdog timers.
/// Prevents bright stale frames from flashing on wrist-raise before fresh confirmation arrives.
public enum WatchPresentationPhase: String, Equatable, Sendable {
    case resting
    case waking
    case ready
    case cached

    /// Returns the immediate phase when Watch becomes active (normal luminance).
    /// Demo snapshots return straight to `.ready` instead of staying stuck in `.resting`.
    public static func onSceneActivated(
        isLuminanceReduced: Bool,
        isDemo: Bool,
        hasDebugPhaseOverride: Bool,
        current: WatchPresentationPhase
    ) -> WatchPresentationPhase {
        if hasDebugPhaseOverride { return current }
        if isLuminanceReduced { return .resting }
        return isDemo ? .ready : .waking
    }

    /// 18 unique cozy office wake-up phrases (deduplicated from the 20 user-approved picks).
    public static let wakePhrases: [String] = [
        "开灯中…", "探个头…", "叫醒中…", "瞄一眼…", "冒个泡…", "点名中…",
        "揉揉眼…", "伸懒腰…", "上工中…", "串个门…", "探头中…", "偷偷看…",
        "查岗中…", "来啦…", "敲敲门…", "揉眼中…", "开门啦…", "嗨呀…",
    ]

    public static func wakePhrase(at index: Int) -> String {
        let count = wakePhrases.count
        let normalized = ((index % count) + count) % count
        return wakePhrases[normalized]
    }
}

/// Bounded coalescing retry budget for WatchConnectivity `updateApplicationContext` (`e=7006`).
/// Opportunistic flushes never reset the attempt budget; only success or a real install-recovery event does.
public struct WatchContextRetryBudget: Sendable, Equatable {
    public let delaysSeconds: [TimeInterval]
    public private(set) var attemptsUsed: Int = 0
    public private(set) var hasPending: Bool = false

    public init(delaysSeconds: [TimeInterval] = [3.0, 8.0, 20.0, 60.0]) {
        self.delaysSeconds = delaysSeconds
    }

    public mutating func clear() {
        hasPending = false
        attemptsUsed = 0
    }

    /// Records a retryable failure (`e=7006` / not activated) and returns the next backoff delay, or `nil` when exhausted.
    public mutating func recordFailureAndNextDelay() -> TimeInterval? {
        hasPending = true
        guard attemptsUsed < delaysSeconds.count else { return nil }
        let delay = delaysSeconds[attemptsUsed]
        attemptsUsed += 1
        return delay
    }

    /// Decides whether an opportunistic trigger (`app_active`, `reach_change`, Watch RPC) or recovery event (`force=true`)
    /// should flush the pending snapshot now without resetting the budget on opportunistic triggers.
    public mutating func consumeFlush(
        forceRecovery: Bool,
        elapsedSinceLastAttemptSec: TimeInterval?,
        minOpportunisticIntervalSec: TimeInterval = 10.0
    ) -> Bool {
        guard hasPending else { return false }
        if forceRecovery {
            attemptsUsed = 0
            return true
        }
        guard attemptsUsed < delaysSeconds.count else { return false }
        if let elapsed = elapsedSinceLastAttemptSec, elapsed < minOpportunisticIntervalSec {
            return false
        }
        attemptsUsed += 1
        return true
    }
}

/// Guards iPhone-side Watch session identity against transient `isWatchAppInstalled == false`
/// readings (observed on iOS 27.2 right after Watch becomes unreachable) while preserving
/// real unpair and reinstall-directory-change retirement.
public struct WatchIdentityGuard: Sendable, Equatable {
    public enum Decision: Equatable, Sendable {
        case ignore
        case ok
        case pendingUninstall
        case retire(reason: String)
    }

    public private(set) var hasConfirmedPaired: Bool = false
    public private(set) var lastConfirmedDirPath: String = ""
    public private(set) var pendingUninstallVerification: Bool = false

    public init() {}

    public mutating func evaluate(
        isActivated: Bool,
        isPaired: Bool,
        isWatchAppInstalled: Bool,
        watchDirectoryPath: String
    ) -> Decision {
        guard isActivated else { return .ignore }
        if !isPaired {
            pendingUninstallVerification = false
            lastConfirmedDirPath = ""
            if hasConfirmedPaired {
                hasConfirmedPaired = false
                return .retire(reason: "unpaired")
            }
            return .ok
        }
        hasConfirmedPaired = true
        if !isWatchAppInstalled {
            pendingUninstallVerification = true
            return .pendingUninstall
        }
        pendingUninstallVerification = false
        guard !watchDirectoryPath.isEmpty else {
            return .ok
        }
        if !lastConfirmedDirPath.isEmpty && lastConfirmedDirPath != watchDirectoryPath {
            lastConfirmedDirPath = watchDirectoryPath
            return .retire(reason: "identity_changed")
        }
        lastConfirmedDirPath = watchDirectoryPath
        return .ok
    }

    /// Clears a pending uninstall suspicion once a valid Watch->iPhone RPC arrives.
    public mutating func confirmWatchAlive() {
        pendingUninstallVerification = false
    }
}

/// iPhone-side session gate tracking one random per-process Watch `watch_session_id`,
/// one monotonic in-process `req_id`, and a bounded ring of retired session IDs.
public struct RelayWatchSessionGate: Sendable {
    public enum RefreshDecision: Equatable, Sendable {
        case accept(supersedePrevious: Bool)
        case idempotent
        case ignore
    }

    public enum StopDecision: Equatable, Sendable {
        case stop(sessionId: String, reqId: UInt64)
        case preStopped(sessionId: String, reqId: UInt64)
        case ignore
    }

    public private(set) var activeSessionId: String?
    public private(set) var activeReqId: UInt64 = 0
    public private(set) var isLeaseActive: Bool = false
    public private(set) var retiredSessionIds: [String] = []
    private var preStoppedReqIds: [String: UInt64] = [:]
    private var preStoppedOrder: [String] = []
    public let maxRetiredCount: Int

    public init(maxRetiredCount: Int = 8) {
        self.maxRetiredCount = max(1, maxRetiredCount)
    }

    public var hasActiveLease: Bool {
        activeSessionId != nil && isLeaseActive
    }

    public func matchesActive(sessionId: String, reqId: UInt64) -> Bool {
        activeSessionId == sessionId && activeReqId == reqId && isLeaseActive
    }

    private mutating func recordRetired(_ sessionId: String) {
        guard !sessionId.isEmpty else { return }
        if let idx = retiredSessionIds.firstIndex(of: sessionId) {
            retiredSessionIds.remove(at: idx)
        }
        retiredSessionIds.append(sessionId)
        if retiredSessionIds.count > maxRetiredCount {
            retiredSessionIds.removeFirst(retiredSessionIds.count - maxRetiredCount)
        }
    }

    private mutating func recordPreStop(sessionId: String, reqId: UInt64) {
        let prev = preStoppedReqIds[sessionId] ?? 0
        preStoppedReqIds[sessionId] = max(prev, reqId)
        if let idx = preStoppedOrder.firstIndex(of: sessionId) {
            preStoppedOrder.remove(at: idx)
        }
        preStoppedOrder.append(sessionId)
        if preStoppedOrder.count > maxRetiredCount {
            let evicted = preStoppedOrder.removeFirst()
            preStoppedReqIds.removeValue(forKey: evicted)
        }
    }

    public mutating func evaluateRefresh(sessionId: String?, reqId: UInt64?) -> RefreshDecision {
        guard let sessionId, !sessionId.isEmpty, let reqId, reqId > 0 else {
            return .ignore
        }
        if retiredSessionIds.contains(sessionId) {
            return .ignore
        }
        if let stoppedWatermark = preStoppedReqIds[sessionId] {
            if reqId <= stoppedWatermark {
                return .ignore
            }
            preStoppedReqIds.removeValue(forKey: sessionId)
            preStoppedOrder.removeAll { $0 == sessionId }
        }
        if activeSessionId == sessionId {
            if reqId < activeReqId {
                return .ignore
            }
            if reqId == activeReqId {
                return isLeaseActive ? .idempotent : .ignore
            }
            activeReqId = reqId
            isLeaseActive = true
            return .accept(supersedePrevious: true)
        }
        let hadPrevious = (activeSessionId != nil)
        if let prev = activeSessionId {
            recordRetired(prev)
        }
        activeSessionId = sessionId
        activeReqId = reqId
        isLeaseActive = true
        return .accept(supersedePrevious: hadPrevious)
    }

    public mutating func evaluateStop(sessionId: String?, reqId: UInt64?) -> StopDecision {
        guard let sessionId, !sessionId.isEmpty, let reqId, reqId > 0 else {
            return .ignore
        }
        guard !retiredSessionIds.contains(sessionId) else {
            return .ignore
        }
        guard let currentSession = activeSessionId, sessionId == currentSession else {
            // Pre-stop arrived with no active session or for a different non-retired session:
            // record a bounded watermark without interrupting the current active session.
            recordPreStop(sessionId: sessionId, reqId: reqId)
            return .preStopped(sessionId: sessionId, reqId: reqId)
        }
        if reqId < activeReqId {
            return .ignore
        }
        if reqId > activeReqId {
            // Pre-stop arrived before a delayed refresh for the same session; block that ID without retiring the session.
            activeReqId = reqId
            isLeaseActive = false
            return .stop(sessionId: sessionId, reqId: reqId)
        }
        isLeaseActive = false
        return .stop(sessionId: sessionId, reqId: reqId)
    }

    /// Ends the current lease (e.g. 18s expiry or drop) while keeping the session identity
    /// so equal-ID retries cannot reopen it and `reqId + 1` renews cleanly.
    public mutating func deactivateLease() {
        isLeaseActive = false
    }

    /// Retires the current Watch session into the bounded ring (`maxRetiredCount`, FIFO eviction)
    /// so delayed messages from the replaced/unpaired Watch cannot hijack a new session.
    public mutating func retireCurrentSession() {
        if let prev = activeSessionId {
            recordRetired(prev)
        }
        activeSessionId = nil
        activeReqId = 0
        isLeaseActive = false
    }
}

/// Single-in-flight retry policy: `3s × 6` fast retries followed by `20s` slow retries.
/// Only a fresh snapshot resets counters; scheduling happens after each attempt completes.
public struct WatchRetryState: Sendable, Equatable {
    public private(set) var fastAttemptsCompleted: Int = 0
    public private(set) var inSlowMode: Bool = false

    public init() {}

    public mutating func nextDelayAfterFailure() -> TimeInterval {
        if fastAttemptsCompleted < WatchStreamPolicy.fastRetryMaxAttempts {
            fastAttemptsCompleted += 1
            return WatchStreamPolicy.fastRetryDelaySeconds
        }
        inSlowMode = true
        return WatchStreamPolicy.slowRetryDelaySeconds
    }

    public mutating func resetOnFreshSnapshot() {
        fastAttemptsCompleted = 0
        inSlowMode = false
    }
}

public enum WatchRefreshStatus: String, Sendable, Equatable {
    case live
    case stopped
    case dropped
    case offline
    case timeout
    case unpaired
    case invalidConfig = "invalid_config"
    case ignored
}

/// Zero-secret Watch -> iPhone RPC contract over WatchConnectivity (`sync` + `stop`).
/// Strictly carries only an action/status string, numeric IDs/cadence, epoch tag, and sanitized WatchSummary.
public enum WatchRefreshProtocol {
    public static let actionKey = "action"
    public static let syncAction = "sync"
    public static let stopAction = "stop"
    public static let statusKey = "status"
    public static let watchSessionIdKey = "watch_session_id"
    public static let reqIdKey = "req_id"
    public static let heartbeatSecKey = "heartbeat_sec"
    public static let effectiveHbSecKey = "effective_hb_sec"
    public static let lastScanAgeSecKey = "last_scan_age_sec"
    public static let scanOkKey = "scan_ok"
    public static let upstreamAgeSecKey = "upstream_age_sec"
    public static let upstreamGenKey = "upstream_gen"
    public static let relayEpochKey = "relay_epoch"

    public static func makeReply(
        status: WatchRefreshStatus,
        summary: WatchSummary?,
        watchSessionId: String? = nil,
        reqId: UInt64? = nil,
        effectiveHbSec: Int? = nil,
        lastScanAgeSec: Int? = nil,
        scanOk: Bool? = nil,
        upstreamAgeSec: Int? = nil,
        upstreamGen: UInt64? = nil,
        relayEpoch: String? = nil
    ) -> [String: Any] {
        var payload: [String: Any] = [statusKey: status.rawValue]
        if let watchSessionId {
            payload[watchSessionIdKey] = watchSessionId
        }
        if let reqId {
            payload[reqIdKey] = reqId
        }
        if let clamped = WatchSyncMode.clampHeartbeatSec(effectiveHbSec) {
            payload[effectiveHbSecKey] = clamped
        }
        if let lastScanAgeSec {
            payload[lastScanAgeSecKey] = lastScanAgeSec
        }
        if let scanOk {
            payload[scanOkKey] = scanOk
        }
        if let upstreamAgeSec {
            payload[upstreamAgeSecKey] = upstreamAgeSec
        }
        if let upstreamGen, upstreamGen > 0 {
            payload[upstreamGenKey] = upstreamGen
        }
        if let relayEpoch, !relayEpoch.isEmpty {
            payload[relayEpochKey] = relayEpoch
        }
        if let summary, let encoded = try? summary.toApplicationContextDictionary() {
            for (k, v) in encoded {
                payload[k] = v
            }
        }
        return payload
    }
}

/// Swift 6 Sendable one-shot wrapper around WCSession's `replyHandler`.
/// Guarantees the underlying closure executes at most once across racing timeout/drop/expiration paths.
public final class WatchReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (([String: Any]) -> Void)?

    public init(_ handler: @escaping ([String: Any]) -> Void) {
        self.handler = handler
    }

    public func reply(_ payload: [String: Any]) {
        let fn: (([String: Any]) -> Void)?
        lock.lock()
        fn = handler
        handler = nil
        lock.unlock()
        fn?(payload)
    }
}

/// Single-slot generation-tagged waiter for Watch->iPhone sync RPCs.
/// Because Watch is single-flight and `RelayWatchSessionGate` drains prior waves on supersede,
/// only one waiter can ever be pending; replacing it replies `.ignored` so no RPC hangs.
public struct WatchRefreshQueue: Sendable {
    public private(set) var generation: UInt64 = 0
    private var waiter: WatchReplyBox?

    public init() {}

    public var isEmpty: Bool { waiter == nil }
    public var count: Int { waiter == nil ? 0 : 1 }

    /// Stores `box` as the active waiter, superseding any stale waiter with `.ignored`.
    public mutating func enqueue(_ box: WatchReplyBox) -> UInt64 {
        if let prev = waiter {
            prev.reply(WatchRefreshProtocol.makeReply(status: .ignored, summary: nil))
        }
        generation &+= 1
        waiter = box
        return generation
    }

    /// Completes the active waiter once and clears the slot.
    @discardableResult
    public mutating func complete(
        status: WatchRefreshStatus,
        summary: WatchSummary?,
        watchSessionId: String? = nil,
        reqId: UInt64? = nil,
        effectiveHbSec: Int? = nil,
        lastScanAgeSec: Int? = nil,
        scanOk: Bool? = nil,
        upstreamAgeSec: Int? = nil,
        upstreamGen: UInt64? = nil,
        relayEpoch: String? = nil
    ) -> Bool {
        guard let active = waiter else { return false }
        waiter = nil
        generation &+= 1
        active.reply(WatchRefreshProtocol.makeReply(
            status: status,
            summary: summary,
            watchSessionId: watchSessionId,
            reqId: reqId,
            effectiveHbSec: effectiveHbSec,
            lastScanAgeSec: lastScanAgeSec,
            scanOk: scanOk,
            upstreamAgeSec: upstreamAgeSec,
            upstreamGen: upstreamGen,
            relayEpoch: relayEpoch
        ))
        return true
    }

    /// Completes ONLY if `token` still matches the active wave generation.
    @discardableResult
    public mutating func completeIfCurrent(
        token: UInt64,
        status: WatchRefreshStatus,
        summary: WatchSummary?,
        watchSessionId: String? = nil,
        reqId: UInt64? = nil,
        effectiveHbSec: Int? = nil,
        lastScanAgeSec: Int? = nil,
        scanOk: Bool? = nil,
        upstreamAgeSec: Int? = nil,
        upstreamGen: UInt64? = nil,
        relayEpoch: String? = nil
    ) -> Bool {
        guard token == generation, waiter != nil else { return false }
        return complete(
            status: status,
            summary: summary,
            watchSessionId: watchSessionId,
            reqId: reqId,
            effectiveHbSec: effectiveHbSec,
            lastScanAgeSec: lastScanAgeSec,
            scanOk: scanOk,
            upstreamAgeSec: upstreamAgeSec,
            upstreamGen: upstreamGen,
            relayEpoch: relayEpoch
        )
    }
}

/// Minimal zero-secret, bounded JSONL flight recorder shared across macOS server, iOS relay, and Watch.
/// Stores strictly timestamps, short event tokens, numeric IDs/seq/error codes, and enum flags —
/// never host IPs, TLS fingerprints, keys, file paths, or agent prompts/transcripts.
public final class FlightLog: @unchecked Sendable {
    public let url: URL
    public let end: String
    public let maxBytes: Int
    private let queue = DispatchQueue(label: "watchwatch.flightlog", qos: .utility)

    public init(url: URL, end: String, maxBytes: Int = 131_072) {
        self.url = url
        self.end = end
        self.maxBytes = max(4_096, maxBytes)
    }

    public static func appContainer(end: String, filename: String = "flight-log.jsonl") -> FlightLog {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return FlightLog(url: dir.appendingPathComponent(filename), end: end)
    }

    public func log(
        _ event: String,
        sid: String? = nil,
        req: UInt64? = nil,
        seq: Int? = nil,
        hb: Int? = nil,
        scanOk: Bool? = nil,
        bg: Bool? = nil,
        bgRem: Int? = nil,
        reason: String? = nil,
        extra: String? = nil,
        tsMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        var obj: [String: Any] = [
            "ts_ms": tsMs,
            "end": end,
            "ev": event,
        ]
        if let sid, !sid.isEmpty { obj["sid"] = String(sid.prefix(8)) }
        if let req { obj["req"] = req }
        if let seq { obj["seq"] = seq }
        if let hb { obj["hb"] = hb }
        if let scanOk { obj["scan_ok"] = scanOk }
        if let bg { obj["bg"] = bg }
        if let bgRem { obj["bg_rem"] = bgRem }
        if let reason, !reason.isEmpty { obj["reason"] = String(reason.prefix(40)) }
        if let extra, !extra.isEmpty { obj["extra"] = String(extra.prefix(64)) }
        guard JSONSerialization.isValidJSONObject(obj),
              var mutableLine = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else {
            return
        }
        mutableLine.append(0x0A)
        let line = mutableLine
        let targetURL = self.url
        let limit = self.maxBytes
        queue.async {
            Self.appendBounded(line, to: targetURL, maxBytes: limit)
        }
    }

    /// Blocks until queued writes finish (used by tests and graceful shutdowns).
    public func flush() {
        queue.sync {}
    }

    private static func appendBounded(_ line: Data, to url: URL, maxBytes: Int) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: url.path) {
            try? line.write(to: url, options: .atomic)
            return
        }
        let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        if size + line.count > maxBytes, var existing = try? Data(contentsOf: url) {
            existing.append(line)
            let keepFrom = max(0, existing.count - maxBytes / 2)
            let cut = existing[keepFrom...].firstIndex(of: 0x0A).map { $0 + 1 } ?? keepFrom
            let trimmed = Data(existing[cut...])
            try? trimmed.write(to: url, options: .atomic)
            return
        }
        if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: line)
        }
    }
}
