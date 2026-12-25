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
}
