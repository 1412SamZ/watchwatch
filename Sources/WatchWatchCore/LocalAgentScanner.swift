import Foundation
import SQLite3

/// Privacy-safe, read-only scanner for local AI coding agent transcripts.
/// Extracts ONLY sanitized metadata (`id`, `parent`, `source`, `cwd_basename`, short `label`,
/// `state`, `tool`, timestamps, `tool_calls`, `tokens`). Never retains prompt text, messages,
/// thinking, tool arguments, full filesystem paths, or credentials.
public final class LocalAgentScanner: @unchecked Sendable {
    public struct Options: Sendable {
        public var codexSessionsDir: URL?
        public var antigravityBrainDir: URL?
        public var antigravitySummariesDB: URL?
        public var claudeProjectsDir: URL?
        public var lookbackSeconds: TimeInterval
        public var activeThresholdSeconds: TimeInterval
        public var maxSessions: Int

        public init(
            codexSessionsDir: URL? = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions"),
            antigravityBrainDir: URL? = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity/brain"),
            antigravitySummariesDB: URL? = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity/conversation_summaries.db"),
            claudeProjectsDir: URL? = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects"),
            lookbackSeconds: TimeInterval = 24 * 3600,
            activeThresholdSeconds: TimeInterval = 120,
            maxSessions: Int = 12
        ) {
            self.codexSessionsDir = codexSessionsDir
            self.antigravityBrainDir = antigravityBrainDir
            self.antigravitySummariesDB = antigravitySummariesDB
            self.claudeProjectsDir = claudeProjectsDir
            self.lookbackSeconds = lookbackSeconds
            self.activeThresholdSeconds = activeThresholdSeconds
            self.maxSessions = maxSessions
        }
    }

    private struct AGMeta {
        let title: String?
        let agentName: String?
        let parentId: UInt64?
        let cwdBasename: String?
    }

    private struct CacheEntry {
        let mtime: Date
        let size: UInt64
        let snapshot: AgentSnapshot
    }

    public let options: Options
    private var cache: [String: CacheEntry] = [:]
    private var lastGoodAGMeta: [String: AGMeta] = [:]

    public init(options: Options = Options()) {
        self.options = options
    }

    public func scan(now: Date = Date()) -> [AgentSnapshot] {
        let cutoff = now.addingTimeInterval(-options.lookbackSeconds)
        var found: [(URL, String)] = []

        if let dir = options.codexSessionsDir {
            found.append(contentsOf: discoverCodexFiles(in: dir, since: cutoff).map { ($0, "codex") })
        }
        if let dir = options.antigravityBrainDir {
            found.append(contentsOf: discoverAntigravityFiles(in: dir, since: cutoff).map { ($0, "antigravity") })
        }
        if let dir = options.claudeProjectsDir {
            found.append(contentsOf: discoverClaudeFiles(in: dir, since: cutoff).map { ($0, "claude-code") })
        }

        // Keep newest files bounded so huge history folders never stall scanning.
        let fm = FileManager.default
        let withStats: [(URL, String, Date, UInt64)] = found.compactMap { url, source in
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  mtime >= cutoff
            else { return nil }
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            return (url, source, mtime, size)
        }
        .sorted { $0.2 > $1.2 }
        .prefix(options.maxSessions)
        .map { $0 }

        let agMetaMap: [String: AGMeta]
        if let dbURL = options.antigravitySummariesDB {
            let loaded = Self.loadAntigravityMeta(dbURL: dbURL)
            if !loaded.isEmpty {
                lastGoodAGMeta = loaded
            }
            agMetaMap = lastGoodAGMeta
        } else {
            agMetaMap = [:]
        }

        var results: [AgentSnapshot] = []
        var liveKeys: Set<String> = []
        for (url, source, mtime, size) in withStats {
            let key = url.path
            liveKeys.insert(key)

            let parsed: AgentSnapshot?
            if let cached = cache[key], cached.mtime == mtime, cached.size == size {
                // Re-evaluate idle timeout dynamically even if file bytes didn't change.
                parsed = applyIdleDecay(cached.snapshot, mtime: mtime, now: now)
            } else {
                let raw: AgentSnapshot?
                switch source {
                case "codex":
                    raw = Self.parseCodexFile(url: url, mtime: mtime, fileSize: size, now: now, activeThreshold: options.activeThresholdSeconds)
                case "antigravity":
                    raw = Self.parseAntigravityFile(url: url, mtime: mtime, fileSize: size, now: now, activeThreshold: options.activeThresholdSeconds)
                default:
                    raw = Self.parseClaudeFile(url: url, mtime: mtime, fileSize: size, now: now, activeThreshold: options.activeThresholdSeconds)
                }
                if let raw {
                    cache[key] = CacheEntry(mtime: mtime, size: size, snapshot: raw)
                }
                parsed = raw
            }

            if var snap = parsed {
                if source == "antigravity" {
                    let convId = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                    if let meta = agMetaMap[convId] {
                        let resolvedLabel = meta.title ?? meta.agentName ?? meta.cwdBasename
                        snap = AgentSnapshot(
                            id: snap.id,
                            parent: meta.parentId ?? snap.parent,
                            source: snap.source,
                            cwdBasename: meta.cwdBasename ?? snap.cwdBasename,
                            label: resolvedLabel ?? snap.label,
                            activity: snap.activity,
                            stateSinceMs: snap.stateSinceMs,
                            createdMs: snap.createdMs,
                            toolCalls: snap.toolCalls,
                            tokens: snap.tokens
                        )
                    }
                }
                results.append(snap)
            }
        }

        // Drop evicted files from cache.
        cache = cache.filter { liveKeys.contains($0.key) }

        return results.sorted { a, b in
            if a.activity.state.priorityRank != b.activity.state.priorityRank {
                return a.activity.state.priorityRank < b.activity.state.priorityRank
            }
            return a.stateSinceMs > b.stateSinceMs
        }
    }

    private func applyIdleDecay(_ snap: AgentSnapshot, mtime: Date, now: Date) -> AgentSnapshot {
        if snap.activity.state == .running && now.timeIntervalSince(mtime) > options.activeThresholdSeconds {
            return AgentSnapshot(
                id: snap.id,
                parent: snap.parent,
                source: snap.source,
                cwdBasename: snap.cwdBasename,
                label: snap.label,
                activity: AgentActivity(state: .idle),
                stateSinceMs: Int64(mtime.timeIntervalSince1970 * 1000),
                createdMs: snap.createdMs,
                toolCalls: snap.toolCalls,
                tokens: snap.tokens
            )
        }
        return snap
    }

    // MARK: - Discovery

    private func discoverCodexFiles(in root: URL, since cutoff: Date) -> [URL] {
        discoverJSONL(in: root, maxDepth: 4, since: cutoff) { url in
            url.lastPathComponent.hasPrefix("rollout-") && url.pathExtension == "jsonl"
        }
    }

    private func discoverAntigravityFiles(in root: URL, since cutoff: Date) -> [URL] {
        let fm = FileManager.default
        guard let convDirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        var out: [URL] = []
        for conv in convDirs {
            let transcript = conv.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            if let attrs = try? fm.attributesOfItem(atPath: transcript.path),
               let mtime = attrs[.modificationDate] as? Date,
               mtime >= cutoff {
                out.append(transcript)
            }
        }
        return out
    }

    private func discoverClaudeFiles(in root: URL, since cutoff: Date) -> [URL] {
        discoverJSONL(in: root, maxDepth: 3, since: cutoff) { url in
            url.pathExtension == "jsonl"
        }
    }

    private func discoverJSONL(in root: URL, maxDepth: Int, since cutoff: Date, match: (URL) -> Bool) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        let resolvedRoot = root.resolvingSymlinksInPath()
        let baseComponents = resolvedRoot.pathComponents.count
        var out: [URL] = []
        for case let url as URL in enumerator {
            let depth = url.resolvingSymlinksInPath().pathComponents.count - baseComponents
            if depth > maxDepth {
                enumerator.skipDescendants()
                continue
            }
            guard match(url) else { continue }
            if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
               let mtime = values.contentModificationDate,
               mtime >= cutoff {
                out.append(url)
            }
        }
        return out
    }

    // MARK: - Codex JSONL Decoder

    public static func parseCodexFile(
        url: URL,
        mtime: Date,
        fileSize: UInt64,
        now: Date = Date(),
        activeThreshold: TimeInterval = 120
    ) -> AgentSnapshot? {
        let stem = url.deletingPathExtension().lastPathComponent
        let id = stableId(from: stem)
        let mtimeMs = Int64(mtime.timeIntervalSince1970 * 1000)

        let headLines = readHeadLines(url: url, maxBytes: 16_384)
        let tailLines = readTailLines(url: url, fileSize: fileSize, maxBytes: 262_144)

        var cwdBasename: String?
        var createdMs: Int64 = mtimeMs
        var state: AgentState = .idle
        var lastTool: ToolKind?
        var stateSinceMs: Int64 = mtimeMs
        var toolCalls = 0
        var totalTokens = 0

        for line in headLines {
            guard let obj = decodeObject(line) else { continue }
            if obj["type"] as? String == "session_meta",
               let payload = obj["payload"] as? [String: Any] {
                if let cwd = payload["cwd"] as? String, !cwd.isEmpty {
                    cwdBasename = safeBasename(cwd)
                }
            }
            if let ts = parseISODateMs(obj["timestamp"] as? String) {
                createdMs = min(createdMs, ts)
            }
        }

        for line in tailLines {
            guard let obj = decodeObject(line) else { continue }
            let type = obj["type"] as? String ?? ""
            let payload = obj["payload"] as? [String: Any] ?? [:]
            let tsMs = parseISODateMs(obj["timestamp"] as? String) ?? mtimeMs

            if type == "turn_context", cwdBasename == nil, let cwd = payload["cwd"] as? String, !cwd.isEmpty {
                cwdBasename = safeBasename(cwd)
            } else if type == "event_msg" {
                switch payload["type"] as? String ?? "" {
                case "task_started":
                    state = .running
                    stateSinceMs = tsMs
                case "task_complete", "turn_aborted":
                    state = .idle
                    lastTool = nil
                    stateSinceMs = tsMs
                default:
                    break
                }
            } else if type == "response_item" {
                let pt = payload["type"] as? String ?? ""
                if pt == "custom_tool_call" || pt == "function_call" {
                    toolCalls += 1
                    state = .running
                    lastTool = mapToolKind(payload["name"] as? String ?? "")
                    stateSinceMs = tsMs
                }
            } else if type == "token_usage_record" {
                if let threadUsage = payload["thread_token_usage"] as? [String: Any],
                   let tt = threadUsage["total_tokens"] as? Int {
                    totalTokens = max(totalTokens, tt)
                } else if let usage = payload["usage"] as? [String: Any],
                          let tt = usage["total_tokens"] as? Int {
                    totalTokens = max(totalTokens, tt)
                }
            }
        }

        if state == .running && now.timeIntervalSince(mtime) > activeThreshold {
            state = .idle
            lastTool = nil
        }

        let homeBase = FileManager.default.homeDirectoryForCurrentUser.lastPathComponent
        let cleanCwd = (cwdBasename == homeBase || cwdBasename?.isEmpty == true) ? nil : cwdBasename
        let resolvedLabel = cleanCwd ?? "codex"
        return AgentSnapshot(
            id: id,
            source: "codex",
            cwdBasename: cleanCwd,
            label: resolvedLabel,
            activity: AgentActivity(state: state, tool: state == .running ? lastTool : nil),
            stateSinceMs: stateSinceMs,
            createdMs: createdMs,
            toolCalls: toolCalls,
            tokens: totalTokens
        )
    }

    // MARK: - Antigravity transcript.jsonl Decoder

    public static func parseAntigravityFile(
        url: URL,
        mtime: Date,
        fileSize: UInt64,
        now: Date = Date(),
        activeThreshold: TimeInterval = 120
    ) -> AgentSnapshot? {
        // Path: .../brain/<conversationId>/.system_generated/logs/transcript.jsonl
        let convName = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
        let id = stableId(from: convName)
        let mtimeMs = Int64(mtime.timeIntervalSince1970 * 1000)

        let headLines = readHeadLines(url: url, maxBytes: 8_192)
        let tailLines = readTailLines(url: url, fileSize: fileSize, maxBytes: 262_144)

        var createdMs: Int64 = mtimeMs
        if let first = headLines.first, let obj = decodeObject(first),
           let ts = parseISODateMs(obj["created_at"] as? String) {
            createdMs = ts
        }

        var state: AgentState = .idle
        var lastTool: ToolKind?
        var stateSinceMs: Int64 = mtimeMs
        var toolCalls = 0
        var totalTokens = 0

        for line in tailLines {
            guard let obj = decodeObject(line) else { continue }
            let type = obj["type"] as? String ?? ""
            let tsMs = parseISODateMs(obj["created_at"] as? String) ?? mtimeMs

            if type == "PLANNER_RESPONSE" {
                let inTok = obj["input_tokens"] as? Int ?? 0
                let outTok = obj["output_tokens"] as? Int ?? 0
                totalTokens += (inTok + outTok)

                if let calls = obj["tool_calls"] as? [[String: Any]], !calls.isEmpty {
                    toolCalls += calls.count
                    let lastName = calls.last?["name"] as? String ?? ""
                    if lastName == "ask_question" {
                        state = .requiresAction
                        lastTool = nil
                    } else {
                        state = .running
                        lastTool = mapToolKind(lastName)
                    }
                    stateSinceMs = tsMs
                } else {
                    // Planner returned plain text -> waiting on user or idle.
                    state = .idle
                    lastTool = nil
                    stateSinceMs = tsMs
                }
            } else if type == "USER_INPUT" || type == "GENERIC" {
                state = .running
                stateSinceMs = tsMs
            }
        }

        if state == .running && now.timeIntervalSince(mtime) > activeThreshold {
            state = .idle
            lastTool = nil
        }

        return AgentSnapshot(
            id: id,
            source: "antigravity",
            cwdBasename: nil,
            activity: AgentActivity(state: state, tool: state == .running ? lastTool : nil),
            stateSinceMs: stateSinceMs,
            createdMs: createdMs,
            toolCalls: toolCalls,
            tokens: totalTokens
        )
    }

    // MARK: - Claude Code JSONL Decoder (ready if installed)

    public static func parseClaudeFile(
        url: URL,
        mtime: Date,
        fileSize: UInt64,
        now: Date = Date(),
        activeThreshold: TimeInterval = 120
    ) -> AgentSnapshot? {
        let stem = url.deletingPathExtension().lastPathComponent
        let id = stableId(from: stem)
        let mtimeMs = Int64(mtime.timeIntervalSince1970 * 1000)
        let tailLines = readTailLines(url: url, fileSize: fileSize, maxBytes: 262_144)

        var cwdBasename: String?
        var state: AgentState = .idle
        var lastTool: ToolKind?
        var stateSinceMs: Int64 = mtimeMs
        var toolCalls = 0
        var totalTokens = 0

        for line in tailLines {
            guard let obj = decodeObject(line) else { continue }
            let tsMs = parseISODateMs(obj["timestamp"] as? String) ?? mtimeMs
            if cwdBasename == nil, let cwd = obj["cwd"] as? String, !cwd.isEmpty {
                cwdBasename = safeBasename(cwd)
            }
            if let message = obj["message"] as? [String: Any] {
                if let usage = message["usage"] as? [String: Any] {
                    totalTokens += (usage["input_tokens"] as? Int ?? 0) + (usage["output_tokens"] as? Int ?? 0)
                }
                if let content = message["content"] as? [[String: Any]] {
                    for item in content where (item["type"] as? String) == "tool_use" {
                        toolCalls += 1
                        let name = item["name"] as? String ?? ""
                        if name == "AskUserQuestion" {
                            state = .requiresAction
                            lastTool = nil
                        } else {
                            state = .running
                            lastTool = mapToolKind(name)
                        }
                        stateSinceMs = tsMs
                    }
                }
            }
        }

        if state == .running && now.timeIntervalSince(mtime) > activeThreshold {
            state = .idle
            lastTool = nil
        }

        return AgentSnapshot(
            id: id,
            source: "claude-code",
            cwdBasename: cwdBasename,
            activity: AgentActivity(state: state, tool: state == .running ? lastTool : nil),
            stateSinceMs: stateSinceMs,
            createdMs: mtimeMs,
            toolCalls: toolCalls,
            tokens: totalTokens
        )
    }

    // MARK: - Helpers

    public static func mapToolKind(_ name: String) -> ToolKind {
        let lower = name.lowercased()
        if lower.contains("edit") || lower.contains("write") || lower.contains("patch") {
            return .edit
        }
        if lower.contains("read") || lower.contains("view") || lower.contains("cat") {
            return .read
        }
        if lower.contains("exec") || lower.contains("bash") || lower.contains("shell") || lower.contains("command") || lower.contains("terminal") {
            return .bash
        }
        if lower.contains("grep") || lower.contains("search") || lower.contains("find") || lower.contains("glob") || lower.contains("list") {
            return .search
        }
        if lower.contains("agent") || lower.contains("task") || lower.contains("subagent") {
            return .task
        }
        return .other
    }

    private static func loadAntigravityMeta(dbURL: URL) -> [String: AGMeta] {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return [:] }
        // Avoid `mode=ro&immutable=1` on live WAL databases (can read torn/stale snapshots).
        // Retry once on transient WAL/SHM contention; if still unavailable, caller retains `lastGoodAGMeta`.
        if let primary = queryAntigravityMeta(path: dbURL.path, flags: SQLITE_OPEN_READONLY) {
            return primary
        }
        Thread.sleep(forTimeInterval: 0.025)
        return queryAntigravityMeta(path: dbURL.path, flags: SQLITE_OPEN_READONLY) ?? [:]
    }

    private static func queryAntigravityMeta(path: String, flags: Int32) -> [String: AGMeta]? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)

        // Read strictly safe metadata columns — never preview, user_body, or agent_body.
        let sql = "SELECT conversation_id, title, agent_name, parent_conversation_id, workspace_uris FROM conversation_summaries ORDER BY last_modified_time DESC LIMIT 80;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        func colText(_ index: Int32) -> String {
            guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
            return String(cString: ptr)
        }

        var map: [String: AGMeta] = [:]
        var rc: Int32 = SQLITE_ROW
        while true {
            rc = sqlite3_step(stmt)
            if rc != SQLITE_ROW { break }
            let convId = colText(0)
            guard !convId.isEmpty else { continue }
            let rawTitle = colText(1)
            let rawAgent = colText(2)
            let rawParent = colText(3)
            let rawWorkspaces = colText(4)

            let title = sanitizeLabel(rawTitle)
            let agentName = sanitizeLabel(rawAgent)
            let parentId = rawParent.isEmpty ? nil : stableId(from: rawParent)
            let cwd = extractFirstWorkspaceBasename(rawWorkspaces)
            map[convId] = AGMeta(title: title, agentName: agentName, parentId: parentId, cwdBasename: cwd)
        }
        guard rc == SQLITE_DONE else { return nil }
        return map
    }

    private static func extractFirstWorkspaceBasename(_ jsonStr: String) -> String? {
        guard let data = jsonStr.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String],
              let first = arr.first,
              let url = URL(string: first)
        else { return nil }
        let base = safeBasename(url.path)
        return base.isEmpty ? nil : base
    }

    static func sanitizeLabel(_ raw: String) -> String? {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        // Guard against stray absolute paths or URLs leaking into short display titles.
        if collapsed.contains("/Users/") || collapsed.contains("://") || collapsed.contains("sk-") {
            return nil
        }
        let cleaned = collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let maxLen = 32
        if cleaned.count <= maxLen {
            return cleaned
        }
        let prefix = String(cleaned.prefix(maxLen))
        if let lastSpace = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: lastSpace) >= 12 {
            return String(prefix[..<lastSpace])
        }
        return prefix
    }

    private static func safeBasename(_ path: String) -> String {
        let raw = URL(fileURLWithPath: path).lastPathComponent
        // Strip non-printable or overly long directory names.
        let filtered = raw.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
        return String(filtered.prefix(12))
    }

    private static func stableId(from key: String) -> UInt64 {
        // FNV-1a 64-bit hash: deterministic across launches, zero UUID leakage.
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return hash
    }

    private static func decodeObject(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj
    }

    private static let isoLock = NSLock()
    private static nonisolated(unsafe) let isoFracFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static nonisolated(unsafe) let isoBasicFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        return f
    }()

    private static func parseISODateMs(_ value: String?) -> Int64? {
        guard let value, !value.isEmpty else { return nil }
        isoLock.lock()
        defer { isoLock.unlock() }
        if let d = isoFracFormatter.date(from: value) {
            return Int64(d.timeIntervalSince1970 * 1000)
        }
        if let d = isoBasicFormatter.date(from: value) {
            return Int64(d.timeIntervalSince1970 * 1000)
        }
        return nil
    }

    private static func readHeadLines(url: URL, maxBytes: Int) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return text.components(separatedBy: .newlines).filter { !$0.isEmpty }
    }

    private static func readTailLines(url: URL, fileSize: UInt64, maxBytes: Int) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let skipPartial = fileSize > UInt64(maxBytes)
        if skipPartial {
            try? handle.seek(toOffset: fileSize - UInt64(maxBytes))
        }
        let data = (try? handle.readToEnd()) ?? Data()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var lines = text.components(separatedBy: .newlines)
        if skipPartial && !lines.isEmpty {
            lines.removeFirst() // discard truncated leading line
        }
        return lines.filter { !$0.isEmpty }
    }
}
