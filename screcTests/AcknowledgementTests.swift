import XCTest

/// If this fails, run tools/acknowledgements.py.
final class AcknowledgementTests: XCTestCase {
    private let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private var all: [Acknowledgement] {
        Acknowledgement.load(from: root.appending(path: "screc/Resources/Acknowledgements.json"))
    }

    private func text(_ path: String) throws -> String {
        try String(contentsOf: root.appending(path: path), encoding: .utf8)
    }

    func testEveryVendoredComponentIsThereWithItsLicence() throws {
        let vendor = "Packages/ScrecRTC/Vendor"
        let lines = try text("\(vendor)/VERSIONS").split(separator: "\n").filter { !$0.hasPrefix("#") }
        XCTAssertEqual(lines.count, 7)
        for line in lines {
            let fields = line.split(separator: "|").map(String.init)
            let entry = try XCTUnwrap(all.first { $0.source.path().hasSuffix("/tree/\(fields[2])") }, fields[0])
            let licence = try text("\(vendor)/\(fields[0])/LICENSE")
            XCTAssertTrue(licence.contains(entry.text), fields[0])
            XCTAssertGreaterThan(entry.text.count, 1000)
        }
    }

    func testThePinnedPackagesAreCurrent() throws {
        let project = try text("project.yml")
        for name in ["KeyboardShortcuts", "MCP Swift SDK"] {
            let entry = try XCTUnwrap(all.first { $0.name == name })
            let repository = entry.source.path().split(separator: "/").prefix(2).joined(separator: "/")
            let pin = try XCTUnwrap(project.range(of: "url: https://github.com/\(repository)\n"))
            XCTAssertTrue(project[pin.upperBound...].prefix(300).contains("exactVersion: \(entry.version)\n"), name)
        }
    }

    func testAllCanBeShown() {
        XCTAssertEqual(all.count, 14)
        XCTAssertEqual(Set(all.map(\.name)).count, all.count)
        XCTAssertTrue(all.allSatisfy { $0.source.scheme == "https" && $0.source.host() == "github.com" })
    }
}
