import Foundation

/// Ordered, deduplicated relay endpoint plan (LAN / USB 169.254.x.x / Tailscale / custom host).
/// Pure data/parsing helper kept out of the Watch target so Watch stays zero-network and zero-key.
public struct RelayEndpointPlan: Equatable, Sendable {
    public let hosts: [String]

    public struct ParsedPairing: Equatable, Sendable {
        public let plan: RelayEndpointPlan
        public let port: UInt16
        public let useTLS: Bool
        public let pinnedFingerprintHex: String?
    }

    public struct PairingError: Error, Equatable, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
    }

    public init(hosts: [String]) {
        var seen = Set<String>()
        var ordered: [String] = []
        for raw in hosts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                ordered.append(trimmed)
            }
        }
        self.hosts = ordered
    }

    public static func parse(primary: String, fallbackCSV: String = "") -> RelayEndpointPlan {
        let separators = CharacterSet(charactersIn: ",，;； \t\r\n")
        let extras = fallbackCSV.components(separatedBy: separators)
        let plan = RelayEndpointPlan(hosts: [primary] + extras)
        return plan.hosts.isEmpty ? RelayEndpointPlan(hosts: ["127.0.0.1"]) : plan
    }

    public var primary: String {
        hosts.first ?? "127.0.0.1"
    }

    public var fallbackCSV: String {
        guard hosts.count > 1 else { return "" }
        return hosts.dropFirst().joined(separator: ", ")
    }

    public func host(at index: Int) -> String {
        guard !hosts.isEmpty else { return "127.0.0.1" }
        let safe = ((index % hosts.count) + hosts.count) % hosts.count
        return hosts[safe]
    }

    /// Prioritizes sticky last-good host, then remaining hosts (LAN/USB/Tailscale) for Happy Eyeballs racing.
    public func orderedForRace(preferring preferredHost: String?) -> [String] {
        guard let preferredHost,
              let idx = hosts.firstIndex(where: { $0.caseInsensitiveCompare(preferredHost) == .orderedSame }),
              idx > 0
        else { return hosts }
        var reordered = hosts
        let chosen = reordered.remove(at: idx)
        reordered.insert(chosen, at: 0)
        return reordered
    }

    /// Bounded exponential backoff (1s -> 2s -> 4s -> 8s -> 15s max) with +-20% jitter.
    public static func backoffDelay(attempt: Int, jitterSample: Double = 0.5) -> TimeInterval {
        let schedule: [TimeInterval] = [1, 2, 4, 8, 15]
        let base = schedule[min(max(0, attempt), schedule.count - 1)]
        let clamped = min(1.0, max(0.0, jitterSample))
        let factor = 0.8 + (clamped * 0.4)
        return base * factor
    }

    public static func channelLabel(for host: String) -> String {
        if host == "127.0.0.1" || host == "localhost" {
            return "本机回环"
        }
        if host.hasPrefix("169.254.") {
            return "USB 直连"
        }
        if host.hasPrefix("100.") || host.lowercased().hasSuffix(".ts.net") {
            return "Tailscale/组网"
        }
        if host.hasPrefix("10.") || host.hasPrefix("192.168.") || host.hasPrefix("172.") {
            return "局域网"
        }
        return "远程/自定义"
    }

    /// Parses `watchwatch://pair?host=<primary>&hosts=<csv>&port=<port>&tls=1&pin=<sha256hex>`.
    /// Backward-compatible with legacy single-`host` pairing links.
    public static func fromPairingURL(
        _ url: URL,
        defaultPort: UInt16 = WatchWatchProtocol.defaultPort
    ) -> Result<ParsedPairing, PairingError> {
        guard url.scheme?.lowercased() == "watchwatch",
              url.host?.lowercased() == "pair",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems
        else {
            return .failure(PairingError("不是有效的 WatchWatch 配对链接"))
        }

        let dict = Dictionary(items.compactMap { item -> (String, String)? in
            guard let v = item.value else { return nil }
            return (item.name.lowercased(), v)
        }, uniquingKeysWith: { _, latest in latest })

        let primary = dict["host"] ?? ""
        let listCSV = dict["hosts"] ?? ""
        let separators = CharacterSet(charactersIn: ",，;； \t\r\n")
        let candidateHosts = [primary] + listCSV.components(separatedBy: separators)
        let plan = RelayEndpointPlan(hosts: candidateHosts)
        guard !plan.hosts.isEmpty else {
            return .failure(PairingError("配对链接缺少主机地址"))
        }

        let portStr = dict["port"] ?? "\(defaultPort)"
        guard let port = UInt16(portStr), port > 0 else {
            return .failure(PairingError("配对链接端口无效"))
        }

        let rawPin = (dict["pin"] ?? "")
            .replacingOccurrences(of: ":", with: "")
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let enableTLS = (dict["tls"] ?? (rawPin.isEmpty ? "0" : "1")) != "0"

        if enableTLS {
            let isHex64 = rawPin.count == 64 && rawPin.allSatisfy { $0.isHexDigit }
            guard isHex64 else {
                return .failure(PairingError("配对链接指纹格式无效（需 64 位 SHA-256 hex）"))
            }
            return .success(ParsedPairing(plan: plan, port: port, useTLS: true, pinnedFingerprintHex: rawPin))
        }
        return .success(ParsedPairing(plan: plan, port: port, useTLS: false, pinnedFingerprintHex: nil))
    }
}
