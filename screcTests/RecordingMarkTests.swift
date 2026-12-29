import XCTest

final class RecordingMarkTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private let zone = TimeZone(identifier: "Europe/Berlin")!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func file(_ name: String, created: Date = Date(),
                      quarantine: String? = nil) throws -> URL {
        let url = folder.appending(path: name)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8),
                                                     attributes: [.creationDate: created]))
        if let quarantine {
            XCTAssertEqual(setxattr(url.path, "com.apple.quarantine", quarantine,
                                    quarantine.utf8.count, 0, 0), 0)
        }
        return url
    }

    private func isRecording(_ url: URL, since: Date = .distantFuture) -> Bool {
        RecordingMark.isRecording(url, since: since, timeZone: zone)
    }

    func testTheMarkStaysWithTheFileAndNotWithItsPlace() throws {
        let url = try file("a.mp4")
        XCTAssertFalse(isRecording(url))
        RecordingMark.set(on: url)
        XCTAssertTrue(isRecording(url))
        let moved = folder.appending(path: "holiday.mp4")
        try FileManager.default.moveItem(at: url, to: moved)
        XCTAssertTrue(isRecording(moved))
        XCTAssertFalse(isRecording(try file("a.mp4")), "another file in its place")
        XCTAssertFalse(isRecording(folder.appending(path: "gone.mp4")))
    }

    func testLinksAndFoldersAreNone() throws {
        let url = try file("a.mp4")
        RecordingMark.set(on: url)
        let link = folder.appending(path: "link.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertFalse(isRecording(link))
        let directory = folder.appending(path: "folder.mp4")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        RecordingMark.set(on: directory)
        XCTAssertFalse(isRecording(directory))
    }

    func testMoviesOfTheSandboxedAppFromBefore() throws {
        XCTAssertTrue(isRecording(try file("a.mp4", quarantine: "0086;6b335d55;screc;")))
        for other in ["0086;6b335d55;Safari;", "0086;6b335d55;screcorder;", "0083;6b335d55;;screc", ""] {
            XCTAssertFalse(isRecording(try file("b.mp4", quarantine: other)), other)
        }
        // Can have been made from any video.
        XCTAssertFalse(isRecording(try file("a.gif", quarantine: "0086;6b335d55;screc;")))
    }

    /// Only the mark counts for what came later.
    func testTheOldSignsDoNotCountForNewFiles() throws {
        let began = Date(timeIntervalSince1970: 1_785_319_200)
        let url = try file("screc-20260729-120000.mp4", created: began,
                           quarantine: "0086;6b335d55;screc;")
        XCTAssertTrue(isRecording(url, since: began + 1))
        XCTAssertFalse(isRecording(url, since: began - 1))
        RecordingMark.set(on: url)
        XCTAssertTrue(isRecording(url, since: began - 1))
    }

    func testStandardNamesFromBefore() throws {
        // 2026-07-29 12:00:00 in Berlin.
        let began = Date(timeIntervalSince1970: 1_785_319_200)
        for name in ["screc-20260729-120000.mp4", "screc-20260729-120000-2.gif"] {
            for later in [0.0, 5.0, 7200.0] {
                XCTAssertTrue(isRecording(try file(name, created: began + later)), name)
            }
            for wrong in [-3600.0, 90000.0] {
                XCTAssertFalse(isRecording(try file(name, created: began + wrong)), name)
            }
        }
        for name in ["screc-20260729-120000-copy.mp4", "xscrec-20260729-120000.mp4", "screc.mp4",
                     "screc-20261329-120000.mp4", "screc-20260729.mp4", "Movie 20260729-120000.mp4"] {
            XCTAssertFalse(isRecording(try file(name, created: began)), name)
        }
    }
}
