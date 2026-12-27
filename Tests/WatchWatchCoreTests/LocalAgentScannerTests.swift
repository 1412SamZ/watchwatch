import Foundation
import SQLite3
import XCTest
@testable import WatchWatchCore

final class LocalAgentScannerTests: XCTestCase {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ww-scanner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testCodexAndAntigravitySanitizedParsing() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // 1) Sanitized Codex rollout fixture containing fake secret text that MUST NOT leak.
        let codexDir = root.appendingPathComponent("codex/2026/12/25")
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        let codexFile = codexDir.appendingPathComponent("rollout-2026-12-25T10-00-00-11111111-2222-3333-4444-555555555555.jsonl")
        let codexLines = """
        {"timestamp":"2026-12-25T09:59:00Z","type":"session_meta","payload":{"cwd":"/Users/alice/secret-parent/watchwatch","id":"11111111-2222-3333-4444-555555555555"}}
        {"timestamp":"2026-12-25T10:00:00Z","type":"event_msg","payload":{"type":"task_started"}}
        {"timestamp":"2026-12-25T10:00:05Z","type":"response_item","payload":{"type":"custom_tool_call","name":"exec_command","input":"echo TOP_SECRET_PROMPT_VALUE"}}
        {"timestamp":"2026-12-25T10:00:06Z","type":"token_usage_record","payload":{"thread_token_usage":{"total_tokens":14200}}}
        """
        try codexLines.write(to: codexFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-10)], ofItemAtPath: codexFile.path)

        // 2) Sanitized Antigravity transcript fixture ending on ask_question -> requiresAction.
        let agDir = root.appendingPathComponent("ag/conv-abcd-1234/.system_generated/logs")
        try FileManager.default.createDirectory(at: agDir, withIntermediateDirectories: true)
        let agFile = agDir.appendingPathComponent("transcript.jsonl")
        let agLines = """
        {"type":"USER_INPUT","created_at":"2026-12-25T10:00:00Z","content":"SUPER_SECRET_USER_TEXT"}
        {"type":"PLANNER_RESPONSE","created_at":"2026-12-25T10:00:04Z","input_tokens":1500,"output_tokens":300,"thinking":"SECRET_THOUGHT","tool_calls":[{"name":"ask_question","args":{"question":"SECRET_Q"}}]}
        """
        try agLines.write(to: agFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-5)], ofItemAtPath: agFile.path)

        // Optional SQLite summary fixture proving AG title/workspace/parent populate safely without leaking preview.
        let dbURL = root.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        let createSQL = "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT, preview TEXT, agent_name TEXT, parent_conversation_id TEXT, workspace_uris TEXT, last_modified_time TEXT);"
        XCTAssertEqual(sqlite3_exec(db, createSQL, nil, nil, nil), SQLITE_OK)
        let insertSQL = """
        INSERT INTO conversation_summaries VALUES ('conv-abcd-1234', 'WatchOS 像素监控', 'SUPER_SECRET_PREVIEW', '', 'parent-xyz', '["file:///Users/alice/secret-parent/watchwatch"]', '2026-12-25T10:00:05Z');
        """
        XCTAssertEqual(sqlite3_exec(db, insertSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let scanner = LocalAgentScanner(options: .init(
            codexSessionsDir: root.appendingPathComponent("codex"),
            antigravityBrainDir: root.appendingPathComponent("ag"),
            antigravitySummariesDB: dbURL,
            claudeProjectsDir: root.appendingPathComponent("claude-missing"),
            lookbackSeconds: 3600,
            activeThresholdSeconds: 120,
            maxSessions: 10
        ))

        let agents = scanner.scan(now: now)
        guard agents.count == 2 else {
            XCTFail("Expected 2 agents, got \(agents.count): \(agents.map(\.source))")
            return
        }

        // Priority sort: Antigravity requiresAction comes before Codex running.
        XCTAssertEqual(agents[0].source, "antigravity")
        XCTAssertEqual(agents[0].activity.state, .requiresAction)
        XCTAssertEqual(agents[0].label, "WatchOS 像素监控")
        XCTAssertEqual(agents[0].cwdBasename, "watchwatch")
        XCTAssertNotNil(agents[0].parent)
        XCTAssertEqual(agents[0].tokens, 1800)
        XCTAssertEqual(agents[0].toolCalls, 1)

        XCTAssertEqual(agents[1].source, "codex")
        XCTAssertEqual(agents[1].cwdBasename, "watchwatch")
        XCTAssertEqual(agents[1].label, "watchwatch")
        XCTAssertEqual(agents[1].activity.state, .running)
        XCTAssertEqual(agents[1].activity.tool?.kind, .bash)
        XCTAssertEqual(agents[1].tokens, 14200)

        // Strict privacy assertion: zero prompt text, preview, thinking, or full path leaked.
        let encoded = String(data: try JSONEncoder().encode(agents), encoding: .utf8) ?? ""
        for forbidden in ["TOP_SECRET_PROMPT_VALUE", "SUPER_SECRET_USER_TEXT", "SUPER_SECRET_PREVIEW", "SECRET_THOUGHT", "SECRET_Q", "secret-parent", "/Users/alice"] {
            XCTAssertFalse(encoded.contains(forbidden), "Leaked private field: \(forbidden)")
        }
    }

    func testRunningSessionDecaysToIdleAfterThreshold() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let agDir = root.appendingPathComponent("ag/conv-old/.system_generated/logs")
        try FileManager.default.createDirectory(at: agDir, withIntermediateDirectories: true)
        let agFile = agDir.appendingPathComponent("transcript.jsonl")
        let line = """
        {"type":"PLANNER_RESPONSE","created_at":"2026-12-25T09:00:00Z","input_tokens":500,"output_tokens":50,"tool_calls":[{"name":"run_command","args":{}}]}
        """
        try line.write(to: agFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: agFile.path)

        let scanner = LocalAgentScanner(options: .init(
            codexSessionsDir: nil,
            antigravityBrainDir: root.appendingPathComponent("ag"),
            claudeProjectsDir: nil,
            lookbackSeconds: 3600,
            activeThresholdSeconds: 120,
            maxSessions: 10
        ))
        let agents = scanner.scan(now: now)
        XCTAssertEqual(agents.first?.activity.state, .idle)
    }

    func testLargeTranscriptScanStaysFast() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let agDir = root.appendingPathComponent("ag/conv-big/.system_generated/logs")
        try FileManager.default.createDirectory(at: agDir, withIntermediateDirectories: true)
        let agFile = agDir.appendingPathComponent("transcript.jsonl")
        let row = "{\"type\":\"PLANNER_RESPONSE\",\"created_at\":\"2026-12-25T10:00:04.123Z\",\"input_tokens\":10,\"output_tokens\":5,\"tool_calls\":[{\"name\":\"read_file\",\"args\":{}}]}\n"
        try String(repeating: row, count: 500).write(to: agFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-5)], ofItemAtPath: agFile.path)

        let scanner = LocalAgentScanner(options: .init(
            codexSessionsDir: nil,
            antigravityBrainDir: root.appendingPathComponent("ag"),
            antigravitySummariesDB: nil,
            claudeProjectsDir: nil,
            lookbackSeconds: 3600,
            activeThresholdSeconds: 120,
            maxSessions: 10
        ))
        let start = Date()
        let agents = scanner.scan(now: now)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(agents.count, 1)
        XCTAssertEqual(agents.first?.toolCalls, 500)
        XCTAssertLessThan(elapsed, 0.5, "Scanner took \(elapsed)s for 500 lines — ISO8601DateFormatter regression?")
    }

    func testSanitizeLabelTrimsAtWordBoundary() {
        XCTAssertEqual(
            LocalAgentScanner.sanitizeLabel("GitHub Repository Skill Integration"),
            "GitHub Repository Skill"
        )
        XCTAssertNil(LocalAgentScanner.sanitizeLabel("/Users/alice/secret/project"))
    }

    func testActiveWALReadSeesFreshRowAndRetainsCacheWhenMissing() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let agDir = root.appendingPathComponent("ag/conv-wal/.system_generated/logs")
        try FileManager.default.createDirectory(at: agDir, withIntermediateDirectories: true)
        let agFile = agDir.appendingPathComponent("transcript.jsonl")
        let row = "{\"type\":\"PLANNER_RESPONSE\",\"created_at\":\"2026-12-25T10:00:04Z\",\"input_tokens\":1,\"output_tokens\":1,\"tool_calls\":[{\"name\":\"read_file\",\"args\":{}}]}\n"
        try row.write(to: agFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-5)], ofItemAtPath: agFile.path)

        let dbURL = root.appendingPathComponent("conversation_summaries.db")
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &writer), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT, preview TEXT, agent_name TEXT, parent_conversation_id TEXT, workspace_uris TEXT, last_modified_time TEXT);", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, "INSERT INTO conversation_summaries VALUES ('conv-wal', '旧标题', '', '', '', '[]', '2026-12-25T10:00:00Z');", nil, nil, nil), SQLITE_OK)
        // Checkpoint baseline, then write an uncheckpointed update strictly into -wal.
        XCTAssertEqual(sqlite3_exec(writer, "PRAGMA wal_checkpoint(FULL);", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, "UPDATE conversation_summaries SET title='最新 WAL 标题', last_modified_time='2026-12-25T10:00:10Z' WHERE conversation_id='conv-wal';", nil, nil, nil), SQLITE_OK)
        defer { sqlite3_close(writer) }

        let scanner = LocalAgentScanner(options: .init(
            codexSessionsDir: nil,
            antigravityBrainDir: root.appendingPathComponent("ag"),
            antigravitySummariesDB: dbURL,
            claudeProjectsDir: nil,
            lookbackSeconds: 3600,
            activeThresholdSeconds: 120,
            maxSessions: 10
        ))
        // Without immutable=1, reader sees the fresh uncommitted-checkpoint WAL frame.
        XCTAssertEqual(scanner.scan(now: now).first?.label, "最新 WAL 标题")

        // When DB is temporarily missing/unavailable, lastGoodAGMeta keeps the prior label.
        try FileManager.default.removeItem(at: dbURL)
        XCTAssertEqual(scanner.scan(now: now).first?.label, "最新 WAL 标题")
    }

    func testMultibyteUTF8BoundarySplitDoesNotDropHeadOrTailLines() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("rollout-utf8-split.jsonl")
        let header = "{\"type\":\"session_meta\",\"timestamp\":\"2026-12-27T12:00:00Z\",\"payload\":{\"cwd\":\"/Users/alice/utf8proj\"}}\n"
        // Push the 256KB readTailLines boundary across all 3 UTF-8 alignments of '汉'.
        let tailPad = "{\"type\":\"event_msg\",\"payload\":{\"msg\":\"" + String(repeating: "汉", count: 95_000) + "\"}}\n"
        let footer = "{\"type\":\"response_item\",\"timestamp\":\"2026-12-27T12:00:01Z\",\"payload\":{\"type\":\"function_call\",\"name\":\"edit_file\"}}\n"
        // Vary head and tail padding independently across all 3x3 byte alignments of 3-byte CJK ('测' / '汉').
        for headShift in 0..<3 {
            let headPad = "{\"type\":\"event_msg\",\"payload\":{\"pad\":\"" + String(repeating: "a", count: headShift) + "\",\"msg\":\"" + String(repeating: "测", count: 6_000) + "\"}}\n"
            for tailShift in 0..<3 {
                let content = header + headPad + tailPad + footer + String(repeating: " ", count: tailShift)
                let data = Data(content.utf8)
                try data.write(to: file)
                let snap = LocalAgentScanner.parseCodexFile(
                    url: file,
                    mtime: Date(),
                    fileSize: UInt64(data.count)
                )
                XCTAssertEqual(snap?.cwdBasename, "utf8proj", "head lost at headShift=\(headShift) tailShift=\(tailShift)")
                XCTAssertEqual(snap?.toolCalls, 1, "tail lost at headShift=\(headShift) tailShift=\(tailShift)")
                XCTAssertEqual(snap?.activity.state, .running, "state lost at headShift=\(headShift) tailShift=\(tailShift)")
            }
        }
    }
}
