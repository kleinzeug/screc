#include "media.hpp"

#include "shim.h"

#include <time.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <deque>
#include <mutex>
#include <random>
#include <thread>

namespace screc {

uint64_t hostTime() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

uint32_t rtpTime(uint64_t hostTime, uint32_t clockRate) {
    // 128 bits: nanoseconds times rate overflow 64 after a few hours of uptime.
    return static_cast<uint32_t>(
        (static_cast<unsigned __int128>(hostTime) * clockRate + 500'000'000) / 1'000'000'000);
}

namespace {

/// 32.32 fixed point seconds.
uint64_t fixedPoint(uint64_t nanoseconds) {
    return static_cast<uint64_t>((static_cast<unsigned __int128>(nanoseconds) << 32) / 1'000'000'000);
}

uint8_t *bytes(rtc::Message &message) { return reinterpret_cast<uint8_t *>(message.data()); }

/// Adds the extension to a copy: the original stays in the retransmission store.
rtc::message_ptr stamped(const rtc::message_ptr &message, uint32_t playoutDelay) {
    const size_t size = message->size();
    if (message->type == rtc::Message::Control || size < 12) return message;
    const uint8_t *in = bytes(*message);
    const size_t header = 12 + 4 * (in[0] & 0x0F);
    const bool hasBlock = in[0] & 0x10;
    // One-byte form (RFC 8285), which is all the packetizer writes here.
    if (size < header + (hasBlock ? 4 : 0) ||
        (hasBlock && (in[header] != 0xBE || in[header + 1] != 0xDE)))
        return message;

    // 6.18 fixed point seconds.
    const uint32_t time = static_cast<uint32_t>(fixedPoint(hostTime()) >> 14) & 0xFFFFFF;
    // The least and the most delay, 12 bits each, in units of 10 ms. No upper limit,
    // or viewers who want to buffer could not.
    const uint32_t delay = (playoutDelay / 10 & 0xFFF) << 12 | 0xFFF;
    const uint8_t elements[8] = {
        Sender::extensionID << 4 | 2, static_cast<uint8_t>(time >> 16),
        static_cast<uint8_t>(time >> 8), static_cast<uint8_t>(time),
        Sender::delayExtensionID << 4 | 2, static_cast<uint8_t>(delay >> 16),
        static_cast<uint8_t>(delay >> 8), static_cast<uint8_t>(delay)};
    const size_t length = playoutDelay ? 8 : 4;
    const size_t added = length + (hasBlock ? 0 : 4);
    auto result = rtc::make_message(size + added, message);
    uint8_t *out = bytes(*result);
    const size_t start = header + 4;
    const size_t words = hasBlock ? (in[header + 2] << 8 | in[header + 3]) : 0;
    std::memcpy(out, in, header);
    out[0] |= 0x10;
    out[header] = 0xBE;
    out[header + 1] = 0xDE;
    out[header + 2] = static_cast<uint8_t>((words + length / 4) >> 8);
    out[header + 3] = static_cast<uint8_t>(words + length / 4);
    std::memcpy(out + start, elements, length);
    const size_t rest = hasBlock ? start : header;
    std::memcpy(out + start + length, in + rest, size - rest);
    return result;
}

}  // namespace

// MARK: Sender reports

uint64_t ClockReporter::currentNTPOffset() {
    timespec wall{};
    clock_gettime(CLOCK_REALTIME, &wall);
    const uint64_t host = hostTime();
    // NTP counts from 1900, Unix from 1970. Wraps around correctly either way.
    const uint64_t ntp = ((static_cast<uint64_t>(wall.tv_sec) + 2'208'988'800) << 32) +
                         fixedPoint(static_cast<uint64_t>(wall.tv_nsec));
    return ntp - fixedPoint(host);
}

void ClockReporter::outgoing(rtc::message_vector &messages, const rtc::message_callback &) {
    for (const auto &message : messages) {
        if (message->type == rtc::Message::Control || message->size() < sizeof(rtc::RtpHeader))
            continue;
        const auto *header = reinterpret_cast<const rtc::RtpHeader *>(message->data());
        ++packets;
        octets += static_cast<uint32_t>(message->size() - header->getSize());
    }
    const uint64_t now = hostTime();
    if (messages.empty() || (lastReport && now - lastReport < 1'000'000'000)) return;
    lastReport = now;

    const size_t reportSize = rtc::RtcpSr::Size(0);
    auto message = rtc::make_message(
        reportSize + rtc::RtcpSdes::Size({{static_cast<uint8_t>(cname.size())}}),
        rtc::Message::Control);
    auto *report = reinterpret_cast<rtc::RtcpSr *>(message->data());
    report->setNtpTimestamp(fixedPoint(now) + ntpOffset);
    report->setRtpTimestamp(rtpTime(now, clockRate));
    report->setPacketCount(packets);
    report->setOctetCount(octets);
    report->preparePacket(ssrc, 0);
    auto *description = reinterpret_cast<rtc::RtcpSdes *>(message->data() + reportSize);
    auto *chunk = description->getChunk(0);
    chunk->setSSRC(ssrc);
    auto *item = chunk->getItem(0);
    item->type = 1;
    item->setText(cname);
    description->preparePacket(1);
    // Not through `send`: it has to take the same way as the packets.
    messages.push_back(message);
}

// MARK: Loss

void LossReader::incoming(rtc::message_vector &messages, const rtc::message_callback &) {
    for (const auto &message : messages) {
        if (message->type != rtc::Message::Control) continue;
        const uint8_t *data = bytes(*message);
        for (size_t offset = 0; offset + 4 <= message->size();) {
            const size_t length = 4 * (size_t(data[offset + 2] << 8 | data[offset + 3]) + 1);
            if (offset + length > message->size()) break;
            const uint8_t type = data[offset + 1], count = data[offset] & 31;
            // Receiver report, or a sender report, which has 20 bytes more up front.
            const size_t first = offset + (type == 200 ? 28 : 8);
            if (type == 200 || type == 201) {
                for (size_t block = first, i = 0; i < count && block + 24 <= offset + length;
                     ++i, block += 24) {
                    const uint32_t source = uint32_t(data[block]) << 24 | data[block + 1] << 16 |
                                            data[block + 2] << 8 | data[block + 3];
                    if (source == ssrc) onLoss(data[block + 4]);
                }
            }
            offset += length;
        }
    }
}

// MARK: Sending

namespace {
uint16_t sequenceNumber(rtc::Message &packet) {
    const uint8_t *data = bytes(packet);
    return static_cast<uint16_t>(data[2] << 8 | data[3]);
}
}  // namespace

void Sender::pass(const rtc::message_ptr &message, const rtc::message_callback &send) {
    auto packet = stamps ? stamped(message, playoutDelay) : message;
    if (!link->take(packet, send)) send(packet);
}

void Sender::outgoing(rtc::message_vector &messages, const rtc::message_callback &send) {
    for (const auto &message : messages) {
        if (message->type != rtc::Message::Control && message->size() >= 12) {
            std::lock_guard lock(mutex);
            history[sequenceNumber(*message) % history.size()] = {message};
            budget = std::min(maxBudget, budget + double(message->size()) / 4);
        }
        pass(message, send);
    }
    messages.clear();
}

void Sender::resend(uint16_t number, const rtc::message_callback &send) {
    rtc::message_ptr message;
    {
        std::lock_guard lock(mutex);
        auto &packet = history[number % history.size()];
        if (!packet.message || sequenceNumber(*packet.message) != number) return;
        const uint64_t now = hostTime();
        // The last repeat may still be on its way.
        if (packet.repeated && now - packet.repeated < roundTrip) return;
        if (budget < double(packet.message->size())) return;
        budget -= double(packet.message->size());
        packet.repeated = now;
        message = packet.message;
    }
    pass(message, send);
}

/// From a report block: when our report left and how long the viewer held it.
void Sender::readRoundTrip(const uint8_t *report) {
    const auto read = [report](int at) {
        return uint32_t(report[at]) << 24 | uint32_t(report[at + 1]) << 16 |
               uint32_t(report[at + 2]) << 8 | report[at + 3];
    };
    if (read(0) != ssrc || read(16) == 0) return;
    // 16.16 fixed point seconds.
    const auto now = static_cast<uint32_t>((fixedPoint(hostTime()) + ntpOffset) >> 16);
    const uint32_t elapsed = now - read(16) - read(20);
    if (elapsed > 5 << 16) return;  // negative or absurd
    std::lock_guard lock(mutex);
    roundTrip = std::max<uint64_t>(uint64_t(elapsed) * 1'000'000'000 >> 16, 10'000'000);
}

void Sender::incoming(rtc::message_vector &messages, const rtc::message_callback &send) {
    for (const auto &message : messages) {
        if (message->type != rtc::Message::Control) continue;
        const uint8_t *data = bytes(*message);
        for (size_t offset = 0; offset + 4 <= message->size();) {
            const size_t length = 4 * (size_t(data[offset + 2] << 8 | data[offset + 3]) + 1);
            if (offset + length > message->size()) break;
            // Generic NACK (RFC 4585): a sequence number and a bit for each of the next 16.
            if (data[offset + 1] == 205 && (data[offset] & 31) == 1) {
                for (size_t field = offset + 12; field + 4 <= offset + length; field += 4) {
                    const uint16_t first = static_cast<uint16_t>(data[field] << 8 | data[field + 1]);
                    const uint16_t others =
                        static_cast<uint16_t>(data[field + 2] << 8 | data[field + 3]);
                    resend(first, send);
                    for (int i = 0; i < 16; ++i)
                        if (others >> i & 1) resend(static_cast<uint16_t>(first + i + 1), send);
                }
            }
            const uint8_t type = data[offset + 1];
            if (type == 200 || type == 201) {
                const size_t blocks = offset + (type == 200 ? 28 : 8);
                for (size_t i = 0; i < size_t(data[offset] & 31); ++i)
                    if (blocks + 24 * (i + 1) <= offset + length) readRoundTrip(data + blocks + 24 * i);
            }
            offset += length;
        }
    }
}

// MARK: Slow link

#ifdef SCREC_TEST_LINK

namespace {
std::atomic<double> testRate{0}, testLoss{0};
}

/// A queue of 300 ms in front of a fixed rate, like a cheap router.
struct Link::State {
    std::mutex mutex;
    std::deque<std::pair<rtc::message_ptr, rtc::message_callback>> queue;
    size_t queued = 0;
};

bool setTestLink(double kilobitsPerSecond, double lossPercent) {
    testRate = kilobitsPerSecond;
    testLoss = lossPercent;
    return true;
}

bool Link::take(const rtc::message_ptr &message, const rtc::message_callback &send) {
    std::lock_guard lock(mutex);
    const double rate = testRate, loss = testLoss;
    if (!state && rate <= 0 && loss <= 0) return false;
    static thread_local std::mt19937 random{std::random_device{}()};
    if (std::uniform_real_distribution<>(0, 100)(random) < loss) return true;
    if (!state) {
        state = std::make_shared<State>();
        // Ends with the link, which owns the state.
        std::thread([weak = std::weak_ptr(state)] {
            auto next = std::chrono::steady_clock::now();
            while (auto state = weak.lock()) {
                std::pair<rtc::message_ptr, rtc::message_callback> packet;
                {
                    std::lock_guard lock(state->mutex);
                    if (!state->queue.empty()) {
                        packet = std::move(state->queue.front());
                        state->queue.pop_front();
                        state->queued -= packet.first->size();
                    }
                }
                state = nullptr;
                if (!packet.first) {
                    next = std::chrono::steady_clock::now();
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                    continue;
                }
                const double rate = testRate;
                const auto size = packet.first->size();
                // From the last one's end, not from now: sleeping always takes a bit longer.
                next += std::chrono::nanoseconds(rate > 0 ? int64_t(size * 8e6 / rate) : 0);
                std::this_thread::sleep_until(next);
                try {
                    packet.second(packet.first);
                } catch (const std::exception &) {
                    // The track is closed; the rest of the queue goes the same way.
                }
            }
        }).detach();
    }
    std::lock_guard stateLock(state->mutex);
    if (rate > 0 && state->queued * 8 > rate * 300) return true;
    state->queued += message->size();
    state->queue.emplace_back(message, send);
    return true;
}

#else

struct Link::State {};
bool setTestLink(double, double) { return false; }
bool Link::take(const rtc::message_ptr &, const rtc::message_callback &) { return false; }

#endif

}  // namespace screc

uint64_t srtc_host_time(void) { return screc::hostTime(); }

uint32_t srtc_rtp_time(uint64_t host_time, uint32_t clock_rate) {
    return screc::rtpTime(host_time, clock_rate);
}

bool srtc_set_test_link(double kilobits_per_second, double loss_percent) {
    return screc::setTestLink(kilobits_per_second, loss_percent);
}
