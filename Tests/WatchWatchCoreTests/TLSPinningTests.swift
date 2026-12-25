import CryptoKit
import Foundation
import Network
import Security
import XCTest
@testable import WatchWatchCore

/// Swift 6 concurrency regression test matching WatchWatchApp/iOS/RelayService.swift:
/// verifies that `NWProtocolTLS` + `sec_protocol_options_set_verify_block` invoked from
/// a background `DispatchQueue` on behalf of a `@MainActor` client does NOT trap with
/// `_swift_task_checkIsolatedSwift` / `SIGTRAP`, accepts a matching SHA-256 leaf pin,
/// and rejects a mismatched pin.
final class TLSPinningTests: XCTestCase {
    @MainActor
    private final class MockMainActorTLSClient {
        let queue = DispatchQueue(label: "watchwatch.test.tls.client")

        nonisolated static func makeTLSOptions(expectedPin: String, queue: DispatchQueue) -> NWProtocolTLS.Options {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
                let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
                      let leaf = chain.first else {
                    complete(false)
                    return
                }
                let certData = SecCertificateCopyData(leaf) as Data
                let digest = SHA256.hash(data: certData).map { String(format: "%02x", $0) }.joined()
                let ok = !expectedPin.isEmpty && digest == expectedPin
                complete(ok)
            }, queue)
            return tls
        }

        func connectAndReadFirstLine(port: UInt16, expectedPin: String) async throws -> String {
            let tls = Self.makeTLSOptions(expectedPin: expectedPin, queue: queue)
            let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
            let conn = NWConnection(
                host: NWEndpoint.Host("127.0.0.1"),
                port: NWEndpoint.Port(rawValue: port)!,
                using: params
            )
            defer { conn.cancel() }

            return try await withCheckedThrowingContinuation { cont in
                let gate = ResumeOnce(cont)
                queue.asyncAfter(deadline: .now() + 5.0) {
                    conn.cancel()
                    gate.fail(NSError(domain: "ww.tls.test", code: -1001, userInfo: [NSLocalizedDescriptionKey: "TLS connect timed out"]))
                }
                Self.startAndRead(conn: conn, queue: queue, gate: gate)
            }
        }

        nonisolated private static func startAndRead(conn: NWConnection, queue: DispatchQueue, gate: ResumeOnce<String>) {
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, err in
                        if let data, let line = String(data: data, encoding: .utf8) {
                            gate.succeed(line)
                        } else {
                            gate.fail(err ?? NSError(domain: "ww.tls.test", code: 1))
                        }
                    }
                case .waiting(let err):
                    // Network.framework reports rejected TLS trust as .waiting on loopback/macOS.
                    conn.cancel()
                    gate.fail(err)
                case .failed(let err):
                    gate.fail(err)
                case .cancelled:
                    gate.fail(NSError(domain: "ww.tls.test", code: -999))
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private let cont: CheckedContinuation<T, Error>

        init(_ cont: CheckedContinuation<T, Error>) {
            self.cont = cont
        }

        func succeed(_ value: T) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            lock.unlock()
            cont.resume(returning: value)
        }

        func fail(_ error: Error) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            lock.unlock()
            cont.resume(throwing: error)
        }
    }

    private func makeEphemeralIdentity(in dir: URL) throws -> (SecIdentity, String) {
        let key = dir.appendingPathComponent("server.key").path
        let crt = dir.appendingPathComponent("server.crt").path
        let p12 = dir.appendingPathComponent("server.p12").path
        let pw = "ww-unit-test-pw"

        try runOpenSSL(["req", "-x509", "-newkey", "rsa:2048", "-keyout", key, "-out", crt, "-days", "1", "-nodes", "-subj", "/CN=watchwatch.local"])
        try runOpenSSL(["pkcs12", "-export", "-inkey", key, "-in", crt, "-out", p12, "-passout", "pass:\(pw)"])

        let der = try runOpenSSLOutput(["x509", "-in", crt, "-outform", "DER"])
        let pin = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()

        let data = try Data(contentsOf: URL(fileURLWithPath: p12))
        var items: CFArray?
        let importOptions: [String: Any] = [
            kSecImportExportPassphrase as String: pw,
            kSecImportToMemoryOnly as String: true,
        ]
        let status = SecPKCS12Import(data as CFData, importOptions as CFDictionary, &items)
        guard status == errSecSuccess,
              let arr = items as? [[String: Any]],
              let first = arr.first,
              let idObj = first[kSecImportItemIdentity as String] else {
            throw NSError(domain: "ww.tls.test", code: Int(status))
        }
        return (idObj as! SecIdentity, pin)
    }

    private func runOpenSSL(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = args
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            throw NSError(domain: "ww.openssl", code: Int(p.terminationStatus))
        }
    }

    private func runOpenSSLOutput(_ args: [String]) throws -> Data {
        let p = Process()
        let out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = args
        p.standardOutput = out
        p.standardError = Pipe()
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            throw NSError(domain: "ww.openssl", code: Int(p.terminationStatus))
        }
        return data
    }

    @MainActor
    func testMainActorNWProtocolTLSPinMatchesAndRejectsWithoutIsolationCrash() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ww-swift-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let (identity, realPin) = try makeEphemeralIdentity(in: tmp)
        let serverTLS = NWProtocolTLS.Options()
        guard let secId = sec_identity_create(identity) else {
            XCTFail("sec_identity_create failed")
            return
        }
        sec_protocol_options_set_local_identity(serverTLS.securityProtocolOptions, secId)
        let serverParams = NWParameters(tls: serverTLS, tcp: NWProtocolTCP.Options())
        serverParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: .any)
        let listener = try NWListener(using: serverParams)
        let serverQueue = DispatchQueue(label: "watchwatch.test.tls.server")

        let readyExp = expectation(description: "TLS listener ready")
        listener.stateUpdateHandler = { state in
            if case .ready = state { readyExp.fulfill() }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: serverQueue)
            let payload = Data("{\"v\":2,\"ok\":true}\n".utf8)
            conn.send(content: payload, completion: .contentProcessed { _ in })
        }
        listener.start(queue: serverQueue)
        defer { listener.cancel() }

        await fulfillment(of: [readyExp], timeout: 5.0)
        guard let port = listener.port?.rawValue else {
            XCTFail("Listener missing assigned port")
            return
        }

        let client = MockMainActorTLSClient()

        // 1) Matching pin succeeds with no Swift 6 actor isolation SIGTRAP.
        let line = try await client.connectAndReadFirstLine(port: port, expectedPin: realPin)
        XCTAssertTrue(line.contains("\"v\":2"))

        // 2) Wrong pin must be rejected cleanly without crashing.
        do {
            _ = try await client.connectAndReadFirstLine(port: port, expectedPin: String(repeating: "0", count: 64))
            XCTFail("Wrong TLS pin should have been rejected")
        } catch {
            // Expected TLS trust rejection.
        }
    }

    func testHappyEyeballsDeadPrimaryFailsOverUnder500ms() async throws {
        // Reserve an unused loopback port by binding then closing immediately (simulates unreachable primary).
        let deadParams = NWParameters.tcp
        deadParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: .any)
        let deadListener = try NWListener(using: deadParams)
        let deadQueue = DispatchQueue(label: "watchwatch.test.dead")
        let deadReady = expectation(description: "dead port allocated")
        deadListener.stateUpdateHandler = { state in
            if case .ready = state { deadReady.fulfill() }
        }
        deadListener.newConnectionHandler = { $0.cancel() }
        deadListener.start(queue: deadQueue)
        await fulfillment(of: [deadReady], timeout: 3.0)
        guard let deadPort = deadListener.port?.rawValue else { return XCTFail("No dead port") }
        deadListener.cancel()

        // Start a live backup listener.
        let liveParams = NWParameters.tcp
        liveParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: .any)
        let liveListener = try NWListener(using: liveParams)
        let liveQueue = DispatchQueue(label: "watchwatch.test.live")
        let liveReady = expectation(description: "live listener ready")
        liveListener.stateUpdateHandler = { state in
            if case .ready = state { liveReady.fulfill() }
        }
        liveListener.newConnectionHandler = { conn in
            conn.start(queue: liveQueue)
            conn.send(content: Data("{\"v\":2,\"ok\":true}\n".utf8), completion: .contentProcessed { _ in })
        }
        liveListener.start(queue: liveQueue)
        defer { liveListener.cancel() }
        await fulfillment(of: [liveReady], timeout: 3.0)
        guard let livePort = liveListener.port?.rawValue else { return XCTFail("No live port") }

        final class ConnBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [NWConnection] = []
            func add(_ c: NWConnection) {
                lock.lock(); items.append(c); lock.unlock()
            }
            func cancelOthers(except winner: NWConnection) {
                lock.lock(); let copy = items; lock.unlock()
                for c in copy where c !== winner { c.cancel() }
            }
        }
        let raceQueue = DispatchQueue(label: "watchwatch.test.race")
        let start = Date()
        let winnerPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let gate = ResumeOnce<UInt16>(cont)
            let box = ConnBox()
            let targets: [(String, UInt16)] = [("127.0.0.1", deadPort), ("127.0.0.1", livePort)]
            for (idx, target) in targets.enumerated() {
                raceQueue.asyncAfter(deadline: .now() + WatchWatchProtocol.happyEyeballsStaggerSeconds * Double(idx)) {
                    let conn = NWConnection(host: NWEndpoint.Host(target.0), port: NWEndpoint.Port(rawValue: target.1)!, using: .tcp)
                    box.add(conn)
                    conn.stateUpdateHandler = { state in
                        if case .ready = state {
                            gate.succeed(target.1)
                            box.cancelOthers(except: conn)
                        }
                    }
                    conn.start(queue: raceQueue)
                }
            }
            raceQueue.asyncAfter(deadline: .now() + 2.0) {
                gate.fail(NSError(domain: "ww.race.test", code: -1001))
            }
        }
        let elapsedMs = Date().timeIntervalSince(start) * 1000.0
        XCTAssertEqual(winnerPort, livePort)
        XCTAssertLessThan(elapsedMs, 500.0, "Happy Eyeballs failover took \(elapsedMs)ms (target <= 500ms)")
        print(String(format: "HAPPY_EYEBALLS_BENCH dead=%u live=%u elapsed=%.1fms (baseline serial ~6800ms -> %.1fx faster)", deadPort, livePort, elapsedMs, 6800.0 / max(1.0, elapsedMs)))
    }
}
