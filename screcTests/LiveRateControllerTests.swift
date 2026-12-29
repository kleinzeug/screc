import XCTest

/// Runs the controller against a small model of a link. A recorded trace would prove
/// nothing, since the browser's estimate depends on what the controller sends.
final class LiveRateControllerTests: XCTestCase {
    private typealias Controller = LiveRateController<String>

    /// A bottleneck with a 300 ms queue, and the part of Chrome's estimator that matters
    /// here. The spike's logs show the first estimate after half a second, well below
    /// what is sent, and then +8 % per second. When the queue grows it cuts to 85 % of
    /// what arrives. It is never above 1.5 × what arrives; Chrome only stops climbing
    /// there, while this one sinks along, which is harder on the controller.
    private struct Link {
        var capacity: Double
        private var queue = 0.0
        private var estimate: Double?
        private var received: [Double] = []
        private var sent: [Double] = []
        private var lastCut = -1.0
        private var reported = 0.0
        private var lastReport = -1.0

        init(capacity: Double) { self.capacity = capacity }

        static let step = 0.05

        /// Returns a report if the browser would send one now.
        mutating func advance(sending rate: Double, at now: Double) -> Double? {
            let before = queue
            let arriving = min(capacity, rate + queue / Self.step)
            queue = max(0, queue + (rate - capacity) * Self.step)
            queue = min(queue, capacity * 0.3)
            received = (received + [arriving]).suffix(10)
            sent = (sent + [rate]).suffix(6)
            let throughput = received.reduce(0, +) / Double(received.count)

            guard var estimate else {
                if received.count == 10 { estimate = 0.4 * throughput }
                return estimate
            }
            if queue > capacity * 0.05, queue >= before {
                if now - lastCut > 0.3 { estimate = min(estimate, 0.85 * throughput); lastCut = now }
            } else if queue == 0 {
                estimate *= 1 + 0.08 * Self.step
            }
            estimate = min(estimate, 1.5 * throughput + 10_000)
            self.estimate = estimate
            guard now - lastReport >= 0.2 || estimate < reported * 0.97 else { return nil }
            lastReport = now
            reported = estimate
            return estimate
        }

        var sending: Double { sent.reduce(0, +) / Double(sent.count) }
    }

    private struct Simulation {
        var controller = Controller(maximum: 4_000_000)
        var links: [String: Link] = [:]
        /// The share of the target the encoder uses: little on a still screen.
        var activity = 1.0
        private(set) var now = 0.0
        private var steps = 0

        mutating func join(_ viewer: String, capacity: Double) {
            links[viewer] = Link(capacity: capacity)
            controller.join(viewer, at: now)
        }

        mutating func run(_ seconds: Double, _ each: (Double, Controller) -> Void = { _, _ in }) {
            for _ in 0..<Int((seconds / Link.step).rounded()) {
                steps += 1
                now = Double(steps) * Link.step
                for viewer in links.keys.sorted() {
                    let share = switch controller.tier(of: viewer) {
                    case .full: 1.0
                    case .half: 0.5
                    case .keyframes: 0.05
                    }
                    let rate = controller.target * activity * share
                    if let estimate = links[viewer]!.advance(sending: rate, at: now) {
                        controller.estimate(estimate, sending: links[viewer]!.sending, from: viewer,
                                            at: now)
                    }
                }
                if steps % 20 == 0 { controller.tick(at: now) }
                each(now, controller)
            }
        }
    }

    func testFollowsASlowdownAndRecovers() {
        // Exactly what the full bitrate needs, and with some room.
        for capacity in [4_000_000.0, 6_000_000] {
            // The outcome must not depend on where in its cycle the controller is.
            for slowFor in stride(from: 5.0, through: 20, by: 0.5) {
                checkSlowdown(capacity: capacity, slowFor: slowFor)
            }
        }
    }

    private func checkSlowdown(capacity: Double, slowFor: Double) {
        var simulation = Simulation()
        simulation.join("a", capacity: capacity)
        simulation.run(10)
        XCTAssertEqual(simulation.controller.target, 4_000_000)

        simulation.links["a"]!.capacity = 1_500_000
        let slowed = simulation.now
        var reached: Double?, sum = 0.0, samples = 0.0
        simulation.run(slowFor) { now, controller in
            if reached == nil, controller.target <= 1_600_000 { reached = now - slowed }
            if now - slowed > 2 { sum += controller.target; samples += 1 }
        }
        XCTAssertLessThanOrEqual(reached ?? .infinity, 2, "slow for \(slowFor) s")
        XCTAssertLessThan(sum / samples, 1_600_000, "slow for \(slowFor) s")
        XCTAssertGreaterThan(sum / samples, 1_000_000, "slow for \(slowFor) s")

        simulation.links["a"]!.capacity = capacity
        let restored = simulation.now
        var back: Double?
        simulation.run(20) { now, controller in
            if back == nil, controller.target >= 3_800_000 { back = now - restored }
        }
        XCTAssertLessThanOrEqual(back ?? .infinity, 20, "slow for \(slowFor) s")
    }

    func testSteadyEstimateNeverLowersTheTarget() {
        var controller = Controller(maximum: 4_000_000)
        controller.join("a", at: 0)
        for second in 1...120 {
            let wobble = second % 2 == 0 ? 1.02 : 1.06
            controller.estimate(4_000_000 * wobble, sending: 4_000_000, from: "a",
                                at: Double(second))
            controller.tick(at: Double(second))
            XCTAssertEqual(controller.target, 4_000_000)
        }
    }

    /// Chrome's estimate starts low and climbs. That is not congestion.
    func testRampUpAtTheStartIsNoFall() {
        var simulation = Simulation()
        simulation.join("a", capacity: 20_000_000)
        simulation.run(30) { _, controller in XCTAssertEqual(controller.target, 4_000_000) }
    }

    func testStillScreenDoesNotLowerTheTarget() {
        var simulation = Simulation()
        simulation.join("a", capacity: 6_000_000)
        simulation.run(10)
        simulation.activity = 0.02
        simulation.run(60) { _, controller in XCTAssertEqual(controller.target, 4_000_000) }
        simulation.activity = 1
        simulation.run(10)
        XCTAssertEqual(simulation.controller.target, 4_000_000)
    }

    func testSlowdownDuringAStillScreenIsNoticedOnceThingsMove() {
        var simulation = Simulation()
        simulation.join("a", capacity: 6_000_000)
        simulation.run(10)
        simulation.activity = 0.02
        simulation.links["a"]!.capacity = 1_000_000
        simulation.run(20)
        simulation.activity = 1
        simulation.run(5)
        XCTAssertLessThan(simulation.controller.target, 1_100_000)
    }

    /// Its estimate never falls, since it was never high.
    func testALinkTooSlowFromTheStart() {
        var simulation = Simulation()
        simulation.join("a", capacity: 1_000_000)
        simulation.run(5)
        XCTAssertLessThan(simulation.controller.target, 1_100_000)
        simulation.run(60) { _, controller in XCTAssertLessThan(controller.target, 1_500_000) }
    }

    func testASlideInSmallStepsCounts() {
        var controller = Controller(maximum: 4_000_000)
        controller.join("a", at: 0)
        var estimate = 4_000_000.0
        for step in 1...10 {
            controller.estimate(estimate, sending: 4_000_000, from: "a", at: Double(step) * 0.5)
            estimate *= 0.95
        }
        XCTAssertLessThan(controller.target, 2_800_000)
    }

    func testLossAndTheCongestedFlagCount() {
        var controller = Controller(maximum: 4_000_000)
        controller.join("a", at: 0)
        controller.loss(0.2, from: "a", at: 1)
        controller.loss(0.05, from: "a", at: 2)
        controller.loss(0.2, from: "a", at: 3)
        controller.loss(0.2, from: "a", at: 4.9)
        XCTAssertEqual(controller.target, 4_000_000, "not for 2 s in a row")
        controller.loss(0.2, from: "a", at: 5)
        XCTAssertEqual(controller.target, 3_400_000, accuracy: 1)

        controller.congested("a", at: 6)
        XCTAssertEqual(controller.target, 3_400_000, accuracy: 1, "one per 2 s")
        controller.congested("a", at: 7)
        XCTAssertEqual(controller.target, 2_890_000, accuracy: 1)
        controller.congested("nobody", at: 9)
        XCTAssertEqual(controller.target, 2_890_000, accuracy: 1)
    }

    func testStaysWithinItsBounds() {
        for maximum in [4_000_000.0, 200_000] {
            var controller = Controller(maximum: maximum)
            controller.join("a", at: 0)
            for step in 1...100 { controller.congested("a", at: Double(step) * 2) }
            XCTAssertEqual(controller.target, min(300_000, maximum), "the floor")
            for step in 201...400 { controller.tick(at: Double(step)) }
            XCTAssertEqual(controller.target, maximum)
        }
    }

    // MARK: Less than the lowest bitrate

    func testASingleViewerFarTooSlowGetsKeyframes() {
        for capacity in [40_000.0, 80_000, 120_000] {
            for fromTheStart in [true, false] {
                var simulation = Simulation()
                simulation.join("a", capacity: fromTheStart ? capacity : 6_000_000)
                if !fromTheStart {
                    simulation.run(10)
                    simulation.links["a"]!.capacity = capacity
                }
                let slowed = simulation.now
                var told: Double?, slow = 0.0, all = 0.0
                simulation.run(90) { now, controller in
                    let isTold = controller.tier(of: "a") == .keyframes
                    if told == nil, isTold { told = now - slowed }
                    if told != nil { all += 1; slow += isTold ? 1 : 0 }
                }
                XCTAssertLessThan(told ?? .infinity, 15, "\(capacity)")
                XCTAssertGreaterThan(slow / all, 0.6, "\(capacity)")

                simulation.links["a"]!.capacity = 6_000_000
                simulation.run(60)
                XCTAssertEqual(simulation.controller.tier(of: "a"), .full, "\(capacity)")
                XCTAssertEqual(simulation.controller.target, 4_000_000, "\(capacity)")
            }
        }
    }

    /// Slow, but it carries the lowest bitrate.
    func testASingleViewerWithJustEnoughKeepsAllFrames() {
        for capacity in [450_000.0, 600_000, 1_000_000] {
            var simulation = Simulation()
            simulation.join("a", capacity: capacity)
            simulation.run(120) { _, controller in
                XCTAssertEqual(controller.tier(of: "a"), .full, "\(capacity)")
            }
        }
    }

    func testAStillScreenOrAPauseIsNotTooSlow() {
        for capacity in [450_000.0, 1_000_000, 6_000_000] {
            for activity in [0.0, 0.02] {
                var simulation = Simulation()
                simulation.join("a", capacity: capacity)
                for _ in 0..<6 {
                    simulation.activity = 1
                    simulation.run(6) { XCTAssertEqual($1.tier(of: "a"), .full, "\(capacity)") }
                    simulation.activity = activity
                    simulation.run(15) { XCTAssertEqual($1.tier(of: "a"), .full, "\(capacity)") }
                }
            }
        }
    }

    /// Somebody faster joins one who gets keyframes only, and leaves again.
    func testAFasterViewerIsNotHeldBackByOneFarTooSlow() {
        var simulation = Simulation()
        simulation.join("slow", capacity: 60_000)
        simulation.run(30)
        XCTAssertEqual(simulation.controller.target, 300_000)
        simulation.join("fast", capacity: 6_000_000)
        simulation.run(30) { _, controller in XCTAssertEqual(controller.target, 4_000_000) }
        simulation.links["fast"] = nil
        simulation.controller.leave("fast", at: simulation.now)
        XCTAssertEqual(simulation.controller.target, 300_000)
        XCTAssertNotEqual(simulation.controller.tier(of: "slow"), .full)
    }

    // MARK: Several viewers

    func testOneVerySlowViewerDoesNotDragTheOthersDown() {
        for capacity in [300_000.0, 500_000, 800_000, 1_200_000, 1_500_000] {
            var simulation = Simulation()
            simulation.join("a", capacity: 6_000_000)
            simulation.join("b", capacity: 6_000_000)
            simulation.run(10)
            simulation.join("slow", capacity: capacity)
            var lowest = Double.infinity, leftBehindAfter: Double?, tiers = Set<Controller.Tier>()
            simulation.run(120) { now, controller in
                lowest = min(lowest, controller.target)
                tiers.insert(controller.tier(of: "slow"))
                if leftBehindAfter == nil, controller.tier(of: "slow") != .full {
                    leftBehindAfter = now - 10
                }
                XCTAssertEqual(controller.tier(of: "a"), .full)
                XCTAssertEqual(controller.tier(of: "b"), .full)
            }
            XCTAssertEqual(lowest, 4_000_000, "from the moment of joining, \(capacity)")
            XCTAssertLessThan(leftBehindAfter ?? .infinity, 5, "\(capacity)")
            XCTAssertTrue(tiers.contains(.keyframes), "half the frames are too much, \(capacity)")
        }
    }

    /// With nobody else watching, a new viewer counts at once.
    func testTwoSlowNewcomersCount() {
        var simulation = Simulation()
        for viewer in ["a", "b"] { simulation.join(viewer, capacity: 1_000_000) }
        simulation.run(4.9)
        XCTAssertLessThan(simulation.controller.target, 2_100_000)
    }

    /// Half the frames are half the bitrate. That fits a viewer left behind only when
    /// somebody else keeps the shared target well below the median.
    func testAViewerGetsHalfTheFramesIfTheyFit() {
        var controller = Controller(maximum: 4_000_000)
        for viewer in ["a", "b", "c", "d", "e"] { controller.join(viewer, at: 0) }
        controller.estimate(4_000_000, sending: 4_000_000, from: "d", at: 6)
        controller.estimate(2_400_000, sending: 4_000_000, from: "d", at: 7)
        XCTAssertEqual(controller.target, 2_400_000)
        controller.estimate(2_400_000, sending: 2_400_000, from: "c", at: 7)
        controller.estimate(1_300_000, sending: 2_400_000, from: "c", at: 8)
        XCTAssertEqual(controller.tier(of: "c"), .half)
        XCTAssertEqual(controller.target, 2_400_000)
        // Everything it is sent now arrives, so after 10 s it may try again.
        for second in 9...17 {
            controller.estimate(1_300_000, sending: 1_200_000, from: "c", at: Double(second))
            controller.tick(at: Double(second))
        }
        XCTAssertEqual(controller.tier(of: "c"), .half)
        let target = controller.target
        controller.tick(at: 18)
        XCTAssertEqual(controller.tier(of: "c"), .full)
        XCTAssertGreaterThanOrEqual(controller.target, target, "coming back lowers nothing")
    }

    func testAViewerForWhomHalfIsTooMuchGetsKeyframesAtOnce() {
        var controller = Controller(maximum: 4_000_000)
        for viewer in ["a", "b", "c"] { controller.join(viewer, at: 0) }
        controller.estimate(4_000_000, sending: 4_000_000, from: "c", at: 1)
        controller.estimate(1_500_000, sending: 4_000_000, from: "c", at: 2)
        XCTAssertEqual(controller.tier(of: "c"), .keyframes)
        XCTAssertEqual(controller.target, 4_000_000)
        // It works its way back up: half the frames, then all of them.
        for second in 3...11 { controller.tick(at: Double(second)) }
        XCTAssertEqual(controller.tier(of: "c"), .keyframes)
        controller.tick(at: 12)
        XCTAssertEqual(controller.tier(of: "c"), .half)
        for second in 13...22 { controller.tick(at: Double(second)) }
        XCTAssertEqual(controller.tier(of: "c"), .full)
        XCTAssertEqual(controller.target, 4_000_000)
    }

    func testAModeratelySlowViewerLowersTheSharedTarget() {
        var simulation = Simulation()
        for viewer in ["a", "b"] { simulation.join(viewer, capacity: 6_000_000) }
        simulation.join("c", capacity: 2_500_000)
        simulation.run(20)
        XCTAssertLessThan(simulation.controller.target, 2_900_000)
        XCTAssertEqual(simulation.controller.tier(of: "c"), .full)
    }

    func testTheTargetFollowsWhoeverIsLeft() {
        var simulation = Simulation()
        for viewer in ["a", "b"] { simulation.join(viewer, capacity: 6_000_000) }
        simulation.join("slow", capacity: 500_000)
        simulation.run(10)
        XCTAssertNotEqual(simulation.controller.tier(of: "slow"), .full)
        for viewer in ["a", "b"] {
            simulation.links[viewer] = nil
            simulation.controller.leave(viewer, at: simulation.now)
        }
        XCTAssertEqual(simulation.controller.tier(of: "slow"), .full)
        XCTAssertLessThan(simulation.controller.target, 600_000)
        simulation.controller.leave("slow", at: simulation.now)
        XCTAssertEqual(simulation.controller.target, 4_000_000, "ready for the next one")
    }
}
