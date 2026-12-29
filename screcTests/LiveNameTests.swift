import CryptoKit
import XCTest

/// tools/live-e2e/names.mjs checks the page's side with the same file.
final class LiveNameTests: XCTestCase {
    private struct Samples: Decodable {
        let valid, invalid: [String]
        let name, topic, link: String
        let since: Int
        /// Made by the page's code.
        let claim: LiveNameClaim
    }

    private func samples() throws -> Samples {
        let url = LiveVectors.repository.appending(path: "screcTests/Fixtures/live-names.json")
        return try JSONDecoder().decode(Samples.self, from: Data(contentsOf: url))
    }

    func testRules() throws {
        for name in try samples().valid { XCTAssertNil(LiveName.problem(LiveName.cleaned(name)), name) }
        for name in try samples().invalid { XCTAssertNotNil(LiveName.problem(LiveName.cleaned(name)), name) }
    }

    func testReadsThePagesClaim() throws {
        let samples = try samples(), secrets = LiveName.Secrets(samples.name)
        XCTAssertEqual(secrets.topic, samples.topic)
        XCTAssertTrue(samples.claim.isGenuine(for: secrets))
        let content = try XCTUnwrap(samples.claim.open(secrets))
        XCTAssertEqual(content.link.fragment, samples.link)
        XCTAssertEqual(content.since, samples.since)
        XCTAssertFalse(samples.claim.isGenuine(for: LiveName.Secrets("another")))
    }

    func testClaimAndGivingUp() throws {
        let secrets = LiveName.Secrets("zoe"), key = NostrKey(), link = LiveHostKeys(kind: .permanent).link
        let claim = try LiveNameClaim(secrets, link: link, since: 5, at: 10, key: key)
        XCTAssertTrue(claim.isGenuine(for: secrets))
        XCTAssertEqual(claim.open(secrets)?.link.fragment, link.fragment)
        let end = try LiveNameClaim(secrets, link: nil, since: 5, at: 11, key: key)
        XCTAssertTrue(end.isGenuine(for: secrets))
        XCTAssertNil(end.open(secrets))
        // Not for a link of one recording.
        let other = try LiveNameClaim(secrets, link: LiveHostKeys(kind: .recording).link, since: 5, at: 10, key: key)
        XCTAssertNil(other.open(secrets))
    }
}
