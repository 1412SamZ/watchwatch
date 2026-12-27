import Foundation
import XCTest
@testable import WatchWatchCore

final class RelayEndpointPlanTests: XCTestCase {
    func testParseDeduplicatesAndWrapsOrder() {
        let plan = RelayEndpointPlan.parse(
            primary: " 192.168.1.10 ",
            fallbackCSV: "169.254.123.96，192.168.1.10, 100.64.0.9\nmac.ts.net"
        )
        XCTAssertEqual(plan.hosts, ["192.168.1.10", "169.254.123.96", "100.64.0.9", "mac.ts.net"])
        XCTAssertEqual(plan.primary, "192.168.1.10")
        XCTAssertEqual(plan.fallbackCSV, "169.254.123.96, 100.64.0.9, mac.ts.net")
        XCTAssertEqual(plan.host(at: 0), "192.168.1.10")
        XCTAssertEqual(plan.host(at: 1), "169.254.123.96")
        XCTAssertEqual(plan.host(at: 4), "192.168.1.10")
    }

    func testChannelLabels() {
        XCTAssertEqual(RelayEndpointPlan.channelLabel(for: "127.0.0.1"), "本机回环")
        XCTAssertEqual(RelayEndpointPlan.channelLabel(for: "169.254.123.96"), "USB 直连")
        XCTAssertEqual(RelayEndpointPlan.channelLabel(for: "100.64.0.9"), "Tailscale/组网")
        XCTAssertEqual(RelayEndpointPlan.channelLabel(for: "studio.ts.net"), "Tailscale/组网")
        XCTAssertEqual(RelayEndpointPlan.channelLabel(for: "192.168.1.10"), "局域网")
        XCTAssertEqual(RelayEndpointPlan.channelLabel(for: "relay.example.com"), "远程/自定义")
    }

    func testPairingURLMultiHostAndLegacyAndValidation() {
        let pin = String(repeating: "a", count: 64)
        let multiURL = URL(string: "watchwatch://pair?host=192.168.1.10&hosts=192.168.1.10,169.254.123.96,100.64.0.9&port=47822&tls=1&pin=\(pin)")!
        guard case .success(let multi) = RelayEndpointPlan.fromPairingURL(multiURL) else {
            return XCTFail("Expected multi-host pairing URL to parse")
        }
        XCTAssertEqual(multi.plan.hosts, ["192.168.1.10", "169.254.123.96", "100.64.0.9"])
        XCTAssertEqual(multi.port, 47822)
        XCTAssertTrue(multi.useTLS)
        XCTAssertEqual(multi.pinnedFingerprintHex, pin)

        let legacyURL = URL(string: "watchwatch://pair?host=172.20.10.10&port=47822&tls=1&pin=\(pin)")!
        guard case .success(let legacy) = RelayEndpointPlan.fromPairingURL(legacyURL) else {
            return XCTFail("Expected legacy single-host pairing URL to parse")
        }
        XCTAssertEqual(legacy.plan.hosts, ["172.20.10.10"])

        let badPin = URL(string: "watchwatch://pair?host=192.168.1.10&port=47822&tls=1&pin=1234")!
        if case .success = RelayEndpointPlan.fromPairingURL(badPin) {
            XCTFail("Short pin must be rejected")
        }

        let badPort = URL(string: "watchwatch://pair?host=192.168.1.10&port=0&tls=0")!
        if case .success = RelayEndpointPlan.fromPairingURL(badPort) {
            XCTFail("Port 0 must be rejected")
        }
    }

    func testOrderedForRaceBackoffAndPingPongWire() throws {
        let plan = RelayEndpointPlan.parse(primary: "192.168.1.10", fallbackCSV: "169.254.10.20, 100.64.0.9")
        XCTAssertEqual(plan.orderedForRace(preferring: "169.254.10.20"), ["169.254.10.20", "192.168.1.10", "100.64.0.9"])
        XCTAssertEqual(plan.orderedForRace(preferring: "9.9.9.9"), ["192.168.1.10", "169.254.10.20", "100.64.0.9"])

        XCTAssertEqual(RelayEndpointPlan.backoffDelay(attempt: 0, jitterSample: 0.0), 0.8, accuracy: 0.001)
        XCTAssertEqual(RelayEndpointPlan.backoffDelay(attempt: 0, jitterSample: 1.0), 1.2, accuracy: 0.001)
        XCTAssertEqual(RelayEndpointPlan.backoffDelay(attempt: 10, jitterSample: 0.5), 15.0, accuracy: 0.001)

        let pingData = try PingMessage(tsMs: 42_001).encodeLine().dropLast()
        XCTAssertEqual(ClientWireMessage.decodeLine(Data(pingData)), .ping(42_001))

        let pongData = try PongMessage(tsMs: 42_001).encodeLine().dropLast()
        XCTAssertEqual(ServerWireMessage.decodeLine(Data(pongData)), .pong(42_001))

        let resumeData = try ResumeRequest(clientName: "iPhone-Relay", sessionId: "ww-s1", lastSeq: 7).encodeLine().dropLast()
        guard case .resume(let req) = ClientWireMessage.decodeLine(Data(resumeData)) else {
            return XCTFail("Expected resume wire message")
        }
        XCTAssertEqual(req.sessionId, "ww-s1")
        XCTAssertEqual(req.lastSeq, 7)
        XCTAssertEqual(ClientWireMessage.decodeLine(Data("{\"type\":\"noop\"}".utf8)), .unknown)
    }

    func testWatchRefreshReplyIsZeroSecretAndPreservesMonotonicState() {
        let base = WatchSummary(
            sessionId: "ww-live-01",
            seq: 5,
            nowMs: 1_700_000_000_000,
            machineName: "studio-mac",
            agents: [
                AgentSnapshot(
                    id: 1,
                    source: "codex",
                    cwdBasename: "api",
                    activity: AgentActivity(state: .running, tool: .edit),
                    stateSinceMs: 1_700_000_000_000,
                    createdMs: 1_699_999_990_000
                )
            ]
        )
        let reply = WatchRefreshProtocol.makeReply(status: .live, summary: base)
        XCTAssertEqual(Set(reply.keys), Set(["status", "summary_json", "v", "seq"]))
        XCTAssertEqual(reply[WatchRefreshProtocol.statusKey] as? String, WatchRefreshStatus.live.rawValue)
        XCTAssertEqual(WatchSummary.fromApplicationContextDictionary(reply), base)

        var display = WatchDisplayState()
        XCTAssertTrue(display.receive(base))
        let offlineCached = WatchRefreshProtocol.makeReply(status: .offline, summary: base)
        if let decoded = WatchSummary.fromApplicationContextDictionary(offlineCached) {
            XCTAssertFalse(display.receive(decoded))
        }
        XCTAssertEqual(display.summary?.seq, 5)
        XCTAssertEqual(display.ignoredDuplicateCount, 1)

        let unpaired = WatchRefreshProtocol.makeReply(status: .unpaired, summary: nil)
        XCTAssertEqual(Set(unpaired.keys), Set(["status"]))
        XCTAssertEqual(unpaired[WatchRefreshProtocol.statusKey] as? String, "unpaired")

        let stopped = WatchRefreshProtocol.makeReply(status: .stopped, summary: nil)
        XCTAssertEqual(WatchRefreshProtocol.stopAction, "stop")
        XCTAssertEqual(stopped[WatchRefreshProtocol.statusKey] as? String, "stopped")
    }

    func testWatchRefreshQueueGenerationGuardsAndSingleReply() {
        let s1 = WatchSummary(sessionId: "ww-q", seq: 1, nowMs: 1000, machineName: "mac", agents: [])
        let s2 = WatchSummary(sessionId: "ww-q", seq: 2, nowMs: 2000, machineName: "mac", agents: [])

        final class Counter: @unchecked Sendable {
            var calls = 0
            var statuses: [String] = []
        }

        let c1 = Counter()
        let c2 = Counter()
        let c3 = Counter()
        var queue = WatchRefreshQueue()

        let wave1 = queue.enqueue(WatchReplyBox { p in
            c1.calls += 1
            c1.statuses.append(p[WatchRefreshProtocol.statusKey] as? String ?? "")
        })
        // Single-slot queue supersedes the prior waiter with `.ignored` and bumps generation.
        let wave1b = queue.enqueue(WatchReplyBox { p in
            c2.calls += 1
            c2.statuses.append(p[WatchRefreshProtocol.statusKey] as? String ?? "")
        })
        XCTAssertNotEqual(wave1, wave1b)
        XCTAssertEqual(queue.count, 1)
        XCTAssertEqual(c1.calls, 1)
        XCTAssertEqual(c1.statuses, ["ignored"])
        XCTAssertFalse(queue.completeIfCurrent(token: wave1, status: .timeout, summary: s1))

        // Live snapshot completes wave1b once.
        XCTAssertTrue(queue.complete(status: .live, summary: s1))
        XCTAssertEqual(c2.calls, 1)
        XCTAssertEqual(c2.statuses, ["live"])
        XCTAssertTrue(queue.isEmpty)

        // Second completion / reset is a safe no-op (never double-replies).
        XCTAssertFalse(queue.complete(status: .unpaired, summary: nil))
        XCTAssertEqual(c1.calls, 1)
        XCTAssertEqual(c2.calls, 1)

        // Start wave 2; stale timeout token from wave 1b MUST NOT cancel wave 2.
        let wave2 = queue.enqueue(WatchReplyBox { p in
            c3.calls += 1
            c3.statuses.append(p[WatchRefreshProtocol.statusKey] as? String ?? "")
        })
        XCTAssertNotEqual(wave1b, wave2)
        XCTAssertFalse(queue.completeIfCurrent(token: wave1b, status: .timeout, summary: s1))
        XCTAssertEqual(c3.calls, 0)
        XCTAssertEqual(queue.count, 1)

        // Current token from wave 2 completes cleanly once.
        XCTAssertTrue(queue.completeIfCurrent(token: wave2, status: .offline, summary: s2))
        XCTAssertEqual(c3.calls, 1)
        XCTAssertEqual(c3.statuses, ["offline"])
        XCTAssertFalse(queue.completeIfCurrent(token: wave2, status: .timeout, summary: s2))
        XCTAssertEqual(c3.calls, 1)

        // Direct WatchReplyBox double-reply guard.
        let direct = Counter()
        let box = WatchReplyBox { _ in direct.calls += 1 }
        box.reply(["status": "live"])
        box.reply(["status": "timeout"])
        XCTAssertEqual(direct.calls, 1)
    }

    func testHeartbeatWireDiscriminationAndNegotiationClamp() throws {
        XCTAssertNil(WatchSyncMode.clampHeartbeatSec(nil))
        XCTAssertNil(WatchSyncMode.clampHeartbeatSec(0))
        XCTAssertEqual(WatchSyncMode.clampHeartbeatSec(1), 3)
        XCTAssertEqual(WatchSyncMode.clampHeartbeatSec(6), 6)
        XCTAssertEqual(WatchSyncMode.clampHeartbeatSec(120), 60)

        let resumeWithHb = try ResumeRequest(clientName: "iPhone-Relay", sessionId: "ww-hb", lastSeq: 9, heartbeatSec: 6).encodeLine().dropLast()
        guard case .resume(let parsedResume) = ClientWireMessage.decodeLine(Data(resumeWithHb)) else {
            return XCTFail("Expected resume frame")
        }
        XCTAssertEqual(parsedResume.heartbeatSec, 6)

        // Legacy server omits heartbeat_sec; defaults to nil (Eco).
        let legacyResume = Data("{\"v\":2,\"type\":\"resume\",\"client_name\":\"old\",\"session_id\":\"ww-hb\",\"last_seq\":1}".utf8)
        guard case .resume(let parsedLegacy) = ClientWireMessage.decodeLine(legacyResume) else {
            return XCTFail("Expected legacy resume frame")
        }
        XCTAssertNil(parsedLegacy.heartbeatSec)

        // Lightweight hb decodes as `.hb` BEFORE snapshot decoding and never carries agents/today.
        let hbLine = try HeartbeatMessage(sessionId: "ww-hb", seq: 9, effectiveHbSec: 6, lastScanAgeSec: 2, scanOk: true, tsMs: 12345).encodeLine().dropLast()
        guard case .hb(let hb) = ServerWireMessage.decodeLine(Data(hbLine)) else {
            return XCTFail("Expected hb frame")
        }
        XCTAssertEqual(hb.sessionId, "ww-hb")
        XCTAssertEqual(hb.seq, 9)
        XCTAssertEqual(hb.effectiveHbSec, 6)
        XCTAssertEqual(hb.lastScanAgeSec, 2)
        XCTAssertEqual(hb.scanOk, true)
        XCTAssertThrowsError(try SnapshotEnvelope.decodeLine(Data(hbLine)))

        // Legacy hb without scan fields stays backward compatible (`nil`).
        let legacyHb = Data("{\"v\":2,\"type\":\"hb\",\"session_id\":\"ww-hb\",\"seq\":9,\"effective_hb_sec\":6,\"ts_ms\":12345}".utf8)
        guard case .hb(let parsedLegacyHb) = ServerWireMessage.decodeLine(legacyHb) else {
            return XCTFail("Expected legacy hb frame")
        }
        XCTAssertNil(parsedLegacyHb.lastScanAgeSec)
        XCTAssertNil(parsedLegacyHb.scanOk)

        // SnapshotEnvelope preserves optional scan liveness fields and tolerates omission.
        let snapLine = try SnapshotEnvelope(
            sessionId: "ww-hb",
            seq: 10,
            nowMs: 12346,
            machine: MachineInfo(name: "mac", os: .macos),
            agents: [],
            effectiveHbSec: 3,
            lastScanAgeSec: 15,
            scanOk: false
        ).encodeLine().dropLast()
        let decodedSnap = try SnapshotEnvelope.decodeLine(Data(snapLine))
        XCTAssertEqual(decodedSnap.lastScanAgeSec, 15)
        XCTAssertEqual(decodedSnap.scanOk, false)

        let syncReply = WatchRefreshProtocol.makeReply(
            status: .live,
            summary: nil,
            watchSessionId: "ws-1",
            reqId: 42,
            effectiveHbSec: 6,
            lastScanAgeSec: 14,
            scanOk: false,
            upstreamAgeSec: 2,
            upstreamGen: 7,
            relayEpoch: "abcd1234"
        )
        XCTAssertEqual(syncReply[WatchRefreshProtocol.watchSessionIdKey] as? String, "ws-1")
        XCTAssertEqual(syncReply[WatchRefreshProtocol.reqIdKey] as? UInt64, 42)
        XCTAssertEqual(syncReply[WatchRefreshProtocol.effectiveHbSecKey] as? Int, 6)
        XCTAssertEqual(syncReply[WatchRefreshProtocol.lastScanAgeSecKey] as? Int, 14)
        XCTAssertEqual(syncReply[WatchRefreshProtocol.scanOkKey] as? Bool, false)
        XCTAssertEqual(syncReply[WatchRefreshProtocol.upstreamAgeSecKey] as? Int, 2)
        XCTAssertEqual(syncReply[WatchRefreshProtocol.upstreamGenKey] as? UInt64, 7)
        XCTAssertEqual(syncReply[WatchRefreshProtocol.relayEpochKey] as? String, "abcd1234")
        XCTAssertNil(syncReply["summary_json"])
    }

    func testRelayWatchSessionGateRestartCollisionAndWatchSwitch() {
        var gate = RelayWatchSessionGate(maxRetiredCount: 3)
        // Missing/zero identifiers are ignored.
        XCTAssertEqual(gate.evaluateRefresh(sessionId: nil, reqId: 1), .ignore)
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "", reqId: 1), .ignore)
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-A", reqId: 0), .ignore)

        // Pre-stop arriving when no active session exists blocks delayed refresh(pre, 1) without retiring pre.
        XCTAssertEqual(gate.evaluateStop(sessionId: "watch-pre", reqId: 1), .preStopped(sessionId: "watch-pre", reqId: 1))
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-pre", reqId: 1), .ignore)
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-pre", reqId: 2), .accept(supersedePrevious: false))
        gate.retireCurrentSession()

        // Cross-session pre-stop (watch-X stop arrives while watch-Y is active) blocks delayed refresh(X,1) without interrupting Y.
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-Y", reqId: 1), .accept(supersedePrevious: false))
        XCTAssertEqual(gate.evaluateStop(sessionId: "watch-X", reqId: 1), .preStopped(sessionId: "watch-X", reqId: 1))
        XCTAssertTrue(gate.matchesActive(sessionId: "watch-Y", reqId: 1))
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-X", reqId: 1), .ignore)
        XCTAssertTrue(gate.matchesActive(sessionId: "watch-Y", reqId: 1))
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-X", reqId: 2), .accept(supersedePrevious: true))
        gate.retireCurrentSession()

        // Session A accepts monotonic reqId 1 -> 5; duplicate 5 is idempotent; stale 4 is ignored.
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-A", reqId: 1), .accept(supersedePrevious: false))
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-A", reqId: 5), .accept(supersedePrevious: true))
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-A", reqId: 5), .idempotent)
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-A", reqId: 4), .ignore)

        // Deactivating lease prevents equal-ID 5 from reopening while allowing reqId 6.
        gate.deactivateLease()
        XCTAssertFalse(gate.hasActiveLease)
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-A", reqId: 5), .ignore)
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-A", reqId: 6), .accept(supersedePrevious: true))

        // Watch stop rejects mismatched reqId for the active session, records cross-session pre-stop without dropping A, and accepts matching stop.
        XCTAssertEqual(gate.evaluateStop(sessionId: "watch-A", reqId: 5), .ignore)
        XCTAssertEqual(gate.evaluateStop(sessionId: "watch-other", reqId: 1), .preStopped(sessionId: "watch-other", reqId: 1))
        XCTAssertTrue(gate.matchesActive(sessionId: "watch-A", reqId: 6))
        XCTAssertEqual(gate.evaluateStop(sessionId: "watch-A", reqId: 6), .stop(sessionId: "watch-A", reqId: 6))
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-A", reqId: 6), .ignore)

        // Reinstall / restart generates fresh random session ID starting at reqId=1 (zero clock skew deadlock!).
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-B", reqId: 1), .accept(supersedePrevious: true))
        XCTAssertTrue(gate.matchesActive(sessionId: "watch-B", reqId: 1))
        // Late refresh from retired Watch A MUST be ignored even with higher reqId.
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-A", reqId: 99), .ignore)

        // Pre-stop arriving before delayed reqId=2 blocks reqId=2 without retiring watch-B.
        XCTAssertEqual(gate.evaluateStop(sessionId: "watch-B", reqId: 2), .stop(sessionId: "watch-B", reqId: 2))
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-B", reqId: 2), .ignore)
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-B", reqId: 3), .accept(supersedePrevious: true))

        // Paired Watch switch permanently retires active session.
        gate.retireCurrentSession()
        XCTAssertFalse(gate.hasActiveLease)
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "watch-B", reqId: 4), .ignore)

        // Bounded ring keeps only the latest `maxRetiredCount` retired IDs.
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "s1", reqId: 1), .accept(supersedePrevious: false))
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "s2", reqId: 1), .accept(supersedePrevious: true))
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "s3", reqId: 1), .accept(supersedePrevious: true))
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "s4", reqId: 1), .accept(supersedePrevious: true))
        XCTAssertEqual(gate.retiredSessionIds, ["s1", "s2", "s3"])
    }

    func testScanHealthProofAndHUDStaleOverride() {
        XCTAssertNil(WatchStreamPolicy.isScanHealthy(scanOk: nil, lastScanAgeSec: nil))
        XCTAssertEqual(WatchStreamPolicy.isScanHealthy(scanOk: nil, lastScanAgeSec: 10), true)
        XCTAssertEqual(WatchStreamPolicy.isScanHealthy(scanOk: nil, lastScanAgeSec: 11), false)
        XCTAssertEqual(WatchStreamPolicy.isScanHealthy(scanOk: false, lastScanAgeSec: 1), false)
        XCTAssertEqual(WatchStreamPolicy.isScanHealthy(scanOk: true, lastScanAgeSec: 20), true)

        // Even with fresh lease and recent heartbeat (0.5s), stuck scanner forces `.stale`.
        XCTAssertEqual(
            WatchStreamPolicy.evaluateHUDState(
                hasFreshLease: true,
                isSyncingFast: false,
                isSlowOffline: false,
                effectiveHeartbeatSec: 3,
                elapsedSinceLivenessSec: 0.5,
                scanHealthy: false
            ),
            .stale
        )
        // Legacy server (scanHealthy == nil) stays `.live`.
        XCTAssertEqual(
            WatchStreamPolicy.evaluateHUDState(
                hasFreshLease: true,
                isSyncingFast: false,
                isSlowOffline: false,
                effectiveHeartbeatSec: 3,
                elapsedSinceLivenessSec: 0.5,
                scanHealthy: nil
            ),
            .live
        )
    }

    func testStreamPolicyHUDStatesAndRetryEscalation() {
        // Eco / unnegotiated server disables missed-hb staleness check completely.
        XCTAssertNil(WatchStreamPolicy.staleThresholdSeconds(effectiveHeartbeatSec: nil))
        XCTAssertEqual(WatchStreamPolicy.staleThresholdSeconds(effectiveHeartbeatSec: 6), 9.0)
        XCTAssertEqual(WatchStreamPolicy.staleThresholdSeconds(effectiveHeartbeatSec: 3), 5.5)

        XCTAssertEqual(
            WatchStreamPolicy.evaluateHUDState(
                hasFreshLease: true,
                isSyncingFast: false,
                isSlowOffline: false,
                effectiveHeartbeatSec: nil,
                elapsedSinceLivenessSec: 17.0
            ),
            .live
        )

        // Balanced 6s: fresh at 8s, Stale after 9s even while lease is still open.
        XCTAssertEqual(
            WatchStreamPolicy.evaluateHUDState(
                hasFreshLease: true,
                isSyncingFast: false,
                isSlowOffline: false,
                effectiveHeartbeatSec: 6,
                elapsedSinceLivenessSec: 8.0
            ),
            .live
        )
        XCTAssertEqual(
            WatchStreamPolicy.evaluateHUDState(
                hasFreshLease: true,
                isSyncingFast: false,
                isSlowOffline: false,
                effectiveHeartbeatSec: 6,
                elapsedSinceLivenessSec: 9.5
            ),
            .stale
        )

        // Planned 18->20s gap (lease expired, syncing active) -> Syncing yellow dot.
        XCTAssertEqual(
            WatchStreamPolicy.evaluateHUDState(
                hasFreshLease: false,
                isSyncingFast: true,
                isSlowOffline: false,
                effectiveHeartbeatSec: 6,
                elapsedSinceLivenessSec: 2.0
            ),
            .syncing
        )

        // Exhausted fast retries -> Offline red dot.
        XCTAssertEqual(
            WatchStreamPolicy.evaluateHUDState(
                hasFreshLease: false,
                isSyncingFast: false,
                isSlowOffline: true,
                effectiveHeartbeatSec: 6,
                elapsedSinceLivenessSec: 24.0
            ),
            .offline
        )

        // Retry schedule: exactly 6 fast attempts at 3s, then 20s slow retries forever until fresh snapshot.
        // Wrist-down / non-snapshot events must NOT clear retryState.
        var retry = WatchRetryState()
        for _ in 0..<6 {
            XCTAssertEqual(retry.nextDelayAfterFailure(), 3.0)
            XCTAssertFalse(retry.inSlowMode)
        }
        XCTAssertEqual(retry.nextDelayAfterFailure(), 20.0)
        XCTAssertTrue(retry.inSlowMode)
        XCTAssertEqual(retry.nextDelayAfterFailure(), 20.0)
        retry.resetOnFreshSnapshot()
        XCTAssertFalse(retry.inSlowMode)
        XCTAssertEqual(retry.fastAttemptsCompleted, 0)
        XCTAssertEqual(retry.nextDelayAfterFailure(), 3.0)
    }

    func testFlightLogBoundedRingAndZeroSecretFields() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ww-flight-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let logURL = tmpDir.appendingPathComponent("flight-log.jsonl")
        let logger = FlightLog(url: logURL, end: "watch", maxBytes: 4096)
        for i in 0..<80 {
            logger.log("snap_rx", sid: "abcdef12-9999", req: UInt64(i + 1), seq: i, hb: 3, scanOk: i % 2 == 0, reason: "ok", extra: "n=4")
        }
        logger.flush()
        let data = try Data(contentsOf: logURL)
        XCTAssertLessThanOrEqual(data.count, 4096)
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        XCTAssertGreaterThan(lines.count, 5)
        let last = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines.last!.utf8)) as? [String: Any])
        XCTAssertEqual(last["end"] as? String, "watch")
        XCTAssertEqual(last["ev"] as? String, "snap_rx")
        XCTAssertEqual(last["sid"] as? String, "abcdef12")
        XCTAssertEqual(last["req"] as? Int, 80)
        XCTAssertEqual(last["seq"] as? Int, 79)
        XCTAssertNotNil(last["ts_ms"])
    }

    func testSafeBackgroundRemainingSecondsHandlesDBLMaxAndEdges() {
        XCTAssertNil(WatchStreamPolicy.safeBackgroundRemainingSeconds(Double.greatestFiniteMagnitude))
        XCTAssertNil(WatchStreamPolicy.safeBackgroundRemainingSeconds(.infinity))
        XCTAssertNil(WatchStreamPolicy.safeBackgroundRemainingSeconds(-.infinity))
        XCTAssertNil(WatchStreamPolicy.safeBackgroundRemainingSeconds(.nan))
        XCTAssertNil(WatchStreamPolicy.safeBackgroundRemainingSeconds(-1.0))
        XCTAssertNil(WatchStreamPolicy.safeBackgroundRemainingSeconds(3601.0))
        XCTAssertEqual(WatchStreamPolicy.safeBackgroundRemainingSeconds(0.0), 0)
        XCTAssertEqual(WatchStreamPolicy.safeBackgroundRemainingSeconds(24.6), 25)
        XCTAssertEqual(WatchStreamPolicy.safeBackgroundRemainingSeconds(3600.0), 3600)
    }

    func testIsSyncDueRespectsEcoCadenceAndState() {
        XCTAssertEqual(WatchRefreshProtocol.syncAction, "sync")
        XCTAssertEqual(WatchLeaseState.idle.trackedReqId, nil)
        XCTAssertEqual(WatchLeaseState.waiting(reqId: 3).trackedReqId, 3)
        XCTAssertNil(WatchLeaseState.waiting(reqId: 3).activeReqId)
        XCTAssertEqual(WatchLeaseState.active(reqId: 4).activeReqId, 4)

        // Eco / unnegotiated never sends periodic sync.
        XCTAssertFalse(WatchStreamPolicy.isSyncDue(isSceneActive: true, hasActiveLease: true, isWaiting: false, cadenceSec: nil, elapsedSinceLastSyncSec: 30.0))
        // Clamped 3s & Balanced 6s fire when elapsed >= cadence.
        XCTAssertFalse(WatchStreamPolicy.isSyncDue(isSceneActive: true, hasActiveLease: true, isWaiting: false, cadenceSec: 3, elapsedSinceLastSyncSec: 2.9))
        XCTAssertTrue(WatchStreamPolicy.isSyncDue(isSceneActive: true, hasActiveLease: true, isWaiting: false, cadenceSec: 3, elapsedSinceLastSyncSec: 3.0))
        XCTAssertFalse(WatchStreamPolicy.isSyncDue(isSceneActive: true, hasActiveLease: true, isWaiting: false, cadenceSec: 6, elapsedSinceLastSyncSec: 5.9))
        XCTAssertTrue(WatchStreamPolicy.isSyncDue(isSceneActive: true, hasActiveLease: true, isWaiting: false, cadenceSec: 6, elapsedSinceLastSyncSec: 6.0))
        // Inactive / no active lease / in-flight never sends periodic sync.
        XCTAssertFalse(WatchStreamPolicy.isSyncDue(isSceneActive: false, hasActiveLease: true, isWaiting: false, cadenceSec: 3, elapsedSinceLastSyncSec: 10.0))
        XCTAssertFalse(WatchStreamPolicy.isSyncDue(isSceneActive: true, hasActiveLease: false, isWaiting: false, cadenceSec: 3, elapsedSinceLastSyncSec: 10.0))
        XCTAssertFalse(WatchStreamPolicy.isSyncDue(isSceneActive: true, hasActiveLease: true, isWaiting: true, cadenceSec: 3, elapsedSinceLastSyncSec: 10.0))
    }
}
