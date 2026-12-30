// The only part of the WebRTC stack that Swift sees: plain C over
// libdatachannel (peers) and libsecp256k1 (Nostr signatures).
#ifndef SCREC_RTC_SHIM_H
#define SCREC_RTC_SHIM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __clang__
#pragma clang assume_nonnull begin
#endif

#ifdef __cplusplus
extern "C" {
#endif

// MARK: Peers
//
// One peer is one viewer. The Mac always offers: H.264 video, Opus audio and a
// data channel. No function here blocks on the network.

typedef struct srtc_peer srtc_peer;

typedef enum {
    /// `value` is a srtc_state.
    SRTC_EVENT_STATE = 0,
    /// All ICE candidates are known. May never come when a STUN or TURN server
    /// is unreachable, so callers need a time limit of their own.
    SRTC_EVENT_GATHERED = 1,
    /// The video track can take frames.
    SRTC_EVENT_VIDEO_OPEN = 2,
    /// The viewer asks for a keyframe (PLI or FIR).
    SRTC_EVENT_KEYFRAME_REQUEST = 3,
    /// `text` is a message from the data channel.
    SRTC_EVENT_MESSAGE = 4,
    /// The data channel can take messages.
    SRTC_EVENT_CHANNEL_OPEN = 5,
    /// `value` is the viewer's bandwidth estimate (REMB) in bits per second. It
    /// follows what is being sent and says little on its own.
    SRTC_EVENT_ESTIMATE = 6,
    /// `value` is the share of video packets lost since the last report, of 256.
    SRTC_EVENT_LOSS = 7,
    /// `value` is the UDP port on this Mac. Once, before SRTC_EVENT_GATHERED.
    SRTC_EVENT_PORT = 8,
} srtc_event;

typedef enum {
    SRTC_STATE_NEW = 0,
    SRTC_STATE_CONNECTING = 1,
    SRTC_STATE_CONNECTED = 2,
    SRTC_STATE_DISCONNECTED = 3,
    SRTC_STATE_FAILED = 4,
    SRTC_STATE_CLOSED = 5,
} srtc_state;

/// Called on threads of the library, one call at a time per peer. `text` is only
/// valid during the call. Must not wait for a thread that is destroying the peer.
typedef void (*srtc_callback)(void *_Nullable context, srtc_event event, int64_t value,
                              const char *_Nullable text);

typedef struct {
    /// Host name or address of a STUN server, or NULL for none.
    const char *_Nullable stun_host;
    uint16_t stun_port;
    /// A TURN server, reached over UDP only, or NULL for none.
    const char *_Nullable turn_host;
    uint16_t turn_port;
    const char *_Nullable turn_user;
    const char *_Nullable turn_password;
    /// Local address to bind to, or NULL for all. Tests use 127.0.0.1.
    const char *_Nullable bind_address;
    /// How many sent video packets are kept for retransmission.
    uint32_t video_history;
    /// The least time in milliseconds from capture to display that the viewer is asked
    /// for, 0 for none.
    uint32_t playout_delay;
} srtc_peer_config;

/// Returns NULL if the peer cannot be set up. Nothing happens on the network,
/// and no callback comes, before srtc_peer_start.
srtc_peer *_Nullable srtc_peer_create(const srtc_peer_config *config, void *_Nullable context,
                                      srtc_callback callback);
bool srtc_peer_start(srtc_peer *peer);
/// No callback runs any more once this returns.
void srtc_peer_destroy(srtc_peer *peer);

/// Copies the offer with the candidates known so far, NUL-terminated if it fits.
/// Returns its length without the NUL, or 0 when there is none yet.
size_t srtc_peer_copy_offer(srtc_peer *peer, char *_Nullable buffer, size_t capacity);
/// Refuses answers above 16 KB, unparsable ones and a second one.
bool srtc_peer_set_answer(srtc_peer *peer, const char *sdp);

/// Nanoseconds on the clock of CMClockGetHostTimeClock.
uint64_t srtc_host_time(void);
/// The RTP timestamp for that time. Everything sent has to use it, because the
/// sender reports, which make browsers play picture and sound in step, do too.
uint32_t srtc_rtp_time(uint64_t host_time, uint32_t clock_rate);

/// `data` holds NAL units with four-byte length prefixes, SPS and PPS before each
/// keyframe. `timestamp` counts in 90 kHz.
bool srtc_peer_send_video(srtc_peer *peer, const uint8_t *data, size_t length,
                          uint32_t timestamp, bool keyframe);
/// `data` is one Opus packet of 20 ms. `timestamp` counts in 48 kHz.
bool srtc_peer_send_audio(srtc_peer *peer, const uint8_t *data, size_t length,
                          uint32_t timestamp);
bool srtc_peer_send_message(srtc_peer *peer, const char *text);

/// How the two ends reach each other, for example "host prflx" (ours, theirs). Empty until
/// connected. NUL-terminated if it fits; returns the length without the NUL.
size_t srtc_peer_copy_route(srtc_peer *peer, char *_Nullable buffer, size_t capacity);

/// Puts a slow or lossy link between all peers and their viewers, retransmissions
/// included. 0 turns a limit off. For tests: returns false in release builds.
bool srtc_set_test_link(double kilobits_per_second, double loss_percent);

/// libdatachannel's log on standard output. 0 is off, 6 is everything.
void srtc_set_log_level(int level);

// MARK: BIP-340 signatures
//
// Nostr relays only accept signed events. Arrays have fixed sizes: keys,
// auxiliary randomness and event ids 32 bytes, signatures 64.

/// False if `secret_key` is not a valid key (chance about 2^-128).
bool srtc_schnorr_public_key(const uint8_t *secret_key, uint8_t *public_key);
bool srtc_schnorr_sign(const uint8_t *secret_key, const uint8_t *message,
                       const uint8_t *auxiliary, uint8_t *signature);
bool srtc_schnorr_verify(const uint8_t *public_key, const uint8_t *_Nullable message,
                         size_t message_length, const uint8_t *signature);

#ifdef __cplusplus
}
#endif

#ifdef __clang__
#pragma clang assume_nonnull end
#endif

#endif
