import XCTest

final class SettingsHistoryTests: XCTestCase {
    private func config(width: Int?, fps: Int = 30,
                        format: RecordingConfig.Format = .mp4) -> RecordingConfig {
        var c = RecordingConfig()
        c.format = format
        c.maxWidth = width
        c.maxHeight = width
        c.maxFPS = fps
        return c
    }

    func testMostRecentGoesFirst() {
        let a = config(width: 800), b = config(width: 1280)
        let list = SettingsHistory.merged(SettingsHistory.merged([], adding: a), adding: b)
        XCTAssertEqual(list, [b, a])
    }

    /// The whole point of the feature: alternating between two configs must
    /// keep both at the top rather than filling the list with copies.
    func testRecallBubblesInsteadOfDuplicating() {
        let a = config(width: 800), b = config(width: 1280)
        var list = SettingsHistory.merged([], adding: a)
        list = SettingsHistory.merged(list, adding: b)
        list = SettingsHistory.merged(list, adding: a)
        XCTAssertEqual(list, [a, b])
    }

    func testOldestFallsOffTheEnd() {
        var list: [RecordingConfig] = []
        let configs = (1...SettingsHistory.limit + 2).map { config(width: $0 * 100) }
        for c in configs { list = SettingsHistory.merged(list, adding: c) }
        XCTAssertEqual(list.count, SettingsHistory.limit)
        XCTAssertEqual(list.first, configs.last)
        XCTAssertFalse(list.contains(configs[0]))
    }

    func testMenuIsNeverEmpty() {
        let current = config(width: 800)
        XCTAssertEqual(SettingsHistory.menuEntries([], current: current), [current])
    }

    /// Recording or applying decides the order; merely being current does not.
    func testMenuKeepsHistoryOrderWhenCurrentIsListed() {
        let a = config(width: 800), b = config(width: 1280)
        XCTAssertEqual(SettingsHistory.menuEntries([a, b], current: b), [a, b])
    }

    func testMenuListsAnUnrememberedCurrentWithinTheLimit() {
        let history = (1...SettingsHistory.limit).map { config(width: $0 * 100) }
        let current = config(width: 1337)
        let list = SettingsHistory.menuEntries(history, current: current)
        XCTAssertEqual(list.first, current)
        XCTAssertEqual(list.count, SettingsHistory.limit)
    }

    func testSummaryNamesCodecSizeAndRate() {
        XCTAssertEqual(SettingsHistory.summary(for: config(width: 1920)),
                       "H.264 · 1920 px · 30 fps · 1200 kbps")
    }

    /// Bitrate is not a GIF concept, so it stays out of the summary.
    func testGIFSummaryOmitsBitrate() {
        let summary = SettingsHistory.summary(for: config(width: 640, fps: 12, format: .gif))
        XCTAssertEqual(summary, "GIF · 640 px · 12 fps")
    }

    func testUncappedReadsAsNative() {
        XCTAssertTrue(SettingsHistory.summary(for: config(width: nil)).contains("native"))
    }

    func testBuiltinPresetsAreNamed() {
        XCTAssertEqual(SettingsHistory.name(for: .mediumMP4), "Medium MP4")
        XCTAssertEqual(SettingsHistory.name(for: .gif), "GIF Medium")
    }

    func testUnmatchedConfigReadsAsCustom() {
        XCTAssertEqual(SettingsHistory.name(for: config(width: 1337)), "Custom")
    }
}
