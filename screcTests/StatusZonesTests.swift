import AppKit
import XCTest

final class StatusZonesTests: XCTestCase {
    private typealias Zones = StatusZones
    private let start: CGFloat = 10

    private func order(_ zones: Zones) -> [Zones.Zone] { zones.strip.map(\.zone) }

    func testNothingToShow() {
        XCTAssertEqual(Zones().width, 0)
        XCTAssertNil(Zones().title)
        for x: CGFloat in [-5, 0, 9.9, 10, 100] {
            XCTAssertEqual(Zones().zone(at: x, start: start), .main)
        }
    }

    func testWhatIsShownInEveryState() {
        XCTAssertEqual(order(.init(link: .ready)), [.viewers, .link], "also with nobody")
        XCTAssertEqual(order(.init(link: .copied)), [.viewers, .link])
        XCTAssertEqual(order(.init(link: .unreachable)), [.viewers, .link])
        XCTAssertEqual(order(.init(viewers: 2, link: .ready)), [.viewers, .link])
        XCTAssertEqual(order(.init(waiting: 1, link: .ready)), [.viewers, .link])
        XCTAssertEqual(order(.init(atDoor: 1, link: .ready)), [.viewers, .link])
        XCTAssertEqual(order(.init(viewers: 2, waiting: 1)), [], "not without a stream")
        XCTAssertEqual(order(.init(agent: .watching)), [.agent])
        XCTAssertEqual(order(.init(agent: .question)), [.agent])
        XCTAssertEqual(order(.init(viewers: 2, waiting: 1, link: .ready, agent: .watching)),
                       [.viewers, .link, .agent])
    }

    /// Every zone reaches exactly to the next one, and the main one starts
    /// right behind the last.
    func testEdges() {
        for viewers in [0, 1, 9, 10, 99] {
            for waiting in [0, 3] {
                for link in [nil, Zones.Link.ready, .copied, .unreachable] {
                    for agent in [nil, Zones.Agent.watching, .question] {
                        let zones = Zones(viewers: viewers, waiting: waiting, link: link, agent: agent)
                        var x = start
                        for (zone, width) in zones.strip {
                            XCTAssertGreaterThanOrEqual(width, 19)
                            XCTAssertEqual(zones.zone(at: x, start: start), zone)
                            XCTAssertEqual(zones.zone(at: x + width - 0.01, start: start), zone)
                            x += width
                        }
                        XCTAssertEqual(x, start + zones.width)
                        XCTAssertEqual(zones.zone(at: x, start: start), .main)
                        XCTAssertEqual(zones.zone(at: 10_000, start: start), .main)
                        XCTAssertEqual(zones.zone(at: 0, start: start), order(zones).first ?? .main)
                    }
                }
            }
        }
    }

    func testNumbersDoNotChangeTheWidth() {
        let widths = [1, 9, 10, 99, 100, 5000].map {
            Zones(viewers: $0, waiting: $0, link: .ready).width
        }
        XCTAssertEqual(Set(widths).count, 1)
        XCTAssertEqual(Zones(waiting: 1, link: .ready).width, Zones(waiting: 2, atDoor: 3, link: .ready).width)
        XCTAssertEqual(Zones(waiting: 1, link: .ready).width, Zones(atDoor: 1, link: .ready).width)
        XCTAssertEqual(Zones.number(100), "99")
        XCTAssertEqual(Zones(link: .ready).width, Zones(link: .copied).width)
        XCTAssertEqual(Zones(agent: .question).width, Zones(agent: .watching).width)
    }

    func testTheTitleIsAsWideAsTheZones() throws {
        let zones = Zones(viewers: 2, waiting: 1, link: .ready, agent: .watching)
        XCTAssertEqual(try XCTUnwrap(zones.title).size().width, zones.width, accuracy: 0.01)
    }

    func testTheCopyOfTheItemOnAnotherDisplay() {
        let left = NSRect(x: 0, y: 0, width: 1728, height: 1117)
        let right = NSRect(x: 1728, y: -200, width: 2560, height: 1440)
        let item = NSRect(x: 1200, y: 1080, width: 190, height: 37)
        func isCopy(_ window: NSRect, _ screens: [NSRect] = [left, right]) -> Bool {
            Zones.isCopy(window, of: item, screens: screens)
        }
        XCTAssertTrue(isCopy(NSRect(x: 3800, y: 1216, width: 190, height: 24)))
        XCTAssertFalse(isCopy(NSRect(x: 3800, y: 1216, width: 191, height: 24)), "another width")
        XCTAssertFalse(isCopy(NSRect(x: 3800, y: 1100, width: 190, height: 24)), "not at the top")
        XCTAssertFalse(isCopy(NSRect(x: 3800, y: 840, width: 190, height: 400)), "a tall window")
        XCTAssertFalse(isCopy(NSRect(x: 300, y: 1080, width: 190, height: 37)), "the same display")
        XCTAssertFalse(isCopy(NSRect(x: 3800, y: 1216, width: 190, height: 24), [left]))
    }

    /// The numbers are those of real clicks on macOS 27, which puts them all at
    /// the centre of the item.
    func testAClickIsWhereThePointerIs() throws {
        let window = NSRect(x: 1703, y: 1408, width: 129, height: 33)
        let centre = NSPoint(x: 64.5, y: 16.5)
        let zones = Zones(link: .ready)
        func zone(_ click: NSPoint, _ pointer: NSPoint) throws -> Zones.Zone {
            zones.zone(at: try XCTUnwrap(Zones.place(of: click, pointer: pointer, in: window)).x,
                       start: 10)
        }
        XCTAssertEqual(try zone(centre, NSPoint(x: 1723.92, y: 1430.17)), .viewers)
        XCTAssertEqual(try zone(centre, NSPoint(x: 1740, y: 1430.17)), .link)
        XCTAssertEqual(try zone(centre, NSPoint(x: 1804.19, y: 1428.06)), .main)
        XCTAssertEqual(try zone(centre, NSPoint(x: 1740, y: 1441)), .link, "the top of the screen")
        XCTAssertEqual(try zone(NSPoint(x: 40, y: 16.5), NSPoint(x: 1804, y: 1428)), .link,
                       "older systems say where it was")
        XCTAssertNil(Zones.place(of: centre, pointer: NSPoint(x: 900, y: 500), in: window),
                     "not a click of the mouse")
    }

    @MainActor
    func testAnElementCanBePressed() {
        var presses = 0
        let element = StatusZoneElement(label: "Codex is watching", help: "", frame: .zero,
                                        parent: NSView()) { presses += 1 }
        XCTAssertEqual(element.accessibilityLabel(), "Codex is watching")
        XCTAssertEqual(element.accessibilityRole(), .button)
        XCTAssertTrue(element.accessibilityPerformPress())
        XCTAssertEqual(presses, 1)
    }
}
