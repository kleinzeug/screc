import XCTest

final class RecordingConfigTests: XCTestCase {
    func testRingLengthSurvivesARoundTrip() throws {
        var config = RecordingConfig.mediumMP4
        config.ringSeconds = 300
        let decoded = try JSONDecoder().decode(RecordingConfig.self,
                                               from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded, config)
    }

    func testOlderConfigsHaveNoRing() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(RecordingConfig.smallMP4)) as? [String: Any])
        object["ringSeconds"] = nil
        let data = try JSONSerialization.data(withJSONObject: object)
        XCTAssertEqual(try JSONDecoder().decode(RecordingConfig.self, from: data), .smallMP4)
        object["ringSeconds"] = 1_000_000
        let absurd = try JSONSerialization.data(withJSONObject: object)
        XCTAssertEqual(try JSONDecoder().decode(RecordingConfig.self, from: absurd).ringSeconds,
                       RecordingConfig.maxRingSeconds)
    }

    func testTheRingDoesNotChangeThePresetName() {
        var config = RecordingConfig.mediumMP4
        config.ringSeconds = 300
        XCTAssertNotEqual(config, .mediumMP4)
        XCTAssertEqual(SettingsHistory.name(for: config), "Medium MP4")
        XCTAssertEqual(SettingsHistory.summary(for: config),
                       "H.264 · 1920 px · 30 fps · 3000 kbps · last 5 min")
        config.ringSeconds = 30
        XCTAssertTrue(SettingsHistory.summary(for: config).hasSuffix("last 30 s"))
    }

    func testDiskEstimate() {
        var config = RecordingConfig.mediumMP4 // 3000 + 128 kbit/s, 4 s chunks
        XCTAssertEqual(config.ringBytes, 0)
        config.ringSeconds = 300
        XCTAssertEqual(config.ringBytes, 304 * 3_128_000 / 8)
    }
}
