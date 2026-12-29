import Foundation

/// Compact watch complication snapshot shared optionally via an App Group container.
/// When running under a Free Personal Team (no App Group entitlement), reads safely return `.placeholder`
/// without crashing or requiring private entitlements.
public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public let updatedMs: Int64
    public let runningCount: Int
    public let requiresActionCount: Int
    public let idleCount: Int
    public let primaryTitle: String
    public let primaryState: AgentState
    public let machineName: String
    public let isPlaceholder: Bool

    public init(
        updatedMs: Int64,
        runningCount: Int,
        requiresActionCount: Int,
        idleCount: Int,
        primaryTitle: String,
        primaryState: AgentState,
        machineName: String,
        isPlaceholder: Bool = false
    ) {
        self.updatedMs = updatedMs
        self.runningCount = runningCount
        self.requiresActionCount = requiresActionCount
        self.idleCount = idleCount
        self.primaryTitle = primaryTitle
        self.primaryState = primaryState
        self.machineName = machineName
        self.isPlaceholder = isPlaceholder
    }

    public var totalActiveCount: Int {
        runningCount + requiresActionCount
    }

    public static let placeholder = WidgetSnapshot(
        updatedMs: 0,
        runningCount: 0,
        requiresActionCount: 0,
        idleCount: 0,
        primaryTitle: "WatchWatch",
        primaryState: .idle,
        machineName: "—",
        isPlaceholder: true
    )

    public static func from(summary: WatchSummary) -> WidgetSnapshot {
        let primary = summary.agents.first
        return WidgetSnapshot(
            updatedMs: summary.nowMs,
            runningCount: summary.runningCount,
            requiresActionCount: summary.requiresActionCount,
            idleCount: summary.idleCount,
            primaryTitle: primary?.deskTitle ?? "空闲中",
            primaryState: primary?.activity.state ?? .idle,
            machineName: summary.machineName,
            isPlaceholder: summary.isDemo
        )
    }

    public func isStale(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Bool {
        guard !isPlaceholder, updatedMs > 0 else { return false }
        return (nowMs - updatedMs) > 300_000
    }
}

public enum WidgetSnapshotStore {
    public static let fileName = "watchwatch-widget-snapshot.json"
    public static let infoPlistAppGroupKey = "WWAppGroupID"

    /// Returns the configured App Group ID only when explicitly injected into Info.plist and non-empty.
    public static func configuredAppGroupID(in bundle: Bundle = .main) -> String? {
        guard let raw = bundle.object(forInfoDictionaryKey: infoPlistAppGroupKey) as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$(") else { return nil }
        return trimmed
    }

    public static func containerURL(groupID: String? = configuredAppGroupID()) -> URL? {
        guard let groupID, !groupID.isEmpty else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
    }

    @discardableResult
    public static func save(_ snapshot: WidgetSnapshot, groupID: String? = configuredAppGroupID()) -> Bool {
        guard let dir = containerURL(groupID: groupID) else { return false }
        let url = dir.appendingPathComponent(fileName)
        guard let data = try? JSONEncoder().encode(snapshot) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    public static func load(groupID: String? = configuredAppGroupID()) -> WidgetSnapshot {
        guard let dir = containerURL(groupID: groupID) else { return .placeholder }
        let url = dir.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) else {
            return .placeholder
        }
        return decoded
    }
}

/// Subtle, non-spammy Watch haptic cues mapped from meaningful office transitions.
public enum HapticCue: String, Equatable, Sendable {
    case actionNeeded
    case completed
    case failure
    case tap
}

public struct HapticEventPlanner: Sendable {
    public let cooldownMs: Int64

    public init(cooldownMs: Int64 = 1_500) {
        self.cooldownMs = cooldownMs
    }

    /// Returns a cue ONLY on real same-session state transitions outside launch/demo/cooldown windows.
    public func evaluateTransition(
        previous: WatchSummary?,
        next: WatchSummary,
        nowMs: Int64,
        enabled: Bool,
        lastFiredMs: Int64?
    ) -> HapticCue? {
        guard enabled, !next.isDemo, let previous, !previous.isDemo else { return nil }
        guard previous.sessionId == next.sessionId else { return nil }
        if let lastFiredMs, nowMs >= lastFiredMs, (nowMs - lastFiredMs) < cooldownMs {
            return nil
        }
        if next.requiresActionCount > previous.requiresActionCount {
            return .actionNeeded
        }
        let prevBusyIds = Set(
            previous.agents
                .filter { $0.activity.state == .running || $0.activity.state == .requiresAction }
                .map(\.id)
        )
        let nextBusyCount = next.runningCount + next.requiresActionCount
        guard !prevBusyIds.isEmpty, nextBusyCount == 0 else { return nil }
        let observedIdleTransition = next.agents.contains { agent in
            prevBusyIds.contains(agent.id) && agent.activity.state == .idle
        }
        return observedIdleTransition ? .completed : nil
    }
}

/// Ambient room daylight/night mood selector for the pixel office window and floor wash.
public enum AmbientTimeMode: String, CaseIterable, Codable, Sendable {
    case auto
    case morning
    case day
    case dusk
    case night

    public var label: String {
        switch self {
        case .auto: return "自动"
        case .morning: return "晨"
        case .day: return "昼"
        case .dusk: return "暮"
        case .night: return "夜"
        }
    }
}

public enum AmbientTimePhase: String, CaseIterable, Sendable {
    case morning
    case day
    case dusk
    case night

    public static func resolve(mode: AmbientTimeMode, date: Date = Date(), calendar: Calendar = .current) -> AmbientTimePhase {
        switch mode {
        case .morning: return .morning
        case .day: return .day
        case .dusk: return .dusk
        case .night: return .night
        case .auto:
            let hour = calendar.component(.hour, from: date)
            switch hour {
            case 6..<10: return .morning
            case 10..<16: return .day
            case 16..<20: return .dusk
            default: return .night
            }
        }
    }
}

/// Brief tap-to-interact desk companion easter-egg moods.
public enum OfficeInteractionKind: String, CaseIterable, Sendable {
    case happy
    case shy
    case sleepy

    public static func next(after current: OfficeInteractionKind?, seed: UInt64) -> OfficeInteractionKind {
        switch current {
        case .happy: return .shy
        case .shy: return .sleepy
        case .sleepy: return .happy
        case nil:
            return Self.allCases[Int(seed % UInt64(Self.allCases.count))]
        }
    }
}

/// Stateful tracker so mood cycling persists across transient bubble expirations
/// while a quick second tap while active opens the detail sheet.
public struct OfficeInteractionTracker: Sendable {
    public private(set) var activeMoods: [UInt64: OfficeInteractionKind] = [:]
    private var lastMoods: [UInt64: OfficeInteractionKind] = [:]

    public init() {}

    /// Returns `true` when the caller should open detail (second tap while mood is active).
    public mutating func handleTap(agentId: UInt64, seed: UInt64) -> Bool {
        if activeMoods[agentId] != nil {
            activeMoods.removeValue(forKey: agentId)
            return true
        }
        let nextMood = OfficeInteractionKind.next(after: lastMoods[agentId], seed: seed)
        lastMoods[agentId] = nextMood
        activeMoods = [agentId: nextMood]
        return false
    }

    public mutating func expireActive(agentId: UInt64) {
        activeMoods.removeValue(forKey: agentId)
    }

    public mutating func setActive(agentId: UInt64, mood: OfficeInteractionKind) {
        lastMoods[agentId] = mood
        activeMoods[agentId] = mood
    }
}
