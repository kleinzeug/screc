// What libdatachannel leaves out or does differently: sender reports from the
// capture clock, the send time browsers need to estimate bandwidth, loss reports,
// and a slow link for tests.
#pragma once

#include "rtc/rtc.hpp"

#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace screc {

/// Nanoseconds on the clock capture times are given in.
uint64_t hostTime();
/// That time in RTP units. The only place this is calculated: pictures, sound and
/// sender reports have to agree, or browsers would play them out of step.
uint32_t rtpTime(uint64_t hostTime, uint32_t clockRate);

/// Tells the browser what time an RTP timestamp stands for. The library's own reports
/// say that the latest packet was captured now, which hides the encoder's delay.
class ClockReporter final : public rtc::MediaHandler {
public:
    ClockReporter(uint32_t ssrc, std::string cname, uint32_t clockRate, uint64_t ntpOffset)
        : ssrc(ssrc), cname(std::move(cname)), clockRate(clockRate), ntpOffset(ntpOffset) {}
    void outgoing(rtc::message_vector &messages, const rtc::message_callback &send) override;

    /// Wall clock minus host clock in NTP units. Fixed per peer: if the wall clock is
    /// set during a stream, picture and sound must not notice.
    static uint64_t currentNTPOffset();

private:
    const uint32_t ssrc;
    const std::string cname;
    const uint32_t clockRate;
    const uint64_t ntpOffset;
    uint32_t packets = 0, octets = 0;
    uint64_t lastReport = 0;
};

/// Passes on the share of packets the viewer lost, 0 to 255.
class LossReader final : public rtc::MediaHandler {
public:
    LossReader(uint32_t ssrc, std::function<void(int)> onLoss)
        : ssrc(ssrc), onLoss(std::move(onLoss)) {}
    void incoming(rtc::message_vector &messages, const rtc::message_callback &send) override;

private:
    const uint32_t ssrc;
    const std::function<void(int)> onLoss;
};

/// The path all packets of one peer share. Does nothing unless a test slows it down,
/// which only debug builds can.
class Link {
public:
    /// True if the link takes care of sending.
    bool take(const rtc::message_ptr &message, const rtc::message_callback &send);

private:
    struct State;
    std::shared_ptr<State> state;
    std::mutex mutex;
};

/// 0 means unlimited.
bool setTestLink(double kilobitsPerSecond, double lossPercent);

/// Last in the chain: keeps packets for retransmission and stamps each one, repeated
/// or not, with the time it leaves (abs-send-time).
///
/// Instead of the library's RtcpNackResponder, whose store is a linked list that is
/// destroyed recursively: with more than about 2000 packets that overflows the stack
/// of whichever thread closes the peer. It also answers every request, and browsers
/// repeat theirs while the first answer is still in a router's queue: on a link that
/// becomes too slow the repeats then keep it full.
class Sender final : public rtc::MediaHandler {
public:
    static constexpr uint8_t extensionID = 3;
    static constexpr const char *extensionURI =
        "http://www.webrtc.org/experiments/rtp-hdrext/abs-send-time";
    static constexpr uint8_t delayExtensionID = 4;
    static constexpr const char *delayExtensionURI =
        "http://www.webrtc.org/experiments/rtp-hdrext/playout-delay";

    Sender(uint32_t ssrc, size_t history, uint64_t ntpOffset, bool stamps, std::shared_ptr<Link> link,
           uint32_t playoutDelay = 0)
        : ssrc(ssrc), ntpOffset(ntpOffset), playoutDelay(playoutDelay), stamps(stamps), link(std::move(link)), history(history) {}
    void incoming(rtc::message_vector &messages, const rtc::message_callback &send) override;
    void outgoing(rtc::message_vector &messages, const rtc::message_callback &send) override;

private:
    void pass(const rtc::message_ptr &message, const rtc::message_callback &send);
    void resend(uint16_t number, const rtc::message_callback &send);

    void readRoundTrip(const uint8_t *report);

    struct Packet {
        rtc::message_ptr message;
        /// When it was last repeated, 0 for never.
        uint64_t repeated = 0;
    };
    static constexpr double maxBudget = 50'000;

    const uint32_t ssrc;
    const uint64_t ntpOffset;
    /// Milliseconds, 0 for none.
    const uint32_t playoutDelay;
    const bool stamps;
    const std::shared_ptr<Link> link;

    std::mutex mutex;
    /// The packet with sequence number n is at n modulo size.
    std::vector<Packet> history;
    uint64_t roundTrip = 100'000'000;
    /// Bytes that may be repeated now. A quarter of what is sent is enough for 20 % loss;
    /// with half of it, repeats alone kept a slow link full for ten seconds.
    double budget = maxBudget;
};

}  // namespace screc
