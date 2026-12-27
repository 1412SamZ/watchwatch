import Foundation

public enum ApplyOutcome: Equatable, Sendable {
    case applied(WatchSummary)
    case ignoredStale
    case incompatibleVersion(Int)
}

/// Zero-reinit state tracker shared by the iPhone relay and unit tests.
/// Distinguishes physical socket recovery from logical session re-initialization.
public final class RelayStateMachine: @unchecked Sendable {
    public private(set) var sessionId: String?
    public private(set) var lastSeq: Int = 0
    public private(set) var lastNowMs: Int64 = 0
    public private(set) var latestSummary: WatchSummary?
    public private(set) var lastReceivedAt: Date?

    public private(set) var appliedCount: Int = 0
    public private(set) var ignoredStaleCount: Int = 0
    public private(set) var falseReconnectCount: Int = 0
    public private(set) var sessionReinitCount: Int = 0
    public private(set) var physicalResumeCount: Int = 0
    public private(set) var lastError: String?

    public let silenceLimitSeconds: TimeInterval

    public init(silenceLimitSeconds: TimeInterval = WatchWatchProtocol.defaultSilenceLimitSeconds) {
        self.silenceLimitSeconds = silenceLimitSeconds
    }

    public func apply(envelope: SnapshotEnvelope, receivedAt: Date = Date()) -> ApplyOutcome {
        guard envelope.v == WatchWatchProtocol.version else {
            lastError = "Incompatible wire version v\(envelope.v) (expected v\(WatchWatchProtocol.version))"
            return .incompatibleVersion(envelope.v)
        }

        // First packet initializes the logical session once.
        if let currentSession = sessionId {
            if currentSession == envelope.sessionId {
                // Tolerate dropped/reordered/duplicate frames without tearing down or resetting.
                if envelope.seq <= lastSeq || envelope.nowMs < lastNowMs {
                    ignoredStaleCount += 1
                    return .ignoredStale
                }
            } else {
                // Server explicitly switched logical session identity.
                sessionReinitCount += 1
                lastSeq = 0
                lastNowMs = 0
            }
        }

        sessionId = envelope.sessionId
        lastSeq = envelope.seq
        lastNowMs = envelope.nowMs
        lastReceivedAt = receivedAt
        lastError = nil

        let summary = envelope.toWatchSummary(isDemo: false)
        latestSummary = summary
        appliedCount += 1
        return .applied(summary)
    }

    /// Evaluates silence duration without falsely triggering session reconnect/reinit.
    /// Returns true ONLY when caller may optionally perform a gentle background probe.
    public func isBeyondSilenceGrace(now: Date = Date()) -> Bool {
        guard let last = lastReceivedAt else { return false }
        return now.timeIntervalSince(last) > silenceLimitSeconds
    }

    /// Restores persisted logical session progress across iOS force-quit / background termination
    /// so the very next resume frame continues without resetting `last_seq` to 0.
    public func restore(sessionId: String?, lastSeq: Int, lastNowMs: Int64, receivedAt: Date?, summary: WatchSummary?) {
        self.sessionId = sessionId
        self.lastSeq = max(0, lastSeq)
        self.lastNowMs = max(0, lastNowMs)
        self.lastReceivedAt = receivedAt
        self.latestSummary = summary
    }

    /// Records a transport-level socket interruption without clearing cache or re-initializing session.
    public func recordPhysicalSocketDrop() {
        physicalResumeCount += 1
    }

    /// User-initiated unpair/re-pair is the only normal path that clears state & re-initializes.
    public func resetPairing() {
        sessionId = nil
        lastSeq = 0
        lastNowMs = 0
        latestSummary = nil
        lastReceivedAt = nil
        lastError = nil
        sessionReinitCount += 1
    }

    public func ageLabel(now: Date = Date()) -> String {
        guard let last = lastReceivedAt else { return "--" }
        let sec = max(0, Int(now.timeIntervalSince(last)))
        if sec < 60 { return "\(sec)s" }
        if sec < 3600 { return "\(sec / 60)m" }
        return "\(sec / 3600)h"
    }

    public func makeResumeRequest(clientName: String = "iPhone-Relay", heartbeatSec: Int? = nil) -> ResumeRequest {
        ResumeRequest(clientName: clientName, sessionId: sessionId, lastSeq: lastSeq, heartbeatSec: heartbeatSec)
    }
}

/// Deduplicates `requires_action` edge notifications so one stalled agent never spams alerts.
public struct WatchNotificationDeduplicator: Sendable {
    private var notifiedKeys: Set<String> = []

    public init() {}

    public mutating func newAlerts(in summary: WatchSummary) -> [AgentSnapshot] {
        var fresh: [AgentSnapshot] = []
        var activeKeys: Set<String> = []
        for agent in summary.agents where agent.activity.state == .requiresAction {
            let key = "\(agent.id):\(agent.stateSinceMs)"
            activeKeys.insert(key)
            if !notifiedKeys.contains(key) {
                fresh.append(agent)
            }
        }
        // Keep only currently active alert keys so resolved agents can alert cleanly next time.
        notifiedKeys = activeKeys
        return fresh
    }
}

/// Monotonic Watch-side summary acceptor; preserves last valid display snapshot across silence/gaps.
public struct WatchDisplayState: Sendable {
    public private(set) var summary: WatchSummary?
    public private(set) var lastUpdatedAt: Date?
    public private(set) var acceptedCount: Int = 0
    public private(set) var ignoredDuplicateCount: Int = 0
    public private(set) var visualChangeCount: Int = 0
    private var lastVisualSignature: String?

    public init() {}

    /// Returns true if the visual office state changed (caller should trigger a dirty redraw).
    @discardableResult
    public mutating func receive(_ incoming: WatchSummary, at: Date = Date()) -> Bool {
        if let existing = summary, !existing.isDemo {
            if incoming.isDemo {
                ignoredDuplicateCount += 1
                return false
            }
            if incoming.sessionId == existing.sessionId && incoming.seq <= existing.seq {
                ignoredDuplicateCount += 1
                return false
            }
        }
        summary = incoming
        lastUpdatedAt = at
        acceptedCount += 1

        let sig = incoming.visualSignature
        if sig != lastVisualSignature {
            lastVisualSignature = sig
            visualChangeCount += 1
            return true
        }
        return false
    }

    public static func formatAge(fromMs: Int64, nowMs: Int64) -> String {
        let sec = max(0, Int((nowMs - fromMs) / 1000))
        if sec < 60 { return "\(sec)s" }
        if sec < 3600 { return "\(sec / 60)m" }
        return "\(sec / 3600)h"
    }
}
