import AppKit
import Foundation
import ServiceManagement
import WatchWatchCore

enum MacServerScenario: String, CaseIterable, Identifiable {
    case local
    case demo

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .local: return "本地实时"
        case .demo: return "演示办公室"
        }
    }
}

struct SourceCount: Identifiable, Equatable {
    let name: String
    let count: Int
    var id: String { name }
}

@MainActor
final class MacServerController: ObservableObject {
    static let shared = MacServerController()

    @Published var isRunning: Bool = false
    @Published var scenario: MacServerScenario {
        didSet {
            UserDefaults.standard.set(scenario.rawValue, forKey: scenarioKey)
            if oldValue != scenario && isRunning {
                restart()
            }
        }
    }
    @Published private(set) var identity: MacTLSIdentity?
    @Published private(set) var connectedClients: Int = 0
    @Published private(set) var scanHealthy: Bool?
    @Published private(set) var detectedAgentCount: Int = 0
    @Published private(set) var sourceCounts: [SourceCount] = []
    @Published private(set) var lastError: String?
    @Published private(set) var launchAtLoginEnabled: Bool = false
    @Published private(set) var launchAtLoginNote: String?

    let port: UInt16
    private let sessionId: String
    private let flightLogURL: URL
    private let scenarioKey = "watchwatch.mac.scenario"
    private let sessionIdKey = "watchwatch.mac.session_id"

    private var serverProcess: Process?
    private var processGeneration: UInt64 = 0
    private var signalSources: [DispatchSourceSignal] = []
    private var monitorTimer: Timer?
    private var lastScanRefreshAt: Date = .distantPast
    private var isPopoverOpen = false
    private var isShuttingDown = false
    private var intentionallyStopped = false

    init() {
        let envPort = ProcessInfo.processInfo.environment["WW_MAC_PORT"].flatMap(UInt16.init)
        self.port = envPort ?? WatchWatchProtocol.defaultPort
        let storedScenario = UserDefaults.standard.string(forKey: scenarioKey).flatMap(MacServerScenario.init(rawValue:))
        self.scenario = storedScenario ?? .local
        if let savedSid = UserDefaults.standard.string(forKey: sessionIdKey), !savedSid.isEmpty {
            self.sessionId = savedSid
        } else {
            let newSid = "ww-mac-\(String(UUID().uuidString.prefix(8)).lowercased())"
            UserDefaults.standard.set(newSid, forKey: sessionIdKey)
            self.sessionId = newSid
        }
        self.flightLogURL = FileManager.default.temporaryDirectory.appendingPathComponent("watchwatch-mac-flight.jsonl")
        installSignalHandlers()
        refreshLaunchAtLoginStatus()
        start()
        refreshSourcesNow()
    }

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.shutdownForAppTermination()
                    exit(0)
                }
            }
            src.resume()
            signalSources.append(src)
        }
    }

    func setPopoverOpen(_ open: Bool) {
        isPopoverOpen = open
        if open {
            refreshIdentityIfNeeded()
            pollFlightLog()
            if Date().timeIntervalSince(lastScanRefreshAt) >= 10 {
                refreshSourcesNow()
            }
            startMonitorTimer()
        } else {
            stopMonitorTimer()
        }
    }

    func start() {
        guard !isRunning else { return }
        intentionallyStopped = false
        lastError = nil

        guard let serverBin = resolveServerBinary() else {
            lastError = "找不到配套服务组件（watchwatch-server）。"
            return
        }

        let ensured: MacTLSIdentity
        do {
            ensured = try TLSIdentityManager.ensureIdentity(port: port, rotate: false)
            identity = ensured
        } catch {
            lastError = error.localizedDescription
            return
        }

        try? FileManager.default.removeItem(at: flightLogURL)

        processGeneration &+= 1
        let gen = processGeneration

        let proc = Process()
        proc.executableURL = serverBin
        proc.arguments = [
            "--lan",
            "--port", "\(port)",
            "--session-id", sessionId,
            "--scenario", scenario.rawValue,
            "--coalesce", "2",
            "--heartbeat", "60",
            "--local-hours", "24",
            "--local-active-sec", "180",
            "--tls-p12", ensured.p12URL.path,
            "--tls-password-file", ensured.passURL.path,
            "--seq-file", ensured.seqFileURL.path,
            "--flight-log", flightLogURL.path,
        ]
        let errPipe = Pipe()
        final class BoundedStderrBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            private let maxBytes = 4_096
            func append(_ chunk: Data) {
                guard !chunk.isEmpty else { return }
                lock.lock()
                data.append(chunk)
                if data.count > maxBytes {
                    data.removeFirst(data.count - maxBytes)
                }
                lock.unlock()
            }
            func snapshotText() -> String {
                lock.lock()
                let copy = data
                lock.unlock()
                return String(decoding: copy, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let stderrBuf = BoundedStderrBuffer()
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                stderrBuf.append(chunk)
            }
        }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        proc.terminationHandler = { [weak self] terminated in
            errPipe.fileHandleForReading.readabilityHandler = nil
            stderrBuf.append(errPipe.fileHandleForReading.readDataToEndOfFile())
            let code = terminated.terminationStatus
            let errText = stderrBuf.snapshotText()
            Task { @MainActor [weak self] in
                guard let self, self.processGeneration == gen else { return }
                guard self.serverProcess == nil || self.serverProcess === terminated else { return }
                self.serverProcess = nil
                self.isRunning = false
                self.connectedClients = 0
                if !self.isShuttingDown && !self.intentionallyStopped && code != 0 {
                    if errText.localizedCaseInsensitiveContains("Address already in use") {
                        self.lastError = "端口 \(self.port) 已被占用，请先关闭已运行的 WatchWatch 服务。"
                    } else {
                        self.lastError = errText.isEmpty ? "服务已意外退出（\(code)）。" : "服务异常退出：\(errText.prefix(80))"
                    }
                }
            }
        }

        do {
            try proc.run()
            serverProcess = proc
            isRunning = true
            scanHealthy = nil
            if isPopoverOpen {
                startMonitorTimer()
            }
        } catch {
            lastError = "启动失败：\(error.localizedDescription)"
        }
    }

    func stop() {
        intentionallyStopped = true
        stopSync()
        connectedClients = 0
        isRunning = false
    }

    func stopSync() {
        processGeneration &+= 1
        stopMonitorTimer()
        guard let proc = serverProcess else { return }
        if proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(1.5)
            while proc.isRunning && Date() < deadline {
                usleep(50_000)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        serverProcess = nil
    }

    func shutdownForAppTermination() {
        isShuttingDown = true
        stopSync()
    }

    func restart() {
        stop()
        start()
    }

    func rotateCertificate() {
        do {
            identity = try TLSIdentityManager.ensureIdentity(port: port, rotate: true)
            lastError = nil
            if isRunning {
                restart()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func refreshIdentityIfNeeded() {
        let prevPin = identity?.fingerprintHex
        if let updated = try? TLSIdentityManager.ensureIdentity(port: port, rotate: false) {
            identity = updated
            if isRunning, let prevPin, prevPin != updated.fingerprintHex {
                restart()
            }
        }
    }

    func copyPairingURL() {
        guard let url = identity?.pairingURLString else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginNote = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLoginNote = "请先将 App 移入「应用程序」后再开启。"
        }
        refreshLaunchAtLoginStatus()
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    }

    func refreshSourcesNow() {
        lastScanRefreshAt = Date()
        Task.detached(priority: .utility) {
            let scanner = LocalAgentScanner(options: LocalAgentScanner.Options(lookbackSeconds: 24 * 3600, activeThresholdSeconds: 180))
            let agents = scanner.scan()
            var counts: [String: Int] = [:]
            for a in agents {
                let label = Self.friendlySourceName(a.source)
                counts[label, default: 0] += 1
            }
            let sorted = counts.map { SourceCount(name: $0.key, count: $0.value) }.sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.name < $1.name
            }
            await MainActor.run {
                self.detectedAgentCount = agents.count
                self.sourceCounts = sorted
            }
        }
    }

    nonisolated private static func friendlySourceName(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("claude") { return "Claude" }
        if lower.contains("codex") { return "Codex" }
        if lower.contains("antigravity") || lower.contains("gemini") { return "Antigravity" }
        if lower.contains("copilot") { return "Copilot" }
        if lower.contains("deepseek") { return "DeepSeek" }
        return raw
    }

    private func startMonitorTimer() {
        monitorTimer?.invalidate()
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPopoverOpen else { return }
                self.pollFlightLog()
            }
        }
    }

    private func stopMonitorTimer() {
        monitorTimer?.invalidate()
        monitorTimer = nil
    }

    private func pollFlightLog() {
        guard let data = try? Data(contentsOf: flightLogURL), !data.isEmpty else { return }
        let slice = data.suffix(16_384)
        let text = String(decoding: slice, as: UTF8.self)
        var latestReady = 0
        var latestScanOk: Bool?
        var latestCount: Int?
        for line in text.split(separator: "\n") {
            guard let rowData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: rowData) as? [String: Any],
                  let ev = obj["ev"] as? String else { continue }
            if let ok = obj["scan_ok"] as? Bool {
                latestScanOk = ok
            }
            if let extra = obj["extra"] as? String {
                for part in extra.split(separator: " ") {
                    if part.hasPrefix("ready="), let v = Int(part.dropFirst("ready=".count)) {
                        latestReady = v
                    } else if part.hasPrefix("n="), let v = Int(part.dropFirst("n=".count)) {
                        latestCount = v
                    }
                }
            }
            if ev == "client_disc" && latestReady > 0 {
                latestReady = max(0, latestReady - 1)
            }
        }
        connectedClients = latestReady
        scanHealthy = latestScanOk
        if scenario == .local, let n = latestCount {
            detectedAgentCount = n
        }
    }

    private func resolveServerBinary() -> URL? {
        let fm = FileManager.default
        let bundle = Bundle.main.bundleURL
        let candidates: [URL] = [
            bundle.appendingPathComponent("Contents/Helpers/watchwatch-server"),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("watchwatch-server"),
        ].compactMap { $0 }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }
}
