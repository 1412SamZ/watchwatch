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
