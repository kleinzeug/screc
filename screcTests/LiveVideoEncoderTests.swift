import XCTest

final class LiveVideoEncoderTests: XCTestCase {
    func testStreamSize() {
        func size(_ width: Int, _ height: Int) -> [Int] {
            let size = LiveVideoEncoder.streamSize(width: width, height: height)
            return [size.width, size.height]
        }
        XCTAssertEqual(size(1280, 720), [1280, 720])
        XCTAssertEqual(size(4096, 2304), [4096, 2304])
        XCTAssertEqual(size(5120, 2880), [4096, 2304])
        XCTAssertEqual(size(2880, 5120), [2304, 4096])
        XCTAssertEqual(size(4000, 4000), [3072, 3072])
        for (width, height) in [(6016, 3384), (7680, 4320), (5120, 1440), (3999, 3001)] {
            let size = size(width, height)
            XCTAssertLessThanOrEqual(size.max()!, 4096)
            XCTAssertLessThanOrEqual(size[0] * size[1], 4096 * 2304)
            XCTAssertEqual(size.map { $0 % 2 }, [0, 0])
            XCTAssertEqual(Double(size[0]) / Double(size[1]), Double(width) / Double(height),
                           accuracy: 0.01)
        }
    }
}
