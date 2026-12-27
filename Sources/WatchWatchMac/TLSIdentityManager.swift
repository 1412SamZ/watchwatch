import CryptoKit
import Darwin
import Foundation

struct MacTLSIdentity: Sendable {
    let dirURL: URL
    let p12URL: URL
    let certURL: URL
    let passURL: URL
    let seqFileURL: URL
    let fingerprintHex: String
    let expiresAt: Date?
    let primaryHost: String
    let candidateHosts: [String]
    let port: UInt16

    var pairingURLString: String {
        let hostsCSV = candidateHosts.joined(separator: ",")
        return "watchwatch://pair?host=\(primaryHost)&hosts=\(hostsCSV)&port=\(port)&tls=1&pin=\(fingerprintHex)"
    }
}

enum TLSIdentityError: LocalizedError {
    case noNetworkInterface
    case opensslMissing
    case opensslFailed(String)
    case missingFiles

    var errorDescription: String? {
        switch self {
        case .noNetworkInterface:
            return "未检测到可用的局域网地址，请连接 Wi-Fi 或以太网后重试。"
        case .opensslMissing:
            return "未找到 openssl 工具，无法生成安全配对证书。"
        case .opensslFailed(let detail):
            return "证书生成失败：\(detail)"
        case .missingFiles:
            return "配对证书文件不完整，请尝试重新生成。"
        }
    }
}

enum TLSIdentityManager {
    static let defaultTLSDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".watchwatch/tls", isDirectory: true)

    static func ensureIdentity(
        dirURL: URL = defaultTLSDir,
        port: UInt16,
        rotate: Bool = false
    ) throws -> MacTLSIdentity {
        let hosts = detectCandidateIPv4Hosts()
        guard let primary = hosts.first else {
            throw TLSIdentityError.noNetworkInterface
        }
        guard let openssl = findOpenSSL() else {
            throw TLSIdentityError.opensslMissing
        }

        let fm = FileManager.default
        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dirURL.path)

        let keyURL = dirURL.appendingPathComponent("server.key")
        let certURL = dirURL.appendingPathComponent("server.crt")
        let p12URL = dirURL.appendingPathComponent("server.p12")
        let passURL = dirURL.appendingPathComponent("server.pass")
        let seqURL = dirURL.appendingPathComponent("server-seq.json")

        let filesPresent = [keyURL, certURL, p12URL, passURL].allSatisfy {
            (try? Data(contentsOf: $0).isEmpty) == false
        }
        let certValid = filesPresent
            && validateIdentityBundle(openssl: openssl, certURL: certURL, p12URL: p12URL, passURL: passURL)

        if rotate || !certValid {
            // Stage full replacement identity in an isolated 0700 directory so a failure never corrupts active files.
            let stagingDir = dirURL.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
            let backupDir = dirURL.appendingPathComponent(".backup-\(UUID().uuidString)", isDirectory: true)
            var preserveBackup = false
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer {
                try? fm.removeItem(at: stagingDir)
                if !preserveBackup {
                    try? fm.removeItem(at: backupDir)
                }
            }

            let stKey = stagingDir.appendingPathComponent("server.key")
            let stCert = stagingDir.appendingPathComponent("server.crt")
            let stP12 = stagingDir.appendingPathComponent("server.p12")
            let stPass = stagingDir.appendingPathComponent("server.pass")

            let password = generateRandomHex(bytes: 24)
            try Data(password.utf8).write(to: stPass, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stPass.path)

            try runOpenSSL(openssl, [
                "req", "-x509", "-newkey", "rsa:2048",
                "-keyout", stKey.path,
                "-out", stCert.path,
                "-days", "365", "-nodes",
                "-subj", "/CN=watchwatch.local",
                "-addext", "subjectAltName=IP:\(primary),DNS:watchwatch.local",
            ])
            try runOpenSSL(openssl, [
                "pkcs12", "-export",
                "-inkey", stKey.path,
                "-in", stCert.path,
                "-out", stP12.path,
                "-passout", "file:\(stPass.path)",
            ])
            // Validate complete staged identity (including cert == PKCS#12 leaf fingerprint) before commit.
            guard validateIdentityBundle(openssl: openssl, certURL: stCert, p12URL: stP12, passURL: stPass) else {
                throw TLSIdentityError.opensslFailed("staged certificate mismatch")
            }
            for url in [stKey, stCert, stP12, stPass] {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }

            try fm.createDirectory(at: backupDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let pairs: [(URL, URL)] = [(stKey, keyURL), (stCert, certURL), (stP12, p12URL), (stPass, passURL)]
            var movedOriginals: [(URL, URL)] = []
            var installedDestinations: [URL] = []
            do {
                for (_, dst) in pairs {
                    if fm.fileExists(atPath: dst.path) {
                        let bak = backupDir.appendingPathComponent(dst.lastPathComponent)
                        try fm.moveItem(at: dst, to: bak)
                        movedOriginals.append((bak, dst))
                    }
                }
                for (src, dst) in pairs {
                    try fm.moveItem(at: src, to: dst)
                    installedDestinations.append(dst)
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
                }
            } catch {
                // Remove only replacements we actually installed; preserve untouched originals and failed backups.
                for dst in installedDestinations {
                    try? fm.removeItem(at: dst)
                }
                for (bak, dst) in movedOriginals {
                    do {
                        try fm.moveItem(at: bak, to: dst)
                    } catch {
                        preserveBackup = true
                    }
                }
                throw error
            }
        }

        let derData = try runOpenSSLData(openssl, ["x509", "-in", certURL.path, "-outform", "DER"])
        let digest = SHA256.hash(data: derData)
        let pin = digest.map { String(format: "%02x", $0) }.joined()
        let expiresAt = parseCertExpiry(openssl: openssl, certPath: certURL.path)

        return MacTLSIdentity(
            dirURL: dirURL,
            p12URL: p12URL,
            certURL: certURL,
            passURL: passURL,
            seqFileURL: seqURL,
            fingerprintHex: pin,
            expiresAt: expiresAt,
            primaryHost: primary,
            candidateHosts: hosts,
            port: port
        )
    }

    static func detectCandidateIPv4Hosts() -> [String] {
        var lanHosts: [String] = []
        var linkLocalHosts: [String] = []
        var tailscaleHosts: [String] = []

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(ifaddrPtr) }

        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = cur {
            let addr = ptr.pointee
            defer { cur = addr.ifa_next }
            guard let sa = addr.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(addr.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: addr.ifa_name)
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let ip = buf.withUnsafeBufferPointer { ptr -> String in
                let raw = ptr.baseAddress!.withMemoryRebound(to: UInt8.self, capacity: ptr.count) { $0 }
                let len = strnlen(ptr.baseAddress!, ptr.count)
                return String(decoding: UnsafeBufferPointer(start: raw, count: len), as: UTF8.self)
            }
            guard !ip.isEmpty, ip != "0.0.0.0" else { continue }

            if ip.hasPrefix("169.254.") {
                if name.hasPrefix("en") && !linkLocalHosts.contains(ip) {
                    linkLocalHosts.append(ip)
                }
            } else if isTailscaleCGNAT(ip) {
                if !tailscaleHosts.contains(ip) {
                    tailscaleHosts.append(ip)
                }
            } else if name.hasPrefix("en") {
                if name == "en0" {
                    if !lanHosts.contains(ip) { lanHosts.insert(ip, at: 0) }
                } else if !lanHosts.contains(ip) {
                    lanHosts.append(ip)
                }
            }
        }

        return lanHosts + linkLocalHosts + tailscaleHosts
    }

    private static func isTailscaleCGNAT(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && parts[1] >= 64 && parts[1] <= 127
    }

    private static func findOpenSSL() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/openssl",
            "/usr/local/bin/openssl",
            "/usr/bin/openssl",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    private static func generateRandomHex(bytes: Int) -> String {
        var buf = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, buf.count, &buf)
        return buf.map { String(format: "%02x", $0) }.joined()
    }

    private static func validateIdentityBundle(openssl: URL, certURL: URL, p12URL: URL, passURL: URL) -> Bool {
        guard (try? runOpenSSLData(openssl, ["x509", "-in", certURL.path, "-checkend", "86400", "-noout"])) != nil,
              let certDER = try? runOpenSSLData(openssl, ["x509", "-in", certURL.path, "-outform", "DER"]),
              let p12PEM = try? runOpenSSLData(openssl, ["pkcs12", "-in", p12URL.path, "-passin", "file:\(passURL.path)", "-clcerts", "-nokeys"]),
              let p12DER = try? runOpenSSLData(openssl, ["x509", "-outform", "DER"], input: p12PEM) else {
            return false
        }
        return SHA256.hash(data: certDER) == SHA256.hash(data: p12DER)
    }

    private static func runOpenSSL(_ openssl: URL, _ args: [String]) throws {
        _ = try runOpenSSLData(openssl, args)
    }

    private static func runOpenSSLData(_ openssl: URL, _ args: [String], input: Data? = nil) throws -> Data {
        let proc = Process()
        proc.executableURL = openssl
        proc.arguments = args
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        var inPipe: Pipe?
        if input != nil {
            let p = Pipe()
            proc.standardInput = p
            inPipe = p
        }
        try proc.run()
        if let input, let inPipe {
            inPipe.fileHandleForWriting.write(input)
            try? inPipe.fileHandleForWriting.close()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw TLSIdentityError.opensslFailed(msg.isEmpty ? "exit \(proc.terminationStatus)" : msg)
        }
        return outData
    }

    private static func parseCertExpiry(openssl: URL, certPath: String) -> Date? {
        guard let data = try? runOpenSSLData(openssl, ["x509", "-in", certPath, "-noout", "-enddate"]) else {
            return nil
        }
        let line = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("notAfter=") else { return nil }
        let raw = String(line.dropFirst("notAfter=".count))
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "MMM d HH:mm:ss yyyy zzz"
        return fmt.date(from: raw)
    }
}
