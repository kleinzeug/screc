#include "loopback.h"

#include "rtc/rtc.hpp"

#include <cstring>
#include <memory>
#include <mutex>
#include <string>

namespace {

/// Shared with the library's threads, so it outlives the peer.
struct State {
    std::mutex mutex;
    srtc_loopback_counts counts{};
    std::shared_ptr<rtc::Track> video;
    std::shared_ptr<rtc::Track> audio;
    std::shared_ptr<rtc::DataChannel> channel;

    void count(uint32_t srtc_loopback_counts::*field) {
        std::lock_guard lock(mutex);
        ++(counts.*field);
    }
};

}  // namespace

struct srtc_loopback {
    std::shared_ptr<State> state = std::make_shared<State>();
    std::shared_ptr<rtc::PeerConnection> connection;

    explicit srtc_loopback(const char *offer) {
        rtc::Configuration config;
        config.bindAddress = "127.0.0.1";
        config.disableAutoNegotiation = true;
        connection = std::make_shared<rtc::PeerConnection>(config);

        connection->onStateChange([state = state](rtc::PeerConnection::State value) {
            std::lock_guard lock(state->mutex);
            state->counts.connected = value == rtc::PeerConnection::State::Connected;
        });
        connection->onTrack([state = state](std::shared_ptr<rtc::Track> track) {
            const bool isVideo = track->description().type() == "video";
            auto field = isVideo ? &srtc_loopback_counts::video_packets
                                 : &srtc_loopback_counts::audio_packets;
            track->setMediaHandler(std::make_shared<rtc::RtcpReceivingSession>());
            track->onMessage([state, field](rtc::message_variant) { state->count(field); });
            std::lock_guard lock(state->mutex);
            (isVideo ? state->video : state->audio) = track;
        });
        connection->onDataChannel([state = state](std::shared_ptr<rtc::DataChannel> channel) {
            channel->onMessage([state](rtc::message_variant) {
                state->count(&srtc_loopback_counts::messages);
            });
            std::lock_guard lock(state->mutex);
            state->channel = channel;
        });
        connection->setRemoteDescription(
            rtc::Description(offer, rtc::Description::Type::Offer));
        connection->setLocalDescription(rtc::Description::Type::Answer);
    }

    ~srtc_loopback() {
        connection->resetCallbacks();
        connection->close();
        std::lock_guard lock(state->mutex);
        // Their callbacks hold `state`, which holds them.
        if (state->video) state->video->resetCallbacks();
        if (state->audio) state->audio->resetCallbacks();
        if (state->channel) state->channel->resetCallbacks();
        state->video = nullptr;
        state->audio = nullptr;
        state->channel = nullptr;
    }
};

srtc_loopback *srtc_loopback_create(const char *offer) {
    try {
        return new srtc_loopback(offer);
    } catch (const std::exception &) {
        return nullptr;
    }
}

void srtc_loopback_destroy(srtc_loopback *loopback) { delete loopback; }

size_t srtc_loopback_copy_answer(srtc_loopback *loopback, char *buffer, size_t capacity) {
    if (loopback->connection->gatheringState() != rtc::PeerConnection::GatheringState::Complete)
        return 0;
    auto description = loopback->connection->localDescription();
    if (!description) return 0;
    const std::string sdp(*description);
    if (buffer && sdp.size() < capacity) std::memcpy(buffer, sdp.c_str(), sdp.size() + 1);
    return sdp.size();
}

srtc_loopback_counts srtc_loopback_get_counts(srtc_loopback *loopback) {
    std::lock_guard lock(loopback->state->mutex);
    return loopback->state->counts;
}

bool srtc_loopback_request_keyframe(srtc_loopback *loopback) {
    std::shared_ptr<rtc::Track> track;
    {
        std::lock_guard lock(loopback->state->mutex);
        track = loopback->state->video;
    }
    return track && track->requestKeyframe();
}

bool srtc_loopback_send_message(srtc_loopback *loopback, const char *text) {
    std::shared_ptr<rtc::DataChannel> channel;
    {
        std::lock_guard lock(loopback->state->mutex);
        channel = loopback->state->channel;
    }
    try {
        return channel && channel->isOpen() && channel->send(std::string(text));
    } catch (const std::exception &) {
        return false;
    }
}
