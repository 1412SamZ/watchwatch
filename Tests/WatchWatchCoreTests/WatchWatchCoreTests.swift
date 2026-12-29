import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import WatchWatchCore

final class WatchWatchCoreTests: XCTestCase {

    private func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // WatchWatchCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    private func loadPack() throws -> PixtuoidSpritePack {
        let url = repoRoot().appendingPathComponent("Assets/PixtuoidSprites/sprites.json")
        return try PixtuoidSpritePack.load(from: url)
    }

    func testUnknownFieldsAndEnumsDecodeGracefully() throws {
        let json = """
        {
          "v": 2,
          "type": "snapshot",
          "session_id": "ww-test-01",
          "seq": 7,
          "now_ms": 1800000000000,
          "future_top_level_field": {"nested": [1, 2, 3]},
          "machine": {"name": "lab", "os": {"kind": "freebsd_future"}},
          "agents": [
            {
              "id": 42,
              "source": "new-agent",
              "cwd_basename": "app",
              "activity": {"state": "warp_speed", "tool": {"kind": "quantum_edit"}},
              "state_since_ms": 1799999999000,
              "created_ms": 1799999900000,
              "tool_calls": 2,
              "tokens": 500,
              "extra_future_key": true
            }
          ]
        }
        """
        let env = try SnapshotEnvelope.decodeLine(Data(json.utf8))
        XCTAssertEqual(env.v, 2)
        XCTAssertEqual(env.machine.os.kind, .other)
        XCTAssertEqual(env.agents.first?.activity.state, .unknown)
        XCTAssertEqual(env.agents.first?.activity.tool?.kind, .other)
    }

    func testZeroReinitAcrossSilenceDropJitterAndSocketInterrupt() throws {
        let relay = RelayStateMachine(silenceLimitSeconds: 300)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        let f1 = SnapshotEnvelope(
            sessionId: "ww-01",
            seq: 1,
            nowMs: 1_800_000_000_000,
            machine: MachineInfo(name: "studio", os: .macos),
            agents: [
                AgentSnapshot(id: 1, source: "codex", cwdBasename: "api", activity: AgentActivity(state: .running, tool: .edit), stateSinceMs: 1_799_999_995_000, createdMs: 1_799_999_900_000, toolCalls: 3, tokens: 1200)
            ]
        )
        XCTAssertEqual(relay.apply(envelope: f1, receivedAt: t0), .applied(f1.toWatchSummary(isDemo: false)))

        // 180 seconds of total silence -> STILL inside 300s grace window, NO reconnect/reinit!
        XCTAssertFalse(relay.isBeyondSilenceGrace(now: t0.addingTimeInterval(180)))
        XCTAssertEqual(relay.falseReconnectCount, 0)
        XCTAssertEqual(relay.sessionReinitCount, 0)
        XCTAssertNotNil(relay.latestSummary)

        // Duplicate & out-of-order frames ignored silently
        let staleSeq = SnapshotEnvelope(
            sessionId: "ww-01", seq: 1, nowMs: 1_800_000_005_000,
            machine: f1.machine, agents: f1.agents
        )
        XCTAssertEqual(relay.apply(envelope: staleSeq, receivedAt: t0.addingTimeInterval(5)), .ignoredStale)

        let staleClock = SnapshotEnvelope(
            sessionId: "ww-01", seq: 2, nowMs: 1_799_999_999_000,
            machine: f1.machine, agents: f1.agents
        )
        XCTAssertEqual(relay.apply(envelope: staleClock, receivedAt: t0.addingTimeInterval(6)), .ignoredStale)

        // Physical socket interrupt -> resume preserves cache & session_id without logical reinit
        relay.recordPhysicalSocketDrop()
        XCTAssertEqual(relay.physicalResumeCount, 1)
        XCTAssertEqual(relay.sessionReinitCount, 0)
        XCTAssertNotNil(relay.latestSummary)
        let resume = relay.makeResumeRequest()
        XCTAssertEqual(resume.sessionId, "ww-01")
        XCTAssertEqual(resume.lastSeq, 1)

        // Jump from seq 1 -> seq 5 (simulating 3 dropped packets) recovers cleanly
        let f5 = SnapshotEnvelope(
            sessionId: "ww-01", seq: 5, nowMs: 1_800_000_200_000,
            machine: f1.machine, agents: []
        )
        if case .applied(let summary) = relay.apply(envelope: f5, receivedAt: t0.addingTimeInterval(200)) {
            XCTAssertEqual(summary.seq, 5)
        } else {
            XCTFail("Expected dropped-packet jump seq 1->5 to apply cleanly")
        }
        XCTAssertEqual(relay.sessionReinitCount, 0)

        // Incompatible wire version is surfaced explicitly without corrupting cached summary
        let bad = SnapshotEnvelope(v: 99, sessionId: "ww-01", seq: 6, nowMs: 1_800_000_210_000, machine: f1.machine, agents: [])
        XCTAssertEqual(relay.apply(envelope: bad), .incompatibleVersion(99))
        XCTAssertEqual(relay.latestSummary?.seq, 5)
    }

    func testWatchSummaryContainsZeroSecrets() throws {
        let summary = WatchSummary.demoSnapshot()
        let encoded = try String(data: JSONEncoder().encode(summary), encoding: .utf8) ?? ""
        for forbidden in ["password", "token_secret", "fingerprint", "privateKey", "transcript", "127.0.0.1", "tls", "p12"] {
            XCTAssertFalse(encoded.lowercased().contains(forbidden.lowercased()), "WatchSummary leaked forbidden keyword: \(forbidden)")
        }
    }

    func testNotificationDeduplicator() {
        var dedup = WatchNotificationDeduplicator()
        let s1 = WatchSummary.demoSnapshot(nowMs: 1_000_000)
        let first = dedup.newAlerts(in: s1)
        XCTAssertEqual(first.count, 2)
        // Re-delivering same stalled state triggers 0 duplicate alerts
        let second = dedup.newAlerts(in: s1)
        XCTAssertEqual(second.count, 0)

        // Once resolved then alerted again at a new timestamp, it alerts cleanly
        let cleared = WatchSummary(sessionId: "ww", seq: 2, nowMs: 1_010_000, machineName: "mac", agents: [])
        XCTAssertEqual(dedup.newAlerts(in: cleared).count, 0)
        let reAlert = WatchSummary.demoSnapshot(nowMs: 1_020_000)
        XCTAssertEqual(dedup.newAlerts(in: reAlert).count, 2)
    }

    func testSpritePackLoadsAllRequiredAssets() throws {
        let pack = try loadPack()
        XCTAssertGreaterThanOrEqual(pack.bundle.sprites.count, 40)
        XCTAssertEqual(pack.hairstyles.count, 9)
        XCTAssertNotNil(pack.frame("desk@4x"))
        XCTAssertNotNil(pack.frame("typing_0@4x"))
        XCTAssertNotNil(pack.frame("cat_sit_0@4x"))
        XCTAssertNotNil(pack.frame("token_tower@4x", index: 2))
    }

    func testChibiBaseAndDLCPackHardGates() throws {
        let baseURL = repoRoot().appendingPathComponent("Assets/ChibiSprites/characters.json")
        let dlcURL = repoRoot().appendingPathComponent("Assets/ChibiDLC/ai_girls_showcase.json")
        let chibiPack = try ChibiCharacterPack.load(baseURL: baseURL, dlcURLs: [dlcURL])

        XCTAssertEqual(chibiPack.baseCharacters.count, 6)
        XCTAssertEqual(chibiPack.dlcCharacters.count, 16)
        XCTAssertTrue(chibiPack.baseCharacters.allSatisfy { !$0.isDLC })
        XCTAssertTrue(chibiPack.dlcCharacters.allSatisfy { $0.isDLC })
        for ch in chibiPack.allCharacters {
            XCTAssertTrue(ch.isValidGrid, "\(ch.id) failed grid validation")
            XCTAssertLessThanOrEqual(ch.palette.count, 12, "\(ch.id) exceeded 12-color pixel cap")
            for eyeList in [ch.workingEyes, ch.waitingEyes, ch.idleEyes] {
                XCTAssertEqual(eyeList.count, 6, "\(ch.id) expected 6 symmetric eye pixels")
                let xs = eyeList.map { $0[0] }
                if let mn = xs.min(), let mx = xs.max() {
                    XCTAssertLessThanOrEqual(abs(Double(mn + mx) / 2.0 - Double(ch.eyeCenterX)), 0.5)
                }
            }
        }

        // RV-R2 #4: ChibiCharacterPack.init enforces base/DLC separation directly.
        let sampleBase = try XCTUnwrap(chibiPack.baseCharacters.first)
        let sampleDLC = try XCTUnwrap(chibiPack.dlcCharacters.first(where: { $0.id == "deepseek" }))
        let mixedPack = ChibiCharacterPack(baseCharacters: [sampleBase, sampleDLC], dlcCharacters: [sampleBase, sampleDLC])
        XCTAssertEqual(mixedPack.baseCharacters.map { $0.id }, [sampleBase.id])
        XCTAssertEqual(mixedPack.dlcCharacters.map { $0.id }, [sampleDLC.id])

        // RV-R2 #3: Invalid row dimensions safely return nil instead of crashing.
        let badChar = ChibiCharacterData(
            id: "bad", displayName: "Bad", tagline: nil, w: 4, h: 4,
            eyeCenterX: 2, eyeCenterY: 2, chinY: 3, crownY: 0,
            isDLC: true, providerHints: [], matchKeywords: [],
            palette: ["O": "#000000"], eyeToken: "O", leftEyeHex: nil, rightEyeHex: nil,
            workingEyes: [], waitingEyes: [], idleEyes: [],
            rows: ["..", ".."], roleTokens: nil, headgear: nil
        )
        XCTAssertFalse(badChar.isValidGrid)
        XCTAssertNil(PixelOfficeRenderer.renderStandaloneChibi(badChar))
        let guardedPack = ChibiCharacterPack(baseCharacters: [sampleBase], dlcCharacters: [badChar])
        XCTAssertTrue(guardedPack.dlcCharacters.isEmpty)

        // DLC assignment rules:
        let demo = WatchSummary.demoSnapshot()
        // (a) Empty enabledDLCIds => 0 DLC seats (100% pure original base B) + agent-ID-seeded selection.
        let noneAssigned = chibiPack.assignCharacters(for: demo.agents, enabledDLCIds: [], allowDLCForUnmatched: false)
        XCTAssertEqual(noneAssigned.count, demo.agents.count)
        XCTAssertEqual(noneAssigned.compactMap { $0 }.filter { $0.isDLC }.count, 0)
        let singlePicks = Set((UInt64(1)...40).compactMap { id in
            chibiPack.assignCharacters(
                for: [AgentSnapshot(id: id, source: "local", cwdBasename: "x", activity: AgentActivity(state: .idle), stateSinceMs: demo.nowMs, createdMs: demo.nowMs, toolCalls: 0, tokens: 0)],
                enabledDLCIds: []
            ).first??.id
        })
        XCTAssertGreaterThan(singlePicks.count, 1, "Single-agent base fallback must vary by agent ID instead of locking to baseCharacters[0]")

        // (b) Exact auto-match with allow=false: DeepSeek agent gets deepseek, non-DeepSeek stays base B.
        let nowMs = demo.nowMs
        let withDeepSeek = demo.agents + [
            AgentSnapshot(
                id: 0xDEAD,
                source: "deepseek-cli",
                cwdBasename: "solver",
                activity: AgentActivity(state: .running, tool: .bash),
                stateSinceMs: nowMs - 3_000,
                createdMs: nowMs - 10_000,
                toolCalls: 2,
                tokens: 500
            )
        ]
        let exactOnly = chibiPack.assignCharacters(for: withDeepSeek, enabledDLCIds: ["deepseek"], allowDLCForUnmatched: false)
        XCTAssertEqual(exactOnly.last??.id, "deepseek")
        XCTAssertEqual(exactOnly.dropLast().compactMap { $0 }.filter { $0.isDLC }.count, 0)

        // (c) deepseek ON + allow=false + zero DeepSeek agents => 0 DLC seats.
        let noMatchClosed = chibiPack.assignCharacters(for: demo.agents, enabledDLCIds: ["deepseek"], allowDLCForUnmatched: false)
        XCTAssertEqual(noMatchClosed.compactMap { $0 }.filter { $0.isDLC }.count, 0)

        // (c2) Empty baseCharacters must NOT suppress valid enabled DLC assignments.
        let dlcOnlyPack = ChibiCharacterPack(baseCharacters: [], dlcCharacters: [sampleDLC])
        let dlcOnlyAssigned = dlcOnlyPack.assignCharacters(for: withDeepSeek, enabledDLCIds: ["deepseek"], allowDLCForUnmatched: false)
        XCTAssertEqual(dlcOnlyAssigned.last??.id, "deepseek")
        XCTAssertNil(dlcOnlyAssigned.first ?? nil)

        // (d) Short 2-letter keyword "ag" must NOT falsely match "image-generator".
        let falsePosAgent = [
            AgentSnapshot(
                id: 0x5555,
                source: "image-generator",
                cwdBasename: "assets",
                activity: AgentActivity(state: .running, tool: .other),
                stateSinceMs: nowMs - 1_000,
                createdMs: nowMs - 5_000,
                toolCalls: 1,
                tokens: 100
            )
        ]
        let noFalseMatch = chibiPack.assignCharacters(for: falsePosAgent, enabledDLCIds: ["gemini"], allowDLCForUnmatched: false)
        XCTAssertEqual(noFalseMatch.compactMap { $0 }.filter { $0.isDLC }.count, 0)

        // (e) deepseek ON + allow=true + zero DeepSeek agents => prioritized ahead of base B (1 seat, deterministic).
        let unmatchedSingle = chibiPack.assignCharacters(for: demo.agents, enabledDLCIds: ["deepseek"], allowDLCForUnmatched: true)
        let unmatchedSingleDLCs = unmatchedSingle.compactMap { $0 }.filter { $0.isDLC }
        XCTAssertEqual(unmatchedSingleDLCs.count, 1)
        XCTAssertEqual(unmatchedSingleDLCs.first?.id, "deepseek")

        // (f) Multiple DLCs ON (deepseek + mistral) + allow=true + zero keyword matches => BOTH placed ahead of base B.
        let unmatchedMulti = chibiPack.assignCharacters(for: demo.agents, enabledDLCIds: ["deepseek", "mistral"], allowDLCForUnmatched: true)
        let unmatchedMultiIds = Set(unmatchedMulti.compactMap { $0 }.filter { $0.isDLC }.map { $0.id })
        XCTAssertEqual(unmatchedMultiIds, Set(["deepseek", "mistral"]))

        // (g) All 16 DLCs ON + allow=true => every agent gets an enabled DLC (higher priority than base B).
        let allIds = Set(chibiPack.dlcCharacters.map { $0.id })
        let allOn = chibiPack.assignCharacters(for: demo.agents, enabledDLCIds: allIds, allowDLCForUnmatched: true)
        XCTAssertEqual(allOn.compactMap { $0 }.filter { $0.isDLC }.count, demo.agents.count)

        // Procedural look invariants: roleTokens/headgear present on all 6 base chars,
        // glasses ALWAYS locked to .dot eyes, beanie ALWAYS .none headgear, DLC untouched.
        for ch in chibiPack.baseCharacters {
            XCTAssertNotNil(ch.roleTokens, "\(ch.id) missing roleTokens")
            XCTAssertNotNil(ch.headgear, "\(ch.id) missing headgear anchor")
        }
        if let glasses = chibiPack.baseCharacters.first(where: { $0.id == "glasses" }) {
            for id in UInt64(1)...100 {
                XCTAssertEqual(ChibiLook.resolve(for: id, character: glasses).eyeStyle, .dot)
            }
        }
        if let beanie = chibiPack.baseCharacters.first(where: { $0.id == "beanie" }) {
            for id in UInt64(1)...100 {
                XCTAssertEqual(ChibiLook.resolve(for: id, character: beanie).headgear, .none)
            }
        }
        if let dlc = chibiPack.dlcCharacters.first {
            let look = ChibiLook.resolve(for: 999, character: dlc)
            XCTAssertEqual(look.headgear, .none)
            XCTAssertEqual(look.eyeStyle, .dot)
        }
        // Check deterministic look diversity across 100 sample IDs on `ahoge`.
        if let ahoge = chibiPack.baseCharacters.first(where: { $0.id == "ahoge" }) {
            let styles = Set((UInt64(1)...100).map { ChibiLook.resolve(for: $0, character: ahoge).eyeStyle })
            let gears = Set((UInt64(1)...100).map { ChibiLook.resolve(for: $0, character: ahoge).headgear })
            XCTAssertEqual(styles.count, 4, "All 4 approved eye styles should appear")
            XCTAssertEqual(gears.count, 3, "All 3 headgear options (none/studio/catEars) should appear")
        }

        // Export real CoreGraphics 2x preview using Chibi + Pixtuoid furniture
        let pack = try loadPack()
        let renderer = PixelOfficeRenderer(pack: pack, chibiPack: chibiPack)
        renderer.enabledDLCIds = ["deepseek", "gemini"]
        renderer.allowDLCForUnmatched = true
        let layout46 = OfficeLayout.compute(viewportWidthPt: 208, viewportHeightPt: 248)
        let previewDir = repoRoot().appendingPathComponent(".test-artifacts/previews")
        try FileManager.default.createDirectory(at: previewDir, withIntermediateDirectories: true)
        if let img = renderer.renderFrame(summary: demo, layout: layout46, pageIndex: 0, tick: 0, mode: .v1Optimized),
           let upscaled = upscaleNearest(img, factor: 2) {
            try savePNG(upscaled, to: previewDir.appendingPathComponent("chibi_s12_46mm_p0.png"))
        }
    }

    func testV0VsV1RenderPowerBenchmarkAndExportPreviews() throws {
        let pack = try loadPack()
        let demo = WatchSummary.demoSnapshot()
        let quiet = WatchSummary(
            sessionId: "ww-quiet",
            seq: 1,
            nowMs: demo.nowMs,
            machineName: "studio-mac",
            agents: demo.agents.filter { $0.activity.state == .idle }
        )
        let layout46 = OfficeLayout.compute(viewportWidthPt: 208, viewportHeightPt: 248)
        let layout40 = OfficeLayout.compute(viewportWidthPt: 162, viewportHeightPt: 197)
        let layout42 = OfficeLayout.compute(viewportWidthPt: 187, viewportHeightPt: 223)
        let layout49 = OfficeLayout.compute(viewportWidthPt: 205, viewportHeightPt: 251)

        // Priority layout check (legibility > density): 40/42mm show 4 non-overlapping desks; 46/49mm show 6
        XCTAssertEqual(layout40.desksPerPage, 4)
        XCTAssertEqual(layout42.desksPerPage, 4)
        XCTAssertEqual(layout46.desksPerPage, 6)
        XCTAssertEqual(layout49.desksPerPage, 6)

        // Hit-testing check: tapping occupied desk returns right agent; tapping sky or empty desk returns nil
        let firstSlot = layout46.slots[0]
        XCTAssertEqual(
            layout46.agentIndex(
                at: CGPoint(x: firstSlot.deskOriginX + 28, y: firstSlot.deskOriginY + 12),
                pageIndex: 0,
                agentCount: demo.agents.count
            ),
            0
        )
        // Sky/clock area above desks -> nil (flips page instead)
        XCTAssertNil(layout46.agentIndex(at: CGPoint(x: 104, y: 12), pageIndex: 0, agentCount: demo.agents.count))
        // Page 1 has only 2 agents (indices 6, 7), so slot 2 (index 8) is unoccupied -> nil
        let thirdSlot = layout46.slots[2]
        XCTAssertNil(
            layout46.agentIndex(
                at: CGPoint(x: thirdSlot.deskOriginX + 28, y: thirdSlot.deskOriginY + 12),
                pageIndex: 1,
                agentCount: demo.agents.count
            )
        )

        // 1) 60s Active workload simulation: v0 (30 FPS = 1800 frames) vs v1 (1 FPS = 60 frames)
        let v0 = PixelOfficeRenderer(pack: pack)
        for tick in 0..<180 { // sample 180 frames (6s of 30 FPS) for fast unit test, scale x10 for 60s report
            _ = v0.renderFrame(summary: demo, layout: layout46, pageIndex: 0, tick: tick, mode: .v0NaiveBaseline)
        }
        let v1 = PixelOfficeRenderer(pack: pack)
        for tick in 0..<6 { // 6s of 1 FPS active micro-tick
            _ = v1.renderFrame(summary: demo, layout: layout46, pageIndex: 0, tick: tick, mode: .v1Optimized)
        }

        // 2) 60s Quiet/Idle workload simulation: v0 still 1800 frames vs v1 = 1 initial frame (0 FPS thereafter!)
        XCTAssertFalse(PixelOfficeRenderer.shouldAnimate(summary: quiet, isSceneActive: true, mode: .v1Optimized))
        XCTAssertFalse(PixelOfficeRenderer.shouldAnimate(summary: demo, isSceneActive: false, mode: .v1Optimized))

        let frameReductionActive = Double(v0.metrics.framesRendered) / Double(max(1, v1.metrics.framesRendered))
        let pixelReductionActive = Double(v0.metrics.pixelsWritten) / Double(max(1, v1.metrics.pixelsWritten))
        let cpuRatioActive = Double(v0.metrics.totalRenderNs) / Double(max(1, v1.metrics.totalRenderNs))
        let idleFrameReduction60s = 1800.0 / 1.0 // 30 FPS * 60s vs 1 static frame

        print(String(format: """
        === V0 vs V1 RENDER BENCHMARK (6s active sample, 46mm 208x248) ===
        v0NaiveBaseline : frames=%d bgBakes=%d pixels=%lld sprites=%d avg=%.2fms total=%.2fms
        v1Optimized     : frames=%d bgBakes=%d pixels=%lld sprites=%d avg=%.2fms total=%.2fms
        Active ratio    : frames=%.1fx  pixels=%.1fx  cpuTime=%.1fx
        Quiet 60s ratio : frames=%.0fx (1800 vs 1 baked frame)
        AOD/Off 60s     : 0 FPS (shouldAnimate == false)
        """,
            v0.metrics.framesRendered, v0.metrics.backgroundBakes, v0.metrics.pixelsWritten, v0.metrics.spritesBlitted, v0.metrics.avgFrameMs, Double(v0.metrics.totalRenderNs) / 1e6,
            v1.metrics.framesRendered, v1.metrics.backgroundBakes, v1.metrics.pixelsWritten, v1.metrics.spritesBlitted, v1.metrics.avgFrameMs, Double(v1.metrics.totalRenderNs) / 1e6,
            frameReductionActive, pixelReductionActive, cpuRatioActive,
            idleFrameReduction60s
        ))

        XCTAssertGreaterThanOrEqual(frameReductionActive, 30.0)
        XCTAssertEqual(v1.metrics.backgroundBakes, 1)
        XCTAssertGreaterThan(cpuRatioActive, 10.0)

        // Export crisp multi-size previews (2x nearest-neighbor scaled for easy visual audit)
        let previewDir = repoRoot().appendingPathComponent(".test-artifacts/previews")
        try FileManager.default.createDirectory(at: previewDir, withIntermediateDirectories: true)

        let sizes: [(String, OfficeLayout, Int, Bool)] = [
            ("se3_40mm_p0", layout40, 0, false),
            ("s12_42mm_p0", layout42, 0, false),
            ("s12_46mm_p0", layout46, 0, false),
            ("s12_46mm_p1", layout46, 1, false),
            ("ultra4_49mm_p0", layout49, 0, false),
            ("s12_46mm_stale", layout46, 0, true),
        ]
        for (name, layout, page, stale) in sizes {
            guard let img = v1.renderFrame(summary: demo, layout: layout, pageIndex: page, tick: 0, mode: .v1Optimized, isStale: stale),
                  let upscaled = upscaleNearest(img, factor: 2)
            else {
                XCTFail("Failed to render \(name)")
                continue
            }
            let outURL = previewDir.appendingPathComponent("\(name).png")
            try savePNG(upscaled, to: outURL)
        }
    }

    func testUnifiedLeastUsedForDLCAndLegacyBase() throws {
        let baseURL = repoRoot().appendingPathComponent("Assets/ChibiSprites/characters.json")
        let dlcURL = repoRoot().appendingPathComponent("Assets/ChibiDLC/ai_girls_showcase.json")
        let chibiPack = try ChibiCharacterPack.load(baseURL: baseURL, dlcURLs: [dlcURL])
        let geminiTemplate = try XCTUnwrap(chibiPack.dlcCharacters.first(where: { $0.id == "gemini" }))

        func makeClone(id: String) -> ChibiCharacterData {
            ChibiCharacterData(
                id: id,
                displayName: id,
                tagline: nil,
                w: geminiTemplate.w,
                h: geminiTemplate.h,
                eyeCenterX: geminiTemplate.eyeCenterX,
                eyeCenterY: geminiTemplate.eyeCenterY,
                chinY: geminiTemplate.chinY,
                crownY: geminiTemplate.crownY,
                isDLC: true,
                providerHints: ["gemini"],
                matchKeywords: ["gemini"],
                palette: geminiTemplate.palette,
                eyeToken: geminiTemplate.eyeToken,
                leftEyeHex: geminiTemplate.leftEyeHex,
                rightEyeHex: geminiTemplate.rightEyeHex,
                workingEyes: geminiTemplate.workingEyes,
                waitingEyes: geminiTemplate.waitingEyes,
                idleEyes: geminiTemplate.idleEyes,
                rows: geminiTemplate.rows,
                roleTokens: nil,
                headgear: nil
            )
        }

        let clonePack = ChibiCharacterPack(
            baseCharacters: chibiPack.baseCharacters,
            dlcCharacters: [makeClone(id: "gem_a"), makeClone(id: "gem_b"), makeClone(id: "gem_c")]
        )
        let nowMs: Int64 = 1_700_000_000_000
        let geminiAgents: [AgentSnapshot] = (1...5).map { i in
            AgentSnapshot(
                id: UInt64(0x9000 + i * 17),
                source: "gemini-cli",
                cwdBasename: "p\(i)",
                activity: AgentActivity(state: .running, tool: .read),
                stateSinceMs: nowMs,
                createdMs: nowMs + Int64(i * 1_000),
                toolCalls: i,
                tokens: i * 100
            )
        }
        let dlcAssigned = clonePack.assignCharacters(
            for: geminiAgents,
            enabledDLCIds: ["gem_a", "gem_b", "gem_c"],
            allowDLCForUnmatched: false
        ).compactMap { $0?.id }
        XCTAssertEqual(dlcAssigned.count, 5)
        XCTAssertEqual(Set(dlcAssigned.prefix(3)), Set(["gem_a", "gem_b", "gem_c"]), "Pass 1 must exhaust unseen matching DLCs before repeating")
        let dlcFreq = Dictionary(grouping: dlcAssigned, by: { $0 }).mapValues { $0.count }
        XCTAssertLessThanOrEqual((dlcFreq.values.max() ?? 0) - (dlcFreq.values.min() ?? 0), 1)

        // Arrival stability: appending a newer agent must not reshuffle earlier agents.
        let dlcAssignedPlusOne = clonePack.assignCharacters(
            for: geminiAgents + [
                AgentSnapshot(
                    id: 0xABCD,
                    source: "gemini-cli",
                    cwdBasename: "p6",
                    activity: AgentActivity(state: .running, tool: .bash),
                    stateSinceMs: nowMs,
                    createdMs: nowMs + 99_000,
                    toolCalls: 1,
                    tokens: 50
                )
            ],
            enabledDLCIds: ["gem_a", "gem_b", "gem_c"],
            allowDLCForUnmatched: false
        ).compactMap { $0?.id }
        XCTAssertEqual(Array(dlcAssignedPlusOne.prefix(5)), dlcAssigned)

        // When allowDLCForUnmatched == true (non-forced pool mode), ALL enabled DLCs join the single
        // random pool (max 1 seat each, ahead of base/modular):
        // (1) Earlier unmatched agent keeps its DLC even when a newer matching-model agent arrives.
        let unmatchedEarly = AgentSnapshot(
            id: 0x0101,
            source: "local-worker",
            cwdBasename: "early",
            activity: AgentActivity(state: .running, tool: .read),
            stateSinceMs: nowMs,
            createdMs: nowMs + 100,
            toolCalls: 1,
            tokens: 10
        )
        let exactLate = AgentSnapshot(
            id: 0x0202,
            source: "gemini-cli",
            cwdBasename: "late",
            activity: AgentActivity(state: .running, tool: .read),
            stateSinceMs: nowMs,
            createdMs: nowMs + 50_000,
            toolCalls: 1,
            tokens: 10
        )
        let onlyEarly = clonePack.assignCharacters(for: [unmatchedEarly], enabledDLCIds: ["gem_a"], allowDLCForUnmatched: true)
        let withLateExact = clonePack.assignCharacters(for: [unmatchedEarly, exactLate], enabledDLCIds: ["gem_a"], allowDLCForUnmatched: true)
        XCTAssertEqual(onlyEarly.first??.id, "gem_a")
        XCTAssertEqual(withLateExact.first??.id, "gem_a")
        XCTAssertNotEqual(withLateExact.last??.id, "gem_a")

        // (2) Real-device regression: 6 ALL-Gemini agents + only `gemini` ON + allow=true => EXACTLY 1 Gemini girl (zero cloning).
        let sixGeminis: [AgentSnapshot] = (1...6).map { i in
            AgentSnapshot(
                id: UInt64(0x7000 + i * 41),
                source: "gemini-cli",
                cwdBasename: "g\(i)",
                activity: AgentActivity(state: .running, tool: .edit),
                stateSinceMs: nowMs,
                createdMs: nowMs + Int64(i * 1_000),
                toolCalls: i,
                tokens: i * 100
            )
        }
        let allGeminiSingleDLC = chibiPack.assignCharacters(
            for: sixGeminis,
            enabledDLCIds: ["gemini"],
            allowDLCForUnmatched: true
        ).compactMap { $0 }
        XCTAssertEqual(allGeminiSingleDLC.filter { $0.id == "gemini" }.count, 1)
        XCTAssertEqual(allGeminiSingleDLC.filter { $0.isDLC }.count, 1)

        // (3) 6 ALL-Gemini agents + `gemini` + `deepseek` ON + allow=true => 1 gemini + 1 deepseek + 4 base/modular.
        let allGeminiTwoDLCs = chibiPack.assignCharacters(
            for: sixGeminis,
            enabledDLCIds: ["gemini", "deepseek"],
            allowDLCForUnmatched: true
        ).compactMap { $0 }
        XCTAssertEqual(Set(allGeminiTwoDLCs.filter { $0.isDLC }.map { $0.id }), Set(["gemini", "deepseek"]))
        XCTAssertEqual(allGeminiTwoDLCs.filter { $0.isDLC }.count, 2)

        // (4) Exact forced mode (allow=false): 6 ALL-Gemini agents + only `gemini` ON => all 6 match `gemini`.
        let forcedAllGemini = chibiPack.assignCharacters(
            for: sixGeminis,
            enabledDLCIds: ["gemini"],
            allowDLCForUnmatched: false
        ).compactMap { $0 }
        XCTAssertEqual(forcedAllGemini.filter { $0.id == "gemini" }.count, 6)

        // Legacy base fallback (> 6 agents) must stay balanced (max - min <= 1).
        let manyUnmatched: [AgentSnapshot] = (1...14).map { i in
            AgentSnapshot(
                id: UInt64(0x100 + i * 31),
                source: "local-worker",
                cwdBasename: "w\(i)",
                activity: AgentActivity(state: .running, tool: .edit),
                stateSinceMs: nowMs,
                createdMs: nowMs + Int64(i * 500),
                toolCalls: i,
                tokens: i * 10
            )
        }
        let baseAssigned = chibiPack.assignCharacters(
            for: manyUnmatched,
            enabledDLCIds: [],
            allowDLCForUnmatched: false
        ).compactMap { $0?.id }
        XCTAssertEqual(baseAssigned.count, 14)
        let baseFreq = Dictionary(grouping: baseAssigned, by: { $0 }).mapValues { $0.count }
        XCTAssertEqual(baseFreq.count, 6)
        XCTAssertLessThanOrEqual((baseFreq.values.max() ?? 0) - (baseFreq.values.min() ?? 0), 1)
    }

    func testModularPartPackAssemblyAndCreatorReadiness() throws {
        let modURL = repoRoot().appendingPathComponent("Assets/ChibiSprites/modular_parts.json")
        let modPack = try XCTUnwrap(ModularPartPack.load(from: modURL))
        for slot in ModularSlot.allCases {
            let items = modPack.parts(in: slot)
            XCTAssertFalse(items.isEmpty, "Slot \(slot.rawValue) must not be empty")
            for item in items {
                XCTAssertTrue(item.isValid(in: modPack.canvas), "Part \(slot.rawValue)/\(item.id) exceeds canvas")
            }
        }

        // Compatibility rules shared by generator & future manual character creator ("捏人").
        let glassesBad = ModularCharacterRecipe(
            backHairId: "twintails",
            outfitId: "sailor",
            blushId: "soft_blush",
            eyeStyle: .round,
            frontHairId: "straight_bangs",
            eyewearId: "round_glasses",
            hairAccessoryId: "ahoge",
            headgearId: "beanie",
            hairPaletteId: "nonexistent_hair",
            outfitPaletteId: "slate",
            accentPaletteId: "cream",
            skinPaletteId: "peach",
            displayName: "MyCustomOC"
        )
        let normalized = glassesBad.normalized(using: modPack)
        XCTAssertEqual(normalized.eyeStyle, .dot, "Glasses must lock eyes to .dot")
        XCTAssertEqual(normalized.hairAccessoryId, "none", "Beanie must suppress conflicting crown hair accessory")
        XCTAssertEqual(normalized.hairPaletteId, modPack.palettes.hair.first?.id)

        let hatHairpin = ModularCharacterRecipe(
            backHairId: "bob", outfitId: "hoodie", blushId: "none", eyeStyle: .smile,
            frontHairId: "side_sweep", eyewearId: "none", hairAccessoryId: "hairpin",
            headgearId: "beret", hairPaletteId: "chestnut", outfitPaletteId: "mint",
            accentPaletteId: "cream", skinPaletteId: "peach"
        ).normalized(using: modPack)
        XCTAssertEqual(hatHairpin.hairAccessoryId, "none", "Beret must suppress frontHairAcc")

        let phonesRibbon = ModularCharacterRecipe(
            backHairId: "bob", outfitId: "hoodie", blushId: "none", eyeStyle: .smile,
            frontHairId: "side_sweep", eyewearId: "none", hairAccessoryId: "ribbon",
            headgearId: "studio_phones", hairPaletteId: "chestnut", outfitPaletteId: "mint",
            accentPaletteId: "cream", skinPaletteId: "peach"
        ).normalized(using: modPack)
        XCTAssertEqual(phonesRibbon.hairAccessoryId, "ribbon", "Headphones allow frontHairAcc ribbon")

        // Codable JSON round-trip (ready for persistence / WatchConnectivity).
        let encoded = try JSONEncoder().encode(normalized)
        let decoded = try JSONDecoder().decode(ModularCharacterRecipe.self, from: encoded)
        XCTAssertEqual(decoded, normalized)

        // Least-used distribution across 6 & 12 arriving unmatched agents.
        let nowMs: Int64 = 1_700_000_000_000
        let agents12: [AgentSnapshot] = (1...12).map { i in
            AgentSnapshot(
                id: UInt64(0x4000 + i * 53),
                source: "local-agent",
                cwdBasename: "t\(i)",
                activity: AgentActivity(state: i % 3 == 0 ? .idle : (i % 3 == 1 ? .running : .requiresAction), tool: .bash),
                stateSinceMs: nowMs,
                createdMs: nowMs + Int64(i * 1_000),
                toolCalls: i,
                tokens: i * 100
            )
        }
        let avatars12 = ChibiCharacterPack.assignAvatars(
            for: agents12,
            baseCharacters: [],
            dlcCharacters: [],
            modularPack: modPack
        )
        let recipes12 = avatars12.compactMap { avatar -> ModularCharacterRecipe? in
            if case .modular(let r) = avatar { return r }
            return nil
        }
        XCTAssertEqual(recipes12.count, 12)
        XCTAssertEqual(Set(recipes12.prefix(6).map { $0.backHairId }).count, 6)
        XCTAssertEqual(Set(recipes12.prefix(6).map { $0.frontHairId }).count, 6)
        XCTAssertEqual(Set(recipes12.prefix(6).map { $0.outfitId }).count, 6)
        XCTAssertEqual(Set(recipes12.prefix(6).map { $0.hairPaletteId }).count, 6)
        XCTAssertEqual(Set(recipes12.prefix(6).map { $0.outfitPaletteId }).count, 6)
        let backFreq = Dictionary(grouping: recipes12.map { $0.backHairId }, by: { $0 }).mapValues { $0.count }
        let frontFreq = Dictionary(grouping: recipes12.map { $0.frontHairId }, by: { $0 }).mapValues { $0.count }
        let outfitFreq = Dictionary(grouping: recipes12.map { $0.outfitId }, by: { $0 }).mapValues { $0.count }
        XCTAssertLessThanOrEqual((backFreq.values.max() ?? 0) - (backFreq.values.min() ?? 0), 1)
        XCTAssertLessThanOrEqual((frontFreq.values.max() ?? 0) - (frontFreq.values.min() ?? 0), 1)
        XCTAssertLessThanOrEqual((outfitFreq.values.max() ?? 0) - (outfitFreq.values.min() ?? 0), 1)

        // Custom recipe override hook honored & counted against next random pick (including hat/glasses buckets).
        let customId = agents12[0].id
        let withCustom = ChibiCharacterPack.assignAvatars(
            for: Array(agents12.prefix(2)),
            baseCharacters: [],
            dlcCharacters: [],
            modularPack: modPack,
            customRecipes: [customId: normalized]
        )
        if case .modular(let r0) = withCustom[0], case .modular(let r1) = withCustom[1] {
            XCTAssertEqual(r0, normalized)
            XCTAssertNotEqual(r1.backHairId, r0.backHairId, "Next agent must avoid already-used custom backHair")
            XCTAssertNotEqual(r1.frontHairId, r0.frontHairId, "Next agent must avoid already-used custom frontHair")
            XCTAssertNotEqual(r1.outfitId, r0.outfitId, "Next agent must avoid already-used custom outfit")
            XCTAssertEqual(r1.headgearId, "none", "Custom beanie must fill active headgear bucket so next agent stays bare-headed")
            XCTAssertEqual(r1.eyewearId, "none", "Custom glasses must fill active eyewear bucket so next agent stays bare-eyed")
        } else {
            XCTFail("Expected modular avatars for custom + random agents")
        }

        // Render real Watch office preview with pure modular assembled characters.
        let pack = try loadPack()
        let baseURL = repoRoot().appendingPathComponent("Assets/ChibiSprites/characters.json")
        let dlcURL = repoRoot().appendingPathComponent("Assets/ChibiDLC/ai_girls_showcase.json")
        let chibiPack = try ChibiCharacterPack.load(baseURL: baseURL, dlcURLs: [dlcURL])
        let renderer = PixelOfficeRenderer(pack: pack, chibiPack: chibiPack, modularPack: modPack)
        renderer.enabledDLCIds = []
        let layout46 = OfficeLayout.compute(viewportWidthPt: 208, viewportHeightPt: 248)
        let previewDir = repoRoot().appendingPathComponent(".test-artifacts/previews")
        try FileManager.default.createDirectory(at: previewDir, withIntermediateDirectories: true)
        let demo = WatchSummary(
            v: 2,
            sessionId: "mod-preview",
            seq: 1,
            nowMs: nowMs,
            machineName: "preview",
            agents: Array(agents12.prefix(6))
        )
        let img = try XCTUnwrap(renderer.renderFrame(summary: demo, layout: layout46, pageIndex: 0, tick: 0, mode: .v1Optimized))
        let upscaled = try XCTUnwrap(upscaleNearest(img, factor: 2))
        try savePNG(upscaled, to: previewDir.appendingPathComponent("modular_office_46mm_p0.png"))
    }

    func testOfficeLifecycleModesExpirationAndReseed() throws {
        let nowMs: Int64 = 1_800_000_000_000
        func agent(_ id: UInt64, state: AgentState = .idle, ageMs: Int64, src: String = "local-agent") -> AgentSnapshot {
            AgentSnapshot(
                id: id,
                source: src,
                cwdBasename: "a\(id)",
                activity: AgentActivity(state: state),
                stateSinceMs: nowMs - ageMs,
                createdMs: nowMs - ageMs - 1_000,
                toolCalls: 1,
                tokens: 10
            )
        }

        let active = agent(1, state: .running, ageMs: 2 * 60_000)
        let reqPinned = agent(2, state: .requiresAction, ageMs: 2 * 3_600_000)
        let resting = agent(3, state: .idle, ageMs: 45 * 60_000)
        let expired = agent(4, state: .idle, ageMs: 30 * 3_600_000)

        // (1) Default Mode 2 (loungeEnabled, 30m, 24h, treatRequiresActionAsUpdated = true)
        var records: [String: AgentLifecycleEntry] = [:]
        let defaultCfg = OfficeLifecycleConfig()
        let r1 = OfficeLifecycleEngine.evaluate(
            agents: [active, reqPinned, resting, expired],
            nowMs: nowMs,
            config: defaultCfg,
            records: &records
        )
        XCTAssertEqual(Set(r1.activeAgents.map { $0.id }), Set([1, 2]))
        XCTAssertEqual(r1.loungeAgents.map { $0.id }, [3])
        XCTAssertEqual(records["4"]?.generation, 1)
        XCTAssertEqual(records["4"]?.retiredStateMs, expired.stateSinceMs)

        // Repeatedly receiving the exact same expired snapshot keeps it deleted & does NOT keep bumping generation.
        let r1Repeat = OfficeLifecycleEngine.evaluate(
            agents: [expired],
            nowMs: nowMs + 60_000,
            config: defaultCfg,
            records: &records
        )
        XCTAssertTrue(r1Repeat.activeAgents.isEmpty)
        XCTAssertEqual(records["4"]?.generation, 1)

        // Resting agent wakes BEFORE 24h -> returns to desk with original seed (no override!).
        let restingAwake = agent(3, state: .running, ageMs: -1_000)
        let rWakeEarly = OfficeLifecycleEngine.evaluate(
            agents: [restingAwake],
            nowMs: nowMs + 10_000,
            config: defaultCfg,
            records: &records
        )
        XCTAssertEqual(rWakeEarly.activeAgents.map { $0.id }, [3])
        XCTAssertNil(rWakeEarly.seedOverrides[3])

        // Expired agent wakes AFTER deletion (newer stateSinceMs) -> returns with bumped generation & NEW seed!
        let expiredReborn = agent(4, state: .running, ageMs: -2_000)
        let rReborn = OfficeLifecycleEngine.evaluate(
            agents: [expiredReborn],
            nowMs: nowMs + 20_000,
            config: defaultCfg,
            records: &records
        )
        XCTAssertEqual(rReborn.activeAgents.map { $0.id }, [4])
        XCTAssertNotNil(rReborn.seedOverrides[4])
        XCTAssertNotEqual(rReborn.seedOverrides[4], 4)

        // (2) treatRequiresActionAsUpdated == false => 2h old requiresAction moves to lounge.
        var recordsUnpinned: [String: AgentLifecycleEntry] = [:]
        let unpinnedCfg = OfficeLifecycleConfig(treatRequiresActionAsUpdated: false)
        let rUnpinned = OfficeLifecycleEngine.evaluate(
            agents: [reqPinned],
            nowMs: nowMs,
            config: unpinnedCfg,
            records: &recordsUnpinned
        )
        XCTAssertTrue(rUnpinned.activeAgents.isEmpty)
        XCTAssertEqual(rUnpinned.loungeAgents.map { $0.id }, [2])

        // (3) Mode 1 (workOnly): idle >= 30m skips lounge, retires immediately, bumps generation.
        var recordsWorkOnly: [String: AgentLifecycleEntry] = [:]
        let workOnlyCfg = OfficeLifecycleConfig(mode: .workOnly, idleToLoungeMinutes: 30, loungeExpireHours: 24, treatRequiresActionAsUpdated: true)
        let rWork = OfficeLifecycleEngine.evaluate(
            agents: [active, reqPinned, resting],
            nowMs: nowMs,
            config: workOnlyCfg,
            records: &recordsWorkOnly
        )
        XCTAssertEqual(Set(rWork.activeAgents.map { $0.id }), Set([1, 2]))
        XCTAssertTrue(rWork.loungeAgents.isEmpty)
        XCTAssertEqual(recordsWorkOnly["3"]?.generation, 1)

        // (4) loungeExpireHours = 48 keeps cached resting agent visible even if server stops sending it at 24h.
        var records48: [String: AgentLifecycleEntry] = [:]
        let cfg48 = OfficeLifecycleConfig(mode: .loungeEnabled, idleToLoungeMinutes: 30, loungeExpireHours: 48)
        let rSeed = OfficeLifecycleEngine.evaluate(agents: [resting], nowMs: nowMs, config: cfg48, records: &records48)
        XCTAssertEqual(rSeed.loungeAgents.map { $0.id }, [3])
        let rLaterCached = OfficeLifecycleEngine.evaluate(agents: [], nowMs: nowMs + 30 * 3_600_000, config: cfg48, records: &records48)
        XCTAssertEqual(rLaterCached.loungeAgents.map { $0.id }, [3])
        let rExpired48 = OfficeLifecycleEngine.evaluate(agents: [], nowMs: nowMs + 49 * 3_600_000, config: cfg48, records: &records48)
        XCTAssertTrue(rExpired48.loungeAgents.isEmpty)
        XCTAssertEqual(records48["3"]?.generation, 1)

        // (5) persistChanges == false (Demo) never mutates records.
        var demoRecords: [String: AgentLifecycleEntry] = [:]
        _ = OfficeLifecycleEngine.evaluate(agents: [expired], nowMs: nowMs, config: defaultCfg, records: &demoRecords, persistChanges: false)
        XCTAssertTrue(demoRecords.isEmpty)

        // (6) Seed override changes generated modular character recipe deterministically.
        let modURL = repoRoot().appendingPathComponent("Assets/ChibiSprites/modular_parts.json")
        let modPack = try XCTUnwrap(ModularPartPack.load(from: modURL))
        let rebornOverride = try XCTUnwrap(rReborn.seedOverrides[4])
        let aBefore = ChibiCharacterPack.assignAvatars(for: [expiredReborn], baseCharacters: [], dlcCharacters: [], modularPack: modPack)
        let aAfter = ChibiCharacterPack.assignAvatars(for: [expiredReborn], baseCharacters: [], dlcCharacters: [], modularPack: modPack, seedOverrides: [4: rebornOverride])
        if case .modular(let rb) = aBefore[0], case .modular(let ra) = aAfter[0] {
            XCTAssertNotEqual(rb, ra, "Retired-then-reborn agent must receive a fresh modular appearance")
        } else {
            XCTFail("Expected modular recipes for before/after reseed comparison")
        }

        // (7) RV R1 #1: long-running `.running` agent (>30m unchanged stateSinceMs) stays active in BOTH modes.
        let longRunning = agent(10, state: .running, ageMs: 45 * 60_000)
        var recLongLounge: [String: AgentLifecycleEntry] = [:]
        var recLongWork: [String: AgentLifecycleEntry] = [:]
        let rl1 = OfficeLifecycleEngine.evaluate(agents: [longRunning], nowMs: nowMs, config: defaultCfg, records: &recLongLounge)
        let rl2 = OfficeLifecycleEngine.evaluate(agents: [longRunning], nowMs: nowMs, config: workOnlyCfg, records: &recLongWork)
        XCTAssertEqual(rl1.activeAgents.map { $0.id }, [10])
        XCTAssertTrue(rl1.loungeAgents.isEmpty)
        XCTAssertEqual(rl2.activeAgents.map { $0.id }, [10])
        XCTAssertTrue(rl2.loungeAgents.isEmpty)

        // (8) RV R1 #2: nextDeadlineMs points to exact transition time for idle agents.
        let idleTenMin = agent(11, state: .idle, ageMs: 10 * 60_000)
        var recDeadline: [String: AgentLifecycleEntry] = [:]
        let rDeadline = OfficeLifecycleEngine.evaluate(agents: [idleTenMin], nowMs: nowMs, config: defaultCfg, records: &recDeadline)
        XCTAssertEqual(rDeadline.nextDeadlineMs, idleTenMin.stateSinceMs + 30 * 60_000)

        // (9) RV R1 #3: resting -> Watch sleeps 25h -> wakes already `.running` => MUST bump generation & reseed!
        var recSleepJump: [String: AgentLifecycleEntry] = [:]
        let rested = OfficeLifecycleEngine.evaluate(agents: [resting], nowMs: nowMs, config: defaultCfg, records: &recSleepJump)
        XCTAssertEqual(rested.loungeAgents.map { $0.id }, [3])
        let wokenAfter25h = AgentSnapshot(
            id: 3,
            source: "local-agent",
            cwdBasename: "a3",
            activity: AgentActivity(state: .running),
            stateSinceMs: nowMs + 25 * 3_600_000,
            createdMs: resting.createdMs,
            toolCalls: 2,
            tokens: 20
        )
        let rJump = OfficeLifecycleEngine.evaluate(
            agents: [wokenAfter25h],
            nowMs: nowMs + 25 * 3_600_000 + 5_000,
            config: defaultCfg,
            records: &recSleepJump
        )
        XCTAssertEqual(rJump.activeAgents.map { $0.id }, [3])
        XCTAssertEqual(recSleepJump["3"]?.generation, 1)
        XCTAssertNotNil(rJump.seedOverrides[3])

        // (10) RV R1 #4: >80 retired records eviction must preserve active reborn agent's bumped generation!
        var recCrowded: [String: AgentLifecycleEntry] = [:]
        for idx in 100..<190 {
            recCrowded[String(idx)] = AgentLifecycleEntry(
                generation: 1,
                retiredStateMs: nowMs - 1_000,
                lastActiveSeenMs: nowMs - 1_000
            )
        }
        recCrowded["4"] = AgentLifecycleEntry(generation: 3, retiredStateMs: nowMs - 40 * 3_600_000)
        let rebornFour = agent(4, state: .running, ageMs: 1_000)
        let rCrowded1 = OfficeLifecycleEngine.evaluate(agents: [rebornFour], nowMs: nowMs, config: defaultCfg, records: &recCrowded)
        XCTAssertEqual(recCrowded.count, OfficeLifecycleEngine.maxCachedRecords)
        XCTAssertEqual(recCrowded["4"]?.generation, 3)
        XCTAssertEqual(rCrowded1.seedOverrides[4], OfficeLifecycleEngine.effectiveSeed(for: 4, generation: 3))
        let rCrowded2 = OfficeLifecycleEngine.evaluate(agents: [rebornFour], nowMs: nowMs + 10_000, config: defaultCfg, records: &recCrowded)
        XCTAssertEqual(rCrowded2.seedOverrides[4], OfficeLifecycleEngine.effectiveSeed(for: 4, generation: 3))

        // (11) RV R2 #1: idle at 10m -> Watch sleeps 25h -> wakes running => BOTH modes bump generation!
        var recDeskJumpLounge: [String: AgentLifecycleEntry] = [:]
        var recDeskJumpWork: [String: AgentLifecycleEntry] = [:]
        _ = OfficeLifecycleEngine.evaluate(agents: [idleTenMin], nowMs: nowMs, config: defaultCfg, records: &recDeskJumpLounge)
        _ = OfficeLifecycleEngine.evaluate(agents: [idleTenMin], nowMs: nowMs, config: workOnlyCfg, records: &recDeskJumpWork)
        let deskJumpAwake = AgentSnapshot(
            id: 11, source: "local-agent", cwdBasename: "a11", activity: AgentActivity(state: .running),
            stateSinceMs: nowMs + 25 * 3_600_000, createdMs: idleTenMin.createdMs, toolCalls: 2, tokens: 20
        )
        let rDeskLounge = OfficeLifecycleEngine.evaluate(agents: [deskJumpAwake], nowMs: nowMs + 25 * 3_600_000 + 1_000, config: defaultCfg, records: &recDeskJumpLounge)
        let rDeskWork = OfficeLifecycleEngine.evaluate(agents: [deskJumpAwake], nowMs: nowMs + 25 * 3_600_000 + 1_000, config: workOnlyCfg, records: &recDeskJumpWork)
        XCTAssertEqual(recDeskJumpLounge["11"]?.generation, 1)
        XCTAssertNotNil(rDeskLounge.seedOverrides[11])
        XCTAssertEqual(recDeskJumpWork["11"]?.generation, 1)
        XCTAssertNotNil(rDeskWork.seedOverrides[11])

        // (12) RV R2 #2: incoming roster containing 80 newer retired agents must NOT evict a live reborn agent!
        var recMixedEvict: [String: AgentLifecycleEntry] = ["4": AgentLifecycleEntry(generation: 3, retiredStateMs: nowMs - 40 * 3_600_000)]
        let retiredIncoming = (200..<285).map { idx in agent(UInt64(idx), state: .idle, ageMs: 31 * 3_600_000) }
        let mixed1 = OfficeLifecycleEngine.evaluate(agents: [rebornFour] + retiredIncoming, nowMs: nowMs, config: defaultCfg, records: &recMixedEvict)
        XCTAssertEqual(recMixedEvict.count, OfficeLifecycleEngine.maxCachedRecords)
        XCTAssertEqual(recMixedEvict["4"]?.generation, 3)
        XCTAssertEqual(mixed1.seedOverrides[4], OfficeLifecycleEngine.effectiveSeed(for: 4, generation: 3))
        let mixed2 = OfficeLifecycleEngine.evaluate(agents: [rebornFour] + retiredIncoming, nowMs: nowMs + 5_000, config: defaultCfg, records: &recMixedEvict)
        XCTAssertEqual(mixed2.seedOverrides[4], OfficeLifecycleEngine.effectiveSeed(for: 4, generation: 3))

        // (13) RV R2 #3: toggling `treatRequiresActionAsUpdated` back ON restores an expired alert immediately.
        var recToggle: [String: AgentLifecycleEntry] = [:]
        let retiredAlert = OfficeLifecycleEngine.evaluate(
            agents: [reqPinned], nowMs: nowMs,
            config: OfficeLifecycleConfig(mode: .workOnly, idleToLoungeMinutes: 30, treatRequiresActionAsUpdated: false),
            records: &recToggle
        )
        XCTAssertTrue(retiredAlert.activeAgents.isEmpty)
        let restoredAlert = OfficeLifecycleEngine.evaluate(
            agents: [reqPinned], nowMs: nowMs + 1_000,
            config: OfficeLifecycleConfig(mode: .workOnly, idleToLoungeMinutes: 30, treatRequiresActionAsUpdated: true),
            records: &recToggle
        )
        XCTAssertEqual(restoredAlert.activeAgents.map { $0.id }, [2])

        // (14) RV R3 #1: idle 10m -> sleep 25h -> wakes `.requiresAction` (exemption ON) => BOTH modes reseed!
        var recReqJumpL: [String: AgentLifecycleEntry] = [:]
        var recReqJumpW: [String: AgentLifecycleEntry] = [:]
        _ = OfficeLifecycleEngine.evaluate(agents: [idleTenMin], nowMs: nowMs, config: defaultCfg, records: &recReqJumpL)
        _ = OfficeLifecycleEngine.evaluate(agents: [idleTenMin], nowMs: nowMs, config: workOnlyCfg, records: &recReqJumpW)
        let reqAfterSleep = AgentSnapshot(
            id: 11, source: "local-agent", cwdBasename: "a11", activity: AgentActivity(state: .requiresAction),
            stateSinceMs: nowMs + 25 * 3_600_000, createdMs: idleTenMin.createdMs, toolCalls: 2, tokens: 20
        )
        let rReqL = OfficeLifecycleEngine.evaluate(agents: [reqAfterSleep], nowMs: nowMs + 25 * 3_600_000 + 1_000, config: defaultCfg, records: &recReqJumpL)
        let rReqW = OfficeLifecycleEngine.evaluate(agents: [reqAfterSleep], nowMs: nowMs + 25 * 3_600_000 + 1_000, config: workOnlyCfg, records: &recReqJumpW)
        XCTAssertEqual(recReqJumpL["11"]?.generation, 1)
        XCTAssertNotNil(rReqL.seedOverrides[11])
        XCTAssertEqual(recReqJumpW["11"]?.generation, 1)
        XCTAssertNotNil(rReqW.seedOverrides[11])

        // (15) RV R3 #2: idle=120m > expire=1h stays consistent across repeated evaluations.
        var recShortExp: [String: AgentLifecycleEntry] = [:]
        let shortExpCfg = OfficeLifecycleConfig(mode: .loungeEnabled, idleToLoungeMinutes: 120, loungeExpireHours: 1)
        let idle90m = agent(12, state: .idle, ageMs: 90 * 60_000)
        let rs1 = OfficeLifecycleEngine.evaluate(agents: [idle90m], nowMs: nowMs, config: shortExpCfg, records: &recShortExp)
        let rs2 = OfficeLifecycleEngine.evaluate(agents: [idle90m], nowMs: nowMs + 1_000, config: shortExpCfg, records: &recShortExp)
        XCTAssertEqual(rs1.activeAgents.map { $0.id }, [12])
        XCTAssertEqual(rs2.activeAgents.map { $0.id }, [12])
        XCTAssertNil(recShortExp["12"]?.retiredStateMs)

        // (16) RV R3 #3: cached resting alert promoted back to active when exemption turns ON even with empty incoming roster.
        var recCachedAlert: [String: AgentLifecycleEntry] = [:]
        _ = OfficeLifecycleEngine.evaluate(agents: [reqPinned], nowMs: nowMs, config: unpinnedCfg, records: &recCachedAlert)
        let promoted1 = OfficeLifecycleEngine.evaluate(agents: [], nowMs: nowMs + 1_000, config: defaultCfg, records: &recCachedAlert)
        let promoted2 = OfficeLifecycleEngine.evaluate(agents: [], nowMs: nowMs + 2_000, config: defaultCfg, records: &recCachedAlert)
        XCTAssertEqual(promoted1.activeAgents.map { $0.id }, [2])
        XCTAssertEqual(promoted2.activeAgents.map { $0.id }, [2])

        // (17) RV R3 #4: verify eviction retains active running agent even when its stateSinceMs is OLDER than incoming retired agents.
        var recOlderLive: [String: AgentLifecycleEntry] = ["5": AgentLifecycleEntry(generation: 2, retiredStateMs: nowMs - 60 * 3_600_000)]
        let oldRunning = agent(5, state: .running, ageMs: 40 * 3_600_000)
        let newerRetired = (300..<385).map { idx in agent(UInt64(idx), state: .idle, ageMs: 25 * 3_600_000) }
        _ = OfficeLifecycleEngine.evaluate(agents: [oldRunning] + newerRetired, nowMs: nowMs, config: defaultCfg, records: &recOlderLive)
        XCTAssertEqual(recOlderLive.count, OfficeLifecycleEngine.maxCachedRecords)
        XCTAssertEqual(recOlderLive["5"]?.generation, 2)
        XCTAssertEqual(recOlderLive["5"]?.lastActiveSeenMs, nowMs)
    }

    func testWatchIdentityGuardIgnoresTransientUninstallAndPreservesRealRetire() {
        var guardState = WatchIdentityGuard()
        var gate = RelayWatchSessionGate()

        // Not activated never retires; initial unpaired state never falsely retires.
        XCTAssertEqual(
            guardState.evaluate(isActivated: false, isPaired: false, isWatchAppInstalled: false, watchDirectoryPath: ""),
            .ignore
        )
        XCTAssertEqual(
            guardState.evaluate(isActivated: true, isPaired: false, isWatchAppInstalled: false, watchDirectoryPath: ""),
            .ok
        )

        // Confirm paired + installed on dirA and open Watch session.
        XCTAssertEqual(
            guardState.evaluate(isActivated: true, isPaired: true, isWatchAppInstalled: true, watchDirectoryPath: "/var/watch/A"),
            .ok
        )
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "38B238F5", reqId: 1), .accept(supersedePrevious: false))

        // Regression for 00:24:53.600: transient/stuck inst=0 while paired MUST NOT retire active Watch session.
        XCTAssertEqual(
            guardState.evaluate(isActivated: true, isPaired: true, isWatchAppInstalled: false, watchDirectoryPath: ""),
            .pendingUninstall
        )
        XCTAssertTrue(guardState.pendingUninstallVerification)
        XCTAssertEqual(guardState.lastConfirmedDirPath, "/var/watch/A")
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "38B238F5", reqId: 2), .accept(supersedePrevious: true))

        // Valid Watch RPC clears pending suspicion without dropping directory identity.
        guardState.confirmWatchAlive()
        XCTAssertFalse(guardState.pendingUninstallVerification)
        XCTAssertEqual(
            guardState.evaluate(isActivated: true, isPaired: true, isWatchAppInstalled: true, watchDirectoryPath: ""),
            .ok
        )
        XCTAssertEqual(
            guardState.evaluate(isActivated: true, isPaired: true, isWatchAppInstalled: true, watchDirectoryPath: "/var/watch/A"),
            .ok
        )

        // Real reinstall changes watchDirectoryURL.path -> retire old session.
        XCTAssertEqual(
            guardState.evaluate(isActivated: true, isPaired: true, isWatchAppInstalled: true, watchDirectoryPath: "/var/watch/B"),
            .retire(reason: "identity_changed")
        )
        gate.retireCurrentSession()
        XCTAssertEqual(gate.evaluateRefresh(sessionId: "38B238F5", reqId: 3), .ignore)

        // Real unpair after confirmed paired -> retire once, then ok.
        XCTAssertEqual(
            guardState.evaluate(isActivated: true, isPaired: false, isWatchAppInstalled: false, watchDirectoryPath: ""),
            .retire(reason: "unpaired")
        )
        XCTAssertEqual(
            guardState.evaluate(isActivated: true, isPaired: false, isWatchAppInstalled: false, watchDirectoryPath: ""),
            .ok
        )

        // Presentation phase raw values and wake activation rules (including demo reactivation & debug override).
        XCTAssertEqual(
            [WatchPresentationPhase.resting, .waking, .ready, .cached].map(\.rawValue),
            ["resting", "waking", "ready", "cached"]
        )
        XCTAssertEqual(
            WatchPresentationPhase.onSceneActivated(isLuminanceReduced: false, isDemo: true, hasDebugPhaseOverride: false, current: .resting),
            .ready
        )
        XCTAssertEqual(
            WatchPresentationPhase.onSceneActivated(isLuminanceReduced: false, isDemo: false, hasDebugPhaseOverride: false, current: .resting),
            .waking
        )
        XCTAssertEqual(
            WatchPresentationPhase.onSceneActivated(isLuminanceReduced: true, isDemo: true, hasDebugPhaseOverride: false, current: .ready),
            .resting
        )
        XCTAssertEqual(
            WatchPresentationPhase.onSceneActivated(isLuminanceReduced: false, isDemo: true, hasDebugPhaseOverride: true, current: .cached),
            .cached
        )

        // Bounded 7006 retry budget: opportunistic flushes consume budget and never reset it to infinite retries.
        var retryBudget = WatchContextRetryBudget(delaysSeconds: [3, 8])
        XCTAssertEqual(retryBudget.recordFailureAndNextDelay(), 3)
        XCTAssertFalse(retryBudget.consumeFlush(forceRecovery: false, elapsedSinceLastAttemptSec: 2))
        XCTAssertTrue(retryBudget.consumeFlush(forceRecovery: false, elapsedSinceLastAttemptSec: 12))
        XCTAssertNil(retryBudget.recordFailureAndNextDelay())
        XCTAssertFalse(retryBudget.consumeFlush(forceRecovery: false, elapsedSinceLastAttemptSec: 60))
        // Real install-recovery resets the budget once; clear() discards pending context on Watch switch.
        XCTAssertTrue(retryBudget.consumeFlush(forceRecovery: true, elapsedSinceLastAttemptSec: 1))
        retryBudget.clear()
        XCTAssertFalse(retryBudget.hasPending)
        XCTAssertEqual(retryBudget.attemptsUsed, 0)

        // Removed Turbo mode migrates cleanly to Balanced; 18 unique wake phrases cycle without empty strings.
        XCTAssertEqual(WatchSyncMode.allCases, [.eco, .balanced])
        XCTAssertEqual(WatchSyncMode.fromStoredRawValue("turbo"), .balanced)
        XCTAssertEqual(WatchSyncMode.fromStoredRawValue("eco"), .eco)
        XCTAssertEqual(WatchSyncMode.fromStoredRawValue(nil), .balanced)
        XCTAssertEqual(WatchPresentationPhase.wakePhrases.count, 18)
        XCTAssertEqual(Set(WatchPresentationPhase.wakePhrases).count, 18)
        XCTAssertEqual(WatchPresentationPhase.wakePhrase(at: 0), "开灯中…")
        XCTAssertEqual(WatchPresentationPhase.wakePhrase(at: 18), "开灯中…")
    }

    func testHapticAmbientWidgetAndPinning() throws {
        // 1. HapticEventPlanner: real transition fires, respects cooldown, ignores demo & disabled
        let planner = HapticEventPlanner(cooldownMs: 1_500)
        let nowMs: Int64 = 10_000
        let runA = AgentSnapshot(id: 1, source: "codex", activity: AgentActivity(state: .running), stateSinceMs: nowMs, createdMs: nowMs, toolCalls: 1, tokens: 10)
        let waitA = AgentSnapshot(id: 1, source: "codex", activity: AgentActivity(state: .requiresAction), stateSinceMs: nowMs, createdMs: nowMs, toolCalls: 1, tokens: 10)
        let idleA = AgentSnapshot(id: 1, source: "codex", activity: AgentActivity(state: .idle), stateSinceMs: nowMs, createdMs: nowMs, toolCalls: 1, tokens: 10)
        let sRun = WatchSummary(v: 2, sessionId: "s", seq: 1, nowMs: nowMs, machineName: "m", agents: [runA], isDemo: false)
        let sWait = WatchSummary(v: 2, sessionId: "s", seq: 2, nowMs: nowMs, machineName: "m", agents: [waitA], isDemo: false)
        let sIdle = WatchSummary(v: 2, sessionId: "s", seq: 3, nowMs: nowMs, machineName: "m", agents: [idleA], isDemo: false)
        let sDemo = WatchSummary(v: 2, sessionId: "s", seq: 4, nowMs: nowMs, machineName: "m", agents: [waitA], isDemo: true)
        XCTAssertEqual(planner.evaluateTransition(previous: sRun, next: sWait, nowMs: nowMs, enabled: true, lastFiredMs: nil), .actionNeeded)
        XCTAssertNil(planner.evaluateTransition(previous: sRun, next: sWait, nowMs: nowMs + 500, enabled: true, lastFiredMs: nowMs))
        XCTAssertEqual(planner.evaluateTransition(previous: sRun, next: sIdle, nowMs: nowMs + 2_000, enabled: true, lastFiredMs: nowMs), .completed)
        let sEmpty = WatchSummary(v: 2, sessionId: "s", seq: 3, nowMs: nowMs, machineName: "m", agents: [], isDemo: false)
        let sOtherSessionIdle = WatchSummary(v: 2, sessionId: "s2", seq: 1, nowMs: nowMs, machineName: "m", agents: [idleA], isDemo: false)
        let sOtherSessionWait = WatchSummary(v: 2, sessionId: "s2", seq: 1, nowMs: nowMs, machineName: "m", agents: [waitA], isDemo: false)
        XCTAssertNil(planner.evaluateTransition(previous: sRun, next: sEmpty, nowMs: nowMs + 2_000, enabled: true, lastFiredMs: nil))
        XCTAssertNil(planner.evaluateTransition(previous: sRun, next: sOtherSessionIdle, nowMs: nowMs + 2_000, enabled: true, lastFiredMs: nil))
        XCTAssertNil(planner.evaluateTransition(previous: sIdle, next: sOtherSessionWait, nowMs: nowMs + 2_000, enabled: true, lastFiredMs: nil))
        XCTAssertNil(planner.evaluateTransition(previous: sRun, next: sWait, nowMs: nowMs, enabled: false, lastFiredMs: nil))
        XCTAssertNil(planner.evaluateTransition(previous: sRun, next: sDemo, nowMs: nowMs, enabled: true, lastFiredMs: nil))

        // 2. AmbientTimePhase.resolve across 4 day periods
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        func makeDate(hour: Int) -> Date {
            cal.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: hour, minute: 0))!
        }
        XCTAssertEqual(AmbientTimePhase.resolve(mode: .auto, date: makeDate(hour: 7), calendar: cal), .morning)
        XCTAssertEqual(AmbientTimePhase.resolve(mode: .auto, date: makeDate(hour: 12), calendar: cal), .day)
        XCTAssertEqual(AmbientTimePhase.resolve(mode: .auto, date: makeDate(hour: 18), calendar: cal), .dusk)
        XCTAssertEqual(AmbientTimePhase.resolve(mode: .auto, date: makeDate(hour: 23), calendar: cal), .night)
        XCTAssertEqual(AmbientTimePhase.resolve(mode: .day, date: makeDate(hour: 23), calendar: cal), .day)

        // 3. WidgetSnapshotStore gracefully falls back without App Group entitlement
        XCTAssertFalse(WidgetSnapshotStore.save(WidgetSnapshot.from(summary: sWait), groupID: nil))
        XCTAssertTrue(WidgetSnapshotStore.load(groupID: nil).isPlaceholder)
        XCTAssertEqual(WidgetSnapshot.from(summary: sWait).requiresActionCount, 1)

        // 4. Interaction tracker: tap -> expire -> next mood cycles -> second tap while active opens detail
        var tracker = OfficeInteractionTracker()
        XCTAssertFalse(tracker.handleTap(agentId: 42, seed: 0))
        XCTAssertEqual(tracker.activeMoods[42], .happy)
        tracker.expireActive(agentId: 42)
        XCTAssertNil(tracker.activeMoods[42])
        XCTAssertFalse(tracker.handleTap(agentId: 42, seed: 0))
        XCTAssertEqual(tracker.activeMoods[42], .shy)
        XCTAssertTrue(tracker.handleTap(agentId: 42, seed: 0))
        XCTAssertNil(tracker.activeMoods[42])
        XCTAssertFalse(tracker.handleTap(agentId: 42, seed: 0))
        XCTAssertEqual(tracker.activeMoods[42], .sleepy)

        // 5. ChibiCharacterPack.packGroup + pinnedDLCId pins Desk 0 ahead of auto-matching
        let chibiPack = try ChibiCharacterPack.load(
            baseURL: repoRoot().appendingPathComponent("Assets/ChibiSprites/characters.json"),
            dlcURLs: [repoRoot().appendingPathComponent("Assets/ChibiDLC/ai_girls_showcase.json")]
        )
        XCTAssertFalse(chibiPack.dlcCharacters.isEmpty)
        XCTAssertTrue(chibiPack.dlcCharacters.allSatisfy { $0.packGroup != nil })
        let targetPin = try XCTUnwrap(chibiPack.dlcCharacters.last?.id)
        let assigned = ChibiCharacterPack.assignAvatars(
            for: [runA, idleA],
            baseCharacters: chibiPack.baseCharacters,
            dlcCharacters: chibiPack.dlcCharacters,
            enabledDLCIds: [],
            allowDLCForUnmatched: false,
            pinnedDLCId: targetPin
        )
        if case .dlc(let ch)? = assigned.first {
            XCTAssertEqual(ch.id, targetPin)
        } else {
            XCTFail("Expected Desk 0 to be pinned to \(targetPin)")
        }
    }

    private func upscaleNearest(_ image: CGImage, factor: Int) -> CGImage? {
        let w = image.width * factor
        let h = image.height * factor
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private func savePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "WatchWatchTests", code: 1)
        }
        CGImageDestinationAddImage(dest, image, nil)
        if !CGImageDestinationFinalize(dest) {
            throw NSError(domain: "WatchWatchTests", code: 2)
        }
    }
}
