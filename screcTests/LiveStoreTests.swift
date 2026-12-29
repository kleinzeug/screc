import CryptoKit
import XCTest

final class LiveStoreTests: XCTestCase {
    private var folder: URL!
    private var file: URL { folder.appending(path: "screc/live.json") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func mode() throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    }

    func testReadingLeavesNoFile() {
        XCTAssertEqual(LiveStore(file: file).contents, .init())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testTheLinkStaysUntilItIsReset() throws {
        var store = LiveStore(file: file)
        let link = store.permanentLink().link.url
        XCTAssertEqual(store.permanentLink().link.url, link)
        XCTAssertEqual(try mode(), 0o600)

        var again = LiveStore(file: file)
        XCTAssertEqual(again.permanentLink().link.url, link)
        again.remember([VisitorKey(P256.KeyAgreement.PrivateKey().publicKey): "Zoe"])
        let new = again.resetLink().link.url
        XCTAssertNotEqual(new, link)
        var last = LiveStore(file: file)
        XCTAssertEqual(last.permanentLink().link.url, new)
        XCTAssertTrue(last.remembered.isEmpty, "whoever knew the old link has to ask again")
        XCTAssertEqual(try mode(), 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path),
                       ["live.json"], "nothing temporary left over")
    }

    func testRemembersVisitorsAndTURN() throws {
        let visitors = [VisitorKey(P256.KeyAgreement.PrivateKey().publicKey): "Zoe",
                        VisitorKey(P256.KeyAgreement.PrivateKey().publicKey): "Ümit"]
        let turn = LiveStore.TURN(host: "turn.example.com", port: 3478, user: "u", password: "p", isShared: true)
        var store = LiveStore(file: file)
        store.remember(visitors)
        store.update { $0.turn = turn }
        XCTAssertEqual(LiveStore(file: file).remembered, visitors)
        XCTAssertEqual(LiveStore(file: file).contents.turn, turn)
        store.remember([:])
        XCTAssertEqual(LiveStore(file: file).remembered, [:])
        XCTAssertEqual(LiveStore(file: file).contents.turn, turn)
    }

    func testADamagedFileIsSetAside() throws {
        var store = LiveStore(file: file)
        _ = store.permanentLink()
        for damaged in ["", "{", "[]", #"{"remembered":3}"#] {
            try Data(damaged.utf8).write(to: file)
            var fresh = LiveStore(file: file)
            XCTAssertEqual(fresh.contents, .init())
            XCTAssertEqual(try String(contentsOf: file.appendingPathExtension("damaged"), encoding: .utf8), damaged)
            _ = fresh.permanentLink()
            XCTAssertEqual(LiveStore(file: file).contents, fresh.contents)
        }
    }

    func testAnUnusableKeyMakesANewLink() throws {
        var store = LiveStore(file: file)
        let old = store.permanentLink().link.url
        store.update { $0.link?.privateKey = Data([1, 2, 3]) }
        XCTAssertNotEqual(store.permanentLink().link.url, old)
    }
}
