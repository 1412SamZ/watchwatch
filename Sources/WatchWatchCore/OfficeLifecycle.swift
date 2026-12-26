import Foundation

public enum OfficeWorkMode: String, Codable, CaseIterable, Sendable {
    case loungeEnabled // 模式 2：下班后进入休息区（默认）
    case workOnly      // 模式 1：纯上班模式（超时直接下班删除，不进休息区）

    public var displayName: String {
        switch self {
        case .loungeEnabled: return "下班进休息区"
        case .workOnly: return "纯上班模式"
        }
    }

    public var shortLabel: String {
        switch self {
        case .loungeEnabled: return "休息区"
        case .workOnly: return "纯上班"
        }
    }
}

public struct OfficeLifecycleConfig: Codable, Equatable, Sendable {
    public static let idleMinutePresets: [Int] = [5, 15, 30, 60, 120]
    public static let loungeHourPresets: [Int] = [1, 6, 12, 24, 48]

    public var mode: OfficeWorkMode
    public var idleToLoungeMinutes: Int
    public var loungeExpireHours: Int
    public var treatRequiresActionAsUpdated: Bool

    public init(
        mode: OfficeWorkMode = .loungeEnabled,
        idleToLoungeMinutes: Int = 30,
        loungeExpireHours: Int = 24,
        treatRequiresActionAsUpdated: Bool = true
    ) {
        self.mode = mode
        self.idleToLoungeMinutes = max(1, idleToLoungeMinutes)
        self.loungeExpireHours = max(1, loungeExpireHours)
        self.treatRequiresActionAsUpdated = treatRequiresActionAsUpdated
    }

    public static func formatMinutes(_ minutes: Int) -> String {
        if minutes >= 60 && minutes % 60 == 0 {
            return "\(minutes / 60) 小时"
        }
        return "\(minutes) 分钟"
    }

    public static func formatHours(_ hours: Int) -> String {
        "\(hours) 小时"
    }
}

/// Persistent per-agent lifecycle state used to preserve faces while resting,
/// suppress repeated display of expired records, and assign a brand-new random
/// look when a previously deleted agent comes back later.
public struct AgentLifecycleEntry: Codable, Equatable, Sendable {
    public var generation: UInt64
    public var retiredStateMs: Int64?
    public var lastActiveSeenMs: Int64?
    public var lastIdleStateMs: Int64?
    public var lastRestingSnapshot: AgentSnapshot?

    public init(
        generation: UInt64 = 0,
        retiredStateMs: Int64? = nil,
        lastActiveSeenMs: Int64? = nil,
        lastIdleStateMs: Int64? = nil,
        lastRestingSnapshot: AgentSnapshot? = nil
    ) {
        self.generation = generation
        self.retiredStateMs = retiredStateMs
        self.lastActiveSeenMs = lastActiveSeenMs
        self.lastIdleStateMs = lastIdleStateMs
        self.lastRestingSnapshot = lastRestingSnapshot
    }
}

public struct OfficeLifecycleResult: Sendable {
    public let activeAgents: [AgentSnapshot]
    public let loungeAgents: [AgentSnapshot]
    public let seedOverrides: [UInt64: UInt64]
    public let nextDeadlineMs: Int64?

    public init(
        activeAgents: [AgentSnapshot],
        loungeAgents: [AgentSnapshot],
        seedOverrides: [UInt64: UInt64],
        nextDeadlineMs: Int64? = nil
    ) {
        self.activeAgents = activeAgents
        self.loungeAgents = loungeAgents
        self.seedOverrides = seedOverrides
        self.nextDeadlineMs = nextDeadlineMs
    }
}

public enum OfficeLifecycleEngine {
    public static let maxCachedRecords = 80

    public static func effectiveSeed(for agentId: UInt64, generation: UInt64) -> UInt64 {
        guard generation > 0 else { return agentId }
        return ChibiCharacterPack.splitMix64(agentId ^ (generation &* 0x9E37_79B9_7F4A_7C15))
    }

    public static func formatElapsed(from stateSinceMs: Int64, nowMs: Int64) -> String {
        let secs = max(0, (nowMs - stateSinceMs) / 1000)
        if secs < 60 { return "\(secs)s" }
        let mins = secs / 60
        if mins < 60 { return "\(mins)m" }
        let hours = mins / 60
        let remMins = mins % 60
        if hours < 24 {
            return remMins > 0 ? "\(hours)h \(remMins)m" : "\(hours)h"
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? "\(days)d \(remHours)h" : "\(days)d"
    }

    public static func summaryWithActiveAgents(_ summary: WatchSummary, activeAgents: [AgentSnapshot]) -> WatchSummary {
        WatchSummary(
            v: summary.v,
            sessionId: summary.sessionId,
            seq: summary.seq,
            nowMs: summary.nowMs,
            machineName: summary.machineName,
            agents: activeAgents,
            todayTokens: summary.todayTokens,
            todayToolCalls: summary.todayToolCalls,
            isDemo: summary.isDemo
        )
    }

    /// Evaluates active desks vs lounge vs retired/deleted agents.
    /// - When `persistChanges == false` (e.g. Demo snapshot), `records` is copied locally and never mutated.
    /// - Agents with `treatRequiresActionAsUpdated == true` and `.requiresAction` always remain active at their desk.
    /// - When an expired agent later arrives with a strictly newer `stateSinceMs`, its `retiredStateMs` clears
    ///   while keeping its bumped `generation`, producing a brand-new random identity.
    public static func evaluate(
        agents: [AgentSnapshot],
        nowMs: Int64,
        config: OfficeLifecycleConfig,
        records: inout [String: AgentLifecycleEntry],
        persistChanges: Bool = true
    ) -> OfficeLifecycleResult {
        var working = records
        let idleThresholdMs = Int64(max(1, config.idleToLoungeMinutes)) * 60_000
        let expireThresholdMs = Int64(max(1, config.loungeExpireHours)) * 3_600_000

        var active: [AgentSnapshot] = []
        var lounge: [AgentSnapshot] = []
        var seenIds: Set<UInt64> = []
        var liveIds: Set<UInt64> = []
        var seedOverrides: [UInt64: UInt64] = [:]
        var nextDeadlineMs: Int64?

        func recordDeadline(_ deadlineMs: Int64) {
            guard deadlineMs > nowMs else { return }
            if let existing = nextDeadlineMs {
                if deadlineMs < existing { nextDeadlineMs = deadlineMs }
            } else {
                nextDeadlineMs = deadlineMs
            }
        }

        let expireLimit = (config.mode == .workOnly) ? idleThresholdMs : max(idleThresholdMs, expireThresholdMs)

        for agent in agents {
            seenIds.insert(agent.id)
            let key = String(agent.id)
            var entry = working[key] ?? AgentLifecycleEntry()

            let isRunning = agent.activity.state == .running
            let isPinnedAlert = config.treatRequiresActionAsUpdated && agent.activity.state == .requiresAction
            let pinnedActive = isRunning || isPinnedAlert

            // If an expiration-eligible state (at desk OR resting) already crossed expiration before a NEW state
            // arrived, retire & bump generation BEFORE restoring even a pinned alert (unchanged alerts are NOT bumped).
            if entry.retiredStateMs == nil, let prevIdleMs = entry.lastIdleStateMs ?? entry.lastRestingSnapshot?.stateSinceMs {
                let gapMs = max(0, agent.stateSinceMs - prevIdleMs)
                let ageMs = max(0, nowMs - prevIdleMs)
                let crossedBeforeNewState = (agent.stateSinceMs > prevIdleMs && gapMs >= expireLimit)
                let unchangedAndExpired = (!isPinnedAlert && ageMs >= expireLimit && agent.stateSinceMs <= prevIdleMs)
                if crossedBeforeNewState || unchangedAndExpired {
                    entry.generation &+= 1
                    entry.retiredStateMs = prevIdleMs
                    entry.lastRestingSnapshot = nil
                    entry.lastIdleStateMs = nil
                }
            }

            // Re-enabling `treatRequiresActionAsUpdated` immediately restores eligible alerts even if previously retired.
            if isPinnedAlert {
                entry.retiredStateMs = nil
                entry.lastRestingSnapshot = nil
                entry.lastIdleStateMs = nil
                entry.lastActiveSeenMs = nowMs
                liveIds.insert(agent.id)
                active.append(agent)
                if entry.generation > 0 {
                    seedOverrides[agent.id] = effectiveSeed(for: agent.id, generation: entry.generation)
                }
                working[key] = entry
                continue
            }

            // If this agent previously expired/retired, stay deleted until a strictly newer update arrives.
            if let retiredMs = entry.retiredStateMs {
                if agent.stateSinceMs <= retiredMs {
                    entry.lastRestingSnapshot = nil
                    working[key] = entry
                    continue
                }
                // Strictly newer update after deletion -> return as a brand-new character (keep bumped generation).
                entry.retiredStateMs = nil
                entry.lastRestingSnapshot = nil
                entry.lastIdleStateMs = nil
            }

            let elapsedMs = max(0, nowMs - agent.stateSinceMs)

            if pinnedActive || elapsedMs < idleThresholdMs {
                entry.lastRestingSnapshot = nil
                entry.lastIdleStateMs = pinnedActive ? nil : agent.stateSinceMs
                entry.lastActiveSeenMs = nowMs
                liveIds.insert(agent.id)
                active.append(agent)
                if entry.generation > 0 {
                    seedOverrides[agent.id] = effectiveSeed(for: agent.id, generation: entry.generation)
                }
                if !pinnedActive {
                    recordDeadline(agent.stateSinceMs + idleThresholdMs)
                }
                working[key] = entry
            } else {
                switch config.mode {
                case .workOnly:
                    // Mode 1: skip lounge, retire immediately and bump generation for next return.
                    entry.generation &+= 1
                    entry.retiredStateMs = agent.stateSinceMs
                    entry.lastRestingSnapshot = nil
                    entry.lastIdleStateMs = nil
                    working[key] = entry
                case .loungeEnabled:
                    if elapsedMs >= expireLimit {
                        entry.generation &+= 1
                        entry.retiredStateMs = agent.stateSinceMs
                        entry.lastRestingSnapshot = nil
                        entry.lastIdleStateMs = nil
                        working[key] = entry
                    } else {
                        entry.lastRestingSnapshot = agent
                        entry.lastIdleStateMs = agent.stateSinceMs
                        entry.lastActiveSeenMs = nowMs
                        liveIds.insert(agent.id)
                        lounge.append(agent)
                        if entry.generation > 0 {
                            seedOverrides[agent.id] = effectiveSeed(for: agent.id, generation: entry.generation)
                        }
                        recordDeadline(agent.stateSinceMs + expireLimit)
                        working[key] = entry
                    }
                }
            }
        }

        // Keep locally cached lounge agents visible up to `loungeExpireHours` even if server stops sending them (e.g. >24h).
        for (key, var entry) in working {
            guard let id = UInt64(key), !seenIds.contains(id), let cached = entry.lastRestingSnapshot else {
                continue
            }
            let elapsedMs = max(0, nowMs - cached.stateSinceMs)
            let isPinnedAlert = config.treatRequiresActionAsUpdated && cached.activity.state == .requiresAction
            if config.mode == .workOnly {
                entry.generation &+= 1
                entry.retiredStateMs = cached.stateSinceMs
                entry.lastRestingSnapshot = nil
                entry.lastIdleStateMs = nil
                working[key] = entry
            } else if isPinnedAlert {
                // Enabling the exemption promotes cached resting alerts back onto an active desk with preserved seed;
                // retain `lastRestingSnapshot` while absent from incoming roster so subsequent empty evaluations keep it visible.
                liveIds.insert(id)
                active.append(cached)
                entry.lastIdleStateMs = nil
                entry.lastActiveSeenMs = nowMs
                if entry.generation > 0 {
                    seedOverrides[id] = effectiveSeed(for: id, generation: entry.generation)
                }
                working[key] = entry
            } else if elapsedMs >= expireLimit {
                entry.generation &+= 1
                entry.retiredStateMs = cached.stateSinceMs
                entry.lastRestingSnapshot = nil
                entry.lastIdleStateMs = nil
                working[key] = entry
            } else if elapsedMs >= idleThresholdMs {
                liveIds.insert(id)
                lounge.append(cached)
                if entry.generation > 0 {
                    seedOverrides[id] = effectiveSeed(for: id, generation: entry.generation)
                }
                recordDeadline(cached.stateSinceMs + expireLimit)
            } else {
                // Threshold was raised while resting -> allow snapshot back in active office.
                liveIds.insert(id)
                active.append(cached)
                entry.lastIdleStateMs = cached.stateSinceMs
                entry.lastActiveSeenMs = nowMs
                if entry.generation > 0 {
                    seedOverrides[id] = effectiveSeed(for: id, generation: entry.generation)
                }
                recordDeadline(cached.stateSinceMs + idleThresholdMs)
            }
        }

        // Bound persisted records deterministically: ALWAYS retain current LIVE (active + resting) identities first,
        // then keep the most recent retired records.
        if working.count > maxCachedRecords {
            let sortedKeys = working.keys.sorted { ka, kb in
                let liveA = UInt64(ka).map { liveIds.contains($0) } ?? false
                let liveB = UInt64(kb).map { liveIds.contains($0) } ?? false
                if liveA != liveB { return liveA && !liveB }
                let ea = working[ka]
                let eb = working[kb]
                let ta = max(ea?.lastActiveSeenMs ?? 0, max(ea?.lastRestingSnapshot?.stateSinceMs ?? 0, ea?.retiredStateMs ?? 0))
                let tb = max(eb?.lastActiveSeenMs ?? 0, max(eb?.lastRestingSnapshot?.stateSinceMs ?? 0, eb?.retiredStateMs ?? 0))
                if ta != tb { return ta > tb }
                return ka < kb
            }
            var trimmed: [String: AgentLifecycleEntry] = [:]
            for k in sortedKeys.prefix(maxCachedRecords) {
                trimmed[k] = working[k]
            }
            working = trimmed
        }

        if persistChanges {
            records = working
        }

        lounge.sort { a, b in
            if a.stateSinceMs != b.stateSinceMs { return a.stateSinceMs > b.stateSinceMs }
            return a.id < b.id
        }

        return OfficeLifecycleResult(
            activeAgents: active,
            loungeAgents: lounge,
            seedOverrides: seedOverrides,
            nextDeadlineMs: nextDeadlineMs
        )
    }
}
