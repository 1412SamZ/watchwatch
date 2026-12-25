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

    enum CodingKeys: String, CodingKey {
        case v, type, seq, machine, agents, today
        case sessionId = "session_id"
        case nowMs = "now_ms"
    }

    public init(
        v: Int = WatchWatchProtocol.version,
        type: String = "snapshot",
        sessionId: String,
        seq: Int,
        nowMs: Int64,
        machine: MachineInfo,
        agents: [AgentSnapshot],
        today: TodaySummary? = nil
    ) {
        self.v = v
        self.type = type
        self.sessionId = sessionId
        self.seq = seq
        self.nowMs = nowMs
        self.machine = machine
        self.agents = agents
        self.today = today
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

    enum CodingKeys: String, CodingKey {
        case v, type
        case clientName = "client_name"
        case sessionId = "session_id"
        case lastSeq = "last_seq"
    }

    public init(
        clientName: String,
        sessionId: String?,
        lastSeq: Int
    ) {
        self.v = WatchWatchProtocol.version
        self.type = "resume"
        self.clientName = clientName
        self.sessionId = sessionId
        self.lastSeq = lastSeq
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
    case pong(Int64)
    case unknown

    public static func decodeLine(_ data: Data) -> ServerWireMessage {
        struct TypeProbe: Decodable { let type: String }
        guard let probe = try? JSONDecoder().decode(TypeProbe.self, from: data) else {
            return .unknown
        }
        switch probe.type {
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
