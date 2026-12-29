import Foundation

/// Decides the bitrate of the one stream everybody shares, and who gets less of it.
///
/// The signal is the browsers' bandwidth estimate (REMB). Its absolute value
/// follows what is being sent rather than what the link could carry, so only a
/// fall counts, or being stuck below what is sent. The way back up is driven by time. Pure: the caller passes the
/// time in and asks for `target` and `tier(of:)` after each call.
struct LiveRateController<Viewer: Hashable & Sendable>: Sendable {
    enum Tier: Int, Comparable, Sendable {
        /// Every frame.
        case full = 1
        /// Every other frame, which the encoder keeps decodable on its own. About half
        /// the bitrate.
        case half = 2
        /// Only a keyframe now and then; the page says the connection is too slow.
        case keyframes = 3

        static func < (left: Tier, right: Tier) -> Bool { left.rawValue < right.rawValue }
    }

    /// Bits per second for the encoder.
    private(set) var target: Double
    private let maximum: Double
    private let minimum: Double
    private var links: [Viewer: Link] = [:]
    private var lastTick: TimeInterval?

    init(maximum: Double) {
        self.maximum = maximum
        minimum = min(300_000, maximum)
        target = maximum
    }

    func tier(of viewer: Viewer) -> Tier { links[viewer]?.tier ?? .full }

    // MARK: Input

    mutating func join(_ viewer: Viewer, at now: TimeInterval) {
        links[viewer] = Link(limit: maximum, now: now)
        update(at: now)
    }

    mutating func leave(_ viewer: Viewer, at now: TimeInterval) {
        links[viewer] = nil
        update(at: now)
    }

    /// `sending` is the video this viewer was sent over the last 0.3 s, per second. A
    /// longer average would lag behind the estimate when the screen falls still.
    mutating func estimate(_ bitrate: Double, sending: Double, from viewer: Viewer,
                           at now: TimeInterval) {
        links[viewer]?.estimate(bitrate, sending: sending, minimum: minimum, at: now)
        update(at: now)
    }

    /// The share of packets lost, from a receiver report.
    mutating func loss(_ fraction: Double, from viewer: Viewer, at now: TimeInterval) {
        links[viewer]?.loss(fraction, minimum: minimum, at: now)
        update(at: now)
    }

    /// The page noticed freezes or a growing delay. Covers browsers without REMB.
    mutating func congested(_ viewer: Viewer, at now: TimeInterval) {
        links[viewer]?.backOff(minimum: minimum, at: now)
        update(at: now)
    }

    /// Call at least once a second.
    mutating func tick(at now: TimeInterval) {
        let elapsed = min(max(now - (lastTick ?? now), 0), 2)
        lastTick = now
        for viewer in links.keys {
            links[viewer]?.recover(elapsed: elapsed, maximum: maximum, at: now)
        }
        update(at: now)
    }

    // MARK: Shared decision

    /// Below this share of the median, a viewer is left behind instead of lowering
    /// the quality for everyone.
    private static var leftBehindShare: Double { 0.4 }
    private static var promotionDelay: TimeInterval { 10 }
    /// What every other frame needs of the bitrate. Measured with the real encoder:
    /// 42 % to 51 %, whatever it is asked for.
    static var halfTierShare: Double { 0.5 }
    /// Time to see whether a lower tier helps before going lower still.
    private static var settlingTime: TimeInterval { 2 }

    private mutating func update(at now: TimeInterval) {
        guard !links.isEmpty else {
            target = maximum
            return
        }
        let threshold = Self.leftBehindShare * median
        for viewer in links.keys {
            let link = links[viewer]!
            links[viewer]!.changeTier(leftBehind: link.limit < threshold || link.isBelowMinimum,
                                      target: target, promotionDelay: Self.promotionDelay,
                                      settlingTime: Self.settlingTime, at: now)
        }
        // Somebody is always at or above the threshold, and thus on the full tier, unless
        // the lowest bitrate is too much for them. Then it stays at that.
        let full = links.values.filter { $0.tier == .full }
        // It takes seconds to find out what a new link carries. Until then it does not
        // count, unless there is nobody else.
        let established = full.filter { now >= $0.trialEnd }
        target = (established.isEmpty ? full : established).map(\.limit).min() ?? minimum
    }

    private var median: Double {
        let limits = links.values.map(\.limit).sorted()
        let middle = limits.count / 2
        return limits.count % 2 == 1 ? limits[middle] : (limits[middle - 1] + limits[middle]) / 2
    }

    // MARK: One viewer's link

    private struct Link: Sendable {
        /// What this link is believed to carry.
        private(set) var limit: Double
        private(set) var tier = Tier.full
        private var tierSince: TimeInterval
        /// Until then this link is new on the full tier.
        private(set) var trialEnd: TimeInterval
        /// The highest estimate since the last fall. Measuring from here makes a slide in
        /// small steps count too.
        private var high: Double?
        /// Since when the estimate has been below what is sent, without climbing.
        private var stuckSince: TimeInterval?
        /// Where it last went wrong. Approached slowly.
        private var ceiling: Double?
        private var lastFall: TimeInterval
        private var lossSince: TimeInterval?
        /// Since when it keeps going wrong although nothing lower can be asked for.
        private var strugglingSince: TimeInterval?
        /// Even the lowest bitrate is too much, so this link has to get fewer pictures, also
        /// when there is nobody else. Holds until everything it is sent gets through again.
        private(set) var isBelowMinimum = false
        private var lastBackOff = -TimeInterval.infinity

        private static var trialTime: TimeInterval { 5 }
        private static var stuckTime: TimeInterval { 1.5 }
        private static var holdTime: TimeInterval { 2 }
        /// One burst after a still picture or a pause must not count.
        private static var struggleTime: TimeInterval { 4 }

        init(limit: Double, now: TimeInterval) {
            self.limit = limit
            tierSince = now
            trialEnd = now + Self.trialTime
            lastFall = now
        }

        mutating func estimate(_ bitrate: Double, sending: Double, minimum: Double,
                               at now: TimeInterval) {
            // A link that was too slow from the start shows no fall: its estimate is low
            // and stays there. On a good one it is low at first too, but climbs.
            let isClimbing = high.map { bitrate > $0 * 1.01 } ?? true
            if isClimbing || bitrate >= sending * 0.9 {
                stuckSince = nil
            } else if stuckSince == nil {
                stuckSince = now
            }
            guard let high, !isClimbing else {
                high = bitrate
                return
            }
            let isStuck = stuckSince.map { now - $0 >= Self.stuckTime } ?? false
            let hasFallen = bitrate < high * 0.93
            guard isStuck || hasFallen else { return }
            self.high = bitrate
            stuckSince = nil
            // When less is sent, on a still screen for example, the estimate may sink along.
            // That says nothing about the link as long as it covers what is sent.
            guard bitrate < sending else { return }
            noteFall(minimum: minimum, at: now)
            if bitrate < limit {
                // Stuck, the estimate may still be far too low from its slow start.
                limit = max(minimum, hasFallen ? bitrate : max(bitrate, limit / 2))
                ceiling = limit
            } else if tier == .full {
                return  // still more than we want to send
            }
            lastFall = now
        }

        mutating func loss(_ fraction: Double, minimum: Double, at now: TimeInterval) {
            guard fraction > 0.1 else {
                lossSince = nil
                return
            }
            guard let since = lossSince else {
                lossSince = now
                return
            }
            if now - since >= 2 { backOff(minimum: minimum, at: now) }
        }

        /// A fall without a number, at most one per 2 s.
        mutating func backOff(minimum: Double, at now: TimeInterval) {
            guard now - lastBackOff >= 2 else { return }
            lastBackOff = now
            noteFall(minimum: minimum, at: now)
            ceiling = limit
            limit = max(minimum, limit * 0.85)
            lastFall = now
        }

        /// Before `lastFall` and `limit` change.
        private mutating func noteFall(minimum: Double, at now: TimeInterval) {
            guard limit <= minimum * 1.1 else {
                strugglingSince = nil
                return
            }
            // It has to go on without a break.
            guard let since = strugglingSince, now - lastFall <= 3 else {
                strugglingSince = now
                return
            }
            if now - since >= Self.struggleTime { isBelowMinimum = true }
        }

        mutating func recover(elapsed: TimeInterval, maximum: Double, at now: TimeInterval) {
            // Left behind, nothing sent proves that more would get through.
            guard tier == .full, now - lastFall >= Self.holdTime else { return }
            let isNearCeiling = ceiling.map { limit > $0 * 0.9 && limit < $0 * 1.15 } ?? false
            limit = min(maximum, limit * pow(isNearCeiling ? 1.03 : 1.1, elapsed))
        }

        mutating func changeTier(leftBehind: Bool, target: Double, promotionDelay: TimeInterval,
                                 settlingTime: TimeInterval, at now: TimeInterval) {
            guard leftBehind else {
                // Also when the faster viewers have left.
                move(to: .full, at: now)
                return
            }
            let hadTimeToSettle = lastFall - tierSince >= settlingTime
            let hasRoom = now - max(lastFall, tierSince) >= promotionDelay
            switch tier {
            case .full:
                // Every other frame of a stream that is still too much would only stutter.
                // `limit` never goes below the lowest bitrate, but the estimate does.
                let carries = isBelowMinimum ? min(limit, high ?? limit) : limit
                let fits = carries >= target * LiveRateController.halfTierShare
                move(to: fits ? .half : .keyframes, at: now)
            case .half where hadTimeToSettle:
                move(to: .keyframes, at: now)
            case .half where hasRoom:
                // Half the frames got through; try all of them, without lowering the others.
                limit = max(limit, target)
                isBelowMinimum = false
                strugglingSince = nil
                trialEnd = now + Self.trialTime
                move(to: .full, at: now)
            case .keyframes where hasRoom:
                move(to: .half, at: now)
            case .half, .keyframes:
                break
            }
        }

        private mutating func move(to tier: Tier, at now: TimeInterval) {
            guard tier != self.tier else { return }
            self.tier = tier
            tierSince = now
        }
    }
}
