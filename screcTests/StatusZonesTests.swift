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
        XCTAssertEqual(order(.init(link: .ready)), [.link])
        XCTAssertEqual(order(.init(link: .copied)), [.link])
        XCTAssertEqual(order(.init(link: .unreachable)), [.link])
        XCTAssertEqual(order(.init(viewers: 2, link: .ready)), [.viewers, .link])
        XCTAssertEqual(order(.init(waiting: 1, link: .ready)), [.viewers, .link])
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
        XCTAssertEqual(Zones.number(100), "99")
        XCTAssertEqual(Zones(link: .ready).width, Zones(link: .copied).width)
        XCTAssertEqual(Zones(agent: .question).width, Zones(agent: .watching).width)
    }

    func testTheTitleIsAsWideAsTheZones() throws {
        let zones = Zones(viewers: 2, waiting: 1, link: .ready, agent: .watching)
        XCTAssertEqual(try XCTUnwrap(zones.title).size().width, zones.width, accuracy: 0.01)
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
