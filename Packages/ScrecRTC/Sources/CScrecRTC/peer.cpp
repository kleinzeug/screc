#include "shim.h"

#include "media.hpp"

#include "rtc/rtc.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <memory>
#include <mutex>
#include <random>
#include <string>

namespace {

constexpr uint8_t videoPayloadType = 102;
constexpr uint8_t audioPayloadType = 111;
constexpr size_t maxAnswerLength = 16 * 1024;
// Leaves room for SRTP, header extensions and a TURN header in a 1280-byte packet.
constexpr size_t maxFragmentSize = 1180;
constexpr uint32_t audioHistory = 256;
// Of messages from the viewer. The page sends one a second, and a few when it is used.
constexpr size_t maxMessageLength = 4096;
constexpr double messageBurst = 40, messagesPerSecond = 20;

/// The way back to the owner. Library threads hold it by shared_ptr, so it
/// outlives the peer; after `close` it swallows everything.
class Sink {
public:
    Sink(srtc_callback callback, void *context) : callback(callback), context(context) {}

    void emit(srtc_event event, int64_t value = 0, const char *text = nullptr) {
        std::lock_guard lock(mutex);
        if (callback) callback(context, event, value, text);
    }

    void close() {
        std::lock_guard lock(mutex);
        callback = nullptr;
    }

private:
    std::recursive_mutex mutex;  // a callback may destroy its own peer
    srtc_callback callback;
    void *context;
};

/// Lets a viewer have so many messages and no more: each costs the owner some work.
class Allowance {
public:
    bool take() {
        std::lock_guard lock(mutex);
        const auto now = std::chrono::steady_clock::now();
        const double seconds = std::chrono::duration<double>(now - last).count();
        left = std::min(messageBurst, left + seconds * messagesPerSecond);
        last = now;
        if (left < 1) return false;
        left -= 1;
        return true;
    }

private:
    std::mutex mutex;
    double left = messageBurst;
    std::chrono::steady_clock::time_point last = std::chrono::steady_clock::now();
};

bool sendFrame(const std::shared_ptr<rtc::Track> &track, const uint8_t *data, size_t length,
               rtc::FrameInfo info) {
    try {
        if (!track->isOpen()) return false;
        track->sendFrame(reinterpret_cast<const rtc::byte *>(data), length, info);
        return true;
    } catch (const std::exception &) {
        return false;  // closed between the check and the call
    }
}

}  // namespace

struct srtc_peer {
    std::shared_ptr<Sink> sink;
    std::shared_ptr<rtc::PeerConnection> connection;
    std::shared_ptr<rtc::Track> video;
    std::shared_ptr<rtc::Track> audio;
    std::shared_ptr<rtc::DataChannel> channel;

    srtc_peer(const srtc_peer_config &config, srtc_callback callback, void *context)
        : sink(std::make_shared<Sink>(callback, context)) {
        rtc::Configuration rtcConfig;
        rtcConfig.disableAutoNegotiation = true;
        if (config.stun_host) rtcConfig.iceServers.emplace_back(config.stun_host, config.stun_port);
        if (config.turn_host)
            rtcConfig.iceServers.emplace_back(
                config.turn_host, config.turn_port, config.turn_user ? config.turn_user : "",
                config.turn_password ? config.turn_password : "",
                rtc::IceServer::RelayType::TurnUdp);
        if (config.bind_address) rtcConfig.bindAddress = config.bind_address;
        connection = std::make_shared<rtc::PeerConnection>(rtcConfig);

        std::random_device random;
        const uint64_t ntpOffset = screc::ClockReporter::currentNTPOffset();
        const auto link = std::make_shared<screc::Link>();
        addVideo(random(), config, ntpOffset, link);
        addAudio(random(), ntpOffset, link);

        channel = connection->createDataChannel("screc");
        channel->onOpen([sink = sink] { sink->emit(SRTC_EVENT_CHANNEL_OPEN); });
        channel->onMessage([sink = sink, allowance = std::make_shared<Allowance>()](
                               rtc::message_variant message) {
            auto *text = std::get_if<std::string>(&message);
            if (text && text->size() <= maxMessageLength && allowance->take())
                sink->emit(SRTC_EVENT_MESSAGE, 0, text->c_str());
        });

        connection->onStateChange([sink = sink](rtc::PeerConnection::State state) {
            sink->emit(SRTC_EVENT_STATE, static_cast<int64_t>(state));
        });
        // All of a connection's addresses share one socket.
        connection->onLocalCandidate(
            [sink = sink, isKnown = std::make_shared<std::atomic<bool>>(false)](rtc::Candidate candidate) {
                if (candidate.type() != rtc::Candidate::Type::Host) return;
                candidate.resolve(rtc::Candidate::ResolveMode::Simple);
                const auto port = candidate.port();
                if (port && !isKnown->exchange(true)) sink->emit(SRTC_EVENT_PORT, *port);
            });
        connection->onGatheringStateChange(
            [sink = sink](rtc::PeerConnection::GatheringState state) {
                if (state == rtc::PeerConnection::GatheringState::Complete)
                    sink->emit(SRTC_EVENT_GATHERED);
            });
    }

    ~srtc_peer() {
        sink->close();
        try {
            connection->resetCallbacks();
            connection->close();
        } catch (const std::exception &) {
            // Closing twice is all that could go wrong; the peer is gone either way.
        }
    }

private:
    // Both tracks share one stream id, which is what makes browsers sync them.
    void addVideo(uint32_t ssrc, const srtc_peer_config &config, uint64_t ntpOffset,
                  const std::shared_ptr<screc::Link> &link) {
        rtc::Description::Video description("video", rtc::Description::Direction::SendOnly);
        description.addH264Codec(videoPayloadType,
                                 "level-asymmetry-allowed=1;packetization-mode=1;"
                                 "profile-level-id=42e034");
        description.addSSRC(ssrc, "screc", "stream", "video");
        description.addExtMap(rtc::Description::Entry::ExtMap(screc::Sender::extensionID,
                                                              screc::Sender::extensionURI));
        if (config.playout_delay)
            description.addExtMap(rtc::Description::Entry::ExtMap(
                screc::Sender::delayExtensionID, screc::Sender::delayExtensionURI));
        video = connection->addTrack(description);

        auto rtp = std::make_shared<rtc::RtpPacketizationConfig>(
            ssrc, "screc", videoPayloadType, rtc::H264RtpPacketizer::ClockRate);
        auto chain = std::make_shared<rtc::H264RtpPacketizer>(rtc::NalUnit::Separator::Length,
                                                              rtp, maxFragmentSize);
        chain->addToChain(std::make_shared<screc::ClockReporter>(
            ssrc, "screc", rtc::H264RtpPacketizer::ClockRate, ntpOffset));
        chain->addToChain(std::make_shared<rtc::PliHandler>(
            [sink = sink] { sink->emit(SRTC_EVENT_KEYFRAME_REQUEST); }));
        chain->addToChain(std::make_shared<rtc::RembHandler>(
            [sink = sink](unsigned bitrate) { sink->emit(SRTC_EVENT_ESTIMATE, bitrate); }));
        chain->addToChain(std::make_shared<screc::LossReader>(
            ssrc, [sink = sink](int share) { sink->emit(SRTC_EVENT_LOSS, share); }));
        chain->addToChain(std::make_shared<screc::Sender>(
            ssrc, config.video_history, ntpOffset, true, link, config.playout_delay));
        video->setMediaHandler(chain);
        video->onOpen([sink = sink] { sink->emit(SRTC_EVENT_VIDEO_OPEN); });
    }

    void addAudio(uint32_t ssrc, uint64_t ntpOffset,
                  const std::shared_ptr<screc::Link> &link) {
        rtc::Description::Audio description("audio", rtc::Description::Direction::SendOnly);
        description.addOpusCodec(audioPayloadType,
                                 "minptime=10;useinbandfec=1;stereo=1;sprop-stereo=1");
        description.addSSRC(ssrc, "screc", "stream", "audio");
        audio = connection->addTrack(description);

        auto rtp = std::make_shared<rtc::RtpPacketizationConfig>(
            ssrc, "screc", audioPayloadType, rtc::OpusRtpPacketizer::DefaultClockRate);
        auto chain = std::make_shared<rtc::OpusRtpPacketizer>(rtp);
        chain->addToChain(std::make_shared<screc::ClockReporter>(
            ssrc, "screc", rtc::OpusRtpPacketizer::DefaultClockRate, ntpOffset));
        // Without send times, so that the bandwidth estimate is about the picture.
        chain->addToChain(std::make_shared<screc::Sender>(ssrc, audioHistory, ntpOffset, false, link));
        audio->setMediaHandler(chain);
    }
};

srtc_peer *srtc_peer_create(const srtc_peer_config *config, void *context,
                            srtc_callback callback) {
    try {
        return new srtc_peer(*config, callback, context);
    } catch (const std::exception &) {
        return nullptr;
    }
}

bool srtc_peer_start(srtc_peer *peer) {
    try {
        peer->connection->setLocalDescription(rtc::Description::Type::Offer);
        return true;
    } catch (const std::exception &) {
        return false;
    }
}

void srtc_peer_destroy(srtc_peer *peer) { delete peer; }

size_t srtc_peer_copy_offer(srtc_peer *peer, char *buffer, size_t capacity) {
    try {
        auto description = peer->connection->localDescription();
        if (!description) return 0;
        const std::string sdp(*description);
        if (buffer && sdp.size() < capacity) std::memcpy(buffer, sdp.c_str(), sdp.size() + 1);
        return sdp.size();
    } catch (const std::exception &) {
        return 0;
    }
}

bool srtc_peer_set_answer(srtc_peer *peer, const char *sdp) {
    if (strnlen(sdp, maxAnswerLength + 1) > maxAnswerLength) return false;
    try {
        if (peer->connection->signalingState() !=
            rtc::PeerConnection::SignalingState::HaveLocalOffer)
            return false;
        peer->connection->setRemoteDescription(
            rtc::Description(sdp, rtc::Description::Type::Answer));
        return true;
    } catch (const std::exception &) {
        return false;
    }
}

bool srtc_peer_send_video(srtc_peer *peer, const uint8_t *data, size_t length,
                          uint32_t timestamp, bool keyframe) {
    rtc::FrameInfo info(timestamp);
    info.isKeyFrame = keyframe;
    return sendFrame(peer->video, data, length, info);
}

bool srtc_peer_send_audio(srtc_peer *peer, const uint8_t *data, size_t length,
                          uint32_t timestamp) {
    return sendFrame(peer->audio, data, length, rtc::FrameInfo(timestamp));
}

bool srtc_peer_send_message(srtc_peer *peer, const char *text) {
    try {
        return peer->channel->isOpen() && peer->channel->send(std::string(text));
    } catch (const std::exception &) {
        return false;
    }
}

size_t srtc_peer_copy_route(srtc_peer *peer, char *buffer, size_t capacity) {
    try {
        rtc::Candidate local, remote;
        if (!peer->connection->getSelectedCandidatePair(&local, &remote)) return 0;
        const auto name = [](const rtc::Candidate &candidate) -> std::string {
            switch (candidate.type()) {
            case rtc::Candidate::Type::Host: return "host";
            case rtc::Candidate::Type::ServerReflexive: return "srflx";
            case rtc::Candidate::Type::PeerReflexive: return "prflx";
            case rtc::Candidate::Type::Relayed: return "relay";
            default: return "unknown";
            }
        };
        const std::string route = name(local) + " " + name(remote) + " "
            + remote.address().value_or("");
        if (buffer && route.size() < capacity)
            std::memcpy(buffer, route.c_str(), route.size() + 1);
        return route.size();
    } catch (const std::exception &) {
        return 0;
    }
}

void srtc_set_log_level(int level) { rtc::InitLogger(static_cast<rtc::LogLevel>(level)); }
