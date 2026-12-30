import dnssd
import XCTest

final class RouterPortTests: XCTestCase {
    private func answer(_ address: [UInt8], port: UInt16 = 4000, error: Int32 = 0) -> RouterPort.Answer {
        RouterPort.answer(error: error, address: address.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) },
                          port: port.bigEndian)
    }

    func testOnlyAPublicAddressIsOpen() {
        XCTAssertEqual(answer([8, 1, 2, 3]), .open(.init(host: "8.1.2.3", port: 4000)))
        for address: [UInt8] in [[0, 0, 0, 0], [10, 0, 0, 1], [192, 168, 1, 1], [172, 20, 0, 1], [100, 64, 0, 1], [169, 254, 1, 1]] {
            XCTAssertEqual(answer(address), .refused(0), "\(address)")
        }
        XCTAssertEqual(answer([8, 1, 2, 3], port: 0), .refused(0))
        let error = Int32(kDNSServiceErr_NATPortMappingUnsupported)
        XCTAssertEqual(answer([8, 1, 2, 3], error: error), .refused(error))
    }

    private let sdp = ["v=0", "m=video 9 UDP/TLS/RTP/SAVPF 96", "a=candidate:1 1 UDP 2122317823 192.168.1.5 5000 typ host",
                       "a=candidate:2 1 UDP 1686109951 8.1.2.3 5000 typ srflx raddr 0.0.0.0 rport 0", "a=end-of-candidates", ""]
        .joined(separator: "\r\n")

    func testAddsTheAddressOnce() {
        let added = LiveCandidates.adding(.init(host: "8.1.2.3", port: 4000), to: sdp)
        let lines = added.components(separatedBy: "\r\n")
        XCTAssertEqual(lines[4], "a=candidate:router 1 UDP 1694498559 8.1.2.3 4000 typ srflx raddr 0.0.0.0 rport 0")
        XCTAssertEqual(lines[5], "a=end-of-candidates")
        XCTAssertEqual(LiveCandidates.adding(.init(host: "8.1.2.3", port: 4000), to: added), added)
        XCTAssertEqual(LiveCandidates.adding(.init(host: "8.1.2.3", port: 5000), to: sdp), sdp)
        XCTAssertEqual(LiveCandidates.adding(.init(host: "8.1.2.3", port: 1), to: "v=0\r\n"), "v=0\r\n")
    }

    func testKindsNameNoAddress() {
        let more = sdp + "a=candidate:3 1 udp 1 ab-cd.local 1 typ host\r\na=candidate:4 1 udp 1 2001:db8::1 1 typ host\r\na=candidate:5 1 udp 1 1.1.1.1 1 typ 9.9.9.9\r\n"
        XCTAssertEqual(LiveCandidates.kinds(in: more), "host 4, srflx 4, host hidden, host 6, other 4")
        XCTAssertEqual(LiveCandidates.kinds(in: "v=0"), "none")
    }
}
