import AppKit
import XCTest

final class RegionPressTests: XCTestCase {
    private let crop = NSRect(x: 100, y: 100, width: 400, height: 300)
    private let outside = NSPoint(x: 700, y: 700)

    private func decide(_ point: NSPoint, crop: NSRect?, exists: Bool? = nil,
                        shift: Bool = false, overPanel: Bool = false) -> RegionPress {
        RegionPress.decide(at: point, selection: crop,
                           selectionExists: exists ?? (crop != nil),
                           shift: shift, overPanel: overPanel)
    }

    func testOutsideAnExistingCropDoesNothing() {
        XCTAssertEqual(decide(outside, crop: crop), .ignore)
    }

    func testShiftOutsideDrawsANewOne() {
        XCTAssertEqual(decide(outside, crop: crop, shift: true), .create)
    }

    func testWithoutAnyCropPlainPressCreates() {
        XCTAssertEqual(decide(outside, crop: nil), .create)
        XCTAssertEqual(decide(outside, crop: nil, shift: true), .create)
    }

    func testCropOnAnotherScreenCounts() {
        XCTAssertEqual(decide(outside, crop: nil, exists: true), .ignore)
        XCTAssertEqual(decide(outside, crop: nil, exists: true, shift: true), .create)
    }

    /// ⇧ on the crop itself is the aspect lock, not a new selection.
    func testPressOnTheCropAdjustsItWithOrWithoutShift() {
        let centre = NSPoint(x: 300, y: 250), corner = NSPoint(x: 500, y: 400)
        for shift in [false, true] {
            XCTAssertEqual(decide(centre, crop: crop, shift: shift), .adjust(.move))
            XCTAssertEqual(decide(corner, crop: crop, shift: shift),
                           .adjust(.resize(ex: 1, ey: 1)))
        }
    }

    /// The panel can be parked inside the crop, so it wins over everything.
    func testPanelAlwaysWins() {
        XCTAssertEqual(decide(NSPoint(x: 300, y: 120), crop: crop, overPanel: true), .ignore)
        XCTAssertEqual(decide(outside, crop: crop, shift: true, overPanel: true), .ignore)
    }

    func testAClickIsNotADrag() {
        XCTAssertFalse(RegionPress.isDrag(from: outside, to: NSPoint(x: 702, y: 699)))
        XCTAssertTrue(RegionPress.isDrag(from: outside, to: NSPoint(x: 700, y: 706)))
    }
}
