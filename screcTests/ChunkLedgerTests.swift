import CoreMedia
import XCTest

final class ChunkLedgerTests: XCTestCase {
    private func seconds(_ value: Int) -> CMTime { CMTime(value: CMTimeValue(value), timescale: 1) }

    /// Closes `count` chunks of `length` seconds; returns what was evicted.
    @discardableResult
    private func fill(_ ledger: inout ChunkLedger, count: Int, length: Int = 4) -> [Int] {
        var evicted: [Int] = []
        for _ in 0..<count {
            let start = ledger.open(at: .zero).start
            evicted += ledger.close(at: CMTimeAdd(start, seconds(length)))
        }
        return evicted
    }

    func testRingKeepsJustEnoughForAFullClip() {
        var ledger = ChunkLedger(ringSeconds: 10)
        let evicted = fill(&ledger, count: 25) // 100 s in 4 s chunks
        // 10 s back from 100 is inside [88, 92).
        XCTAssertEqual(ledger.chunks.first?.start, seconds(88))
        XCTAssertEqual(ledger.chunks.count, 3)
        XCTAssertEqual(evicted, Array(0..<22))
    }

    func testRingClipReachesBackAtLeastItsLength() {
        for length in 1...7 {
            var ledger = ChunkLedger(ringSeconds: 10)
            fill(&ledger, count: 30, length: length)
            let clip = ledger.takeClip()
            let duration = CMTimeSubtract(clip.last!.end!, clip.first!.start).seconds
            XCTAssertGreaterThanOrEqual(duration, 10)
            XCTAssertLessThan(duration, 10 + Double(length))
        }
    }

    func testRingClipBeforeTheRingIsFull() {
        var ledger = ChunkLedger(ringSeconds: 60)
        fill(&ledger, count: 3)
        XCTAssertEqual(ledger.takeClip().map(\.id), [0, 1, 2])
    }

    func testRingClipsMayOverlap() {
        var ledger = ChunkLedger(ringSeconds: 60)
        fill(&ledger, count: 3)
        _ = ledger.takeClip()
        fill(&ledger, count: 1)
        XCTAssertEqual(ledger.takeClip().map(\.id), [0, 1, 2, 3])
    }

    func testChunksOfARunningSaveOutliveTheirEviction() {
        var ledger = ChunkLedger(ringSeconds: 8)
        fill(&ledger, count: 2)
        let clip = ledger.takeClip().map(\.id)
        let evicted = fill(&ledger, count: 5)
        XCTAssertEqual(evicted, [2, 3, 4])
        XCTAssertTrue(ledger.chunks.map(\.id).starts(with: clip))
        // Not part of a later clip, though.
        XCTAssertFalse(ledger.takeClip().map(\.id).contains(0))
        XCTAssertEqual(ledger.release(clip), clip)
    }

    func testPartsNeitherOverlapNorLeaveAGap() {
        var ledger = ChunkLedger(ringSeconds: 0)
        var parts: [[ChunkLedger.Chunk]] = []
        for length in [5, 1, 9] {
            fill(&ledger, count: 1, length: length)
            parts.append(ledger.takeClip())
        }
        XCTAssertEqual(parts.first?.first?.start, .zero)
        for (part, next) in zip(parts, parts.dropFirst()) {
            XCTAssertEqual(part.last?.end, next.first?.start)
        }
        XCTAssertEqual(parts.last?.last?.end, seconds(15))
    }

    func testNothingNewMeansNoPart() {
        var ledger = ChunkLedger(ringSeconds: 0)
        XCTAssertTrue(ledger.takeClip().isEmpty)
        fill(&ledger, count: 1)
        XCTAssertEqual(ledger.takeClip().count, 1)
        XCTAssertTrue(ledger.takeClip().isEmpty)
    }

    func testNormalModeNeverEvictsUnsavedFootage() {
        var ledger = ChunkLedger(ringSeconds: 0)
        XCTAssertEqual(fill(&ledger, count: 50), [])
        let part = ledger.takeClip().map(\.id)
        XCTAssertEqual(ledger.release(part), part)
        XCTAssertEqual(ledger.bytes, 0)
    }

    /// The first frame after a pause can come late; the chunk still begins
    /// where the previous one ended.
    func testChunksAlwaysTouch() {
        var ledger = ChunkLedger(ringSeconds: 0)
        _ = ledger.open(at: .zero)
        _ = ledger.close(at: seconds(3))
        XCTAssertEqual(ledger.open(at: seconds(4)).start, seconds(3))
    }
}
