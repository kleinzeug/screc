// The other end of a connection, for tools/live-harness only: answers an offer
// on 127.0.0.1 and counts what arrives. Not part of the app.
#ifndef SCREC_RTC_LOOPBACK_H
#define SCREC_RTC_LOOPBACK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct srtc_loopback srtc_loopback;

typedef struct {
    bool connected;
    uint32_t video_packets;
    uint32_t audio_packets;
    uint32_t messages;
} srtc_loopback_counts;

srtc_loopback *_Nullable srtc_loopback_create(const char *_Nonnull offer);
void srtc_loopback_destroy(srtc_loopback *_Nonnull loopback);
/// Same rules as srtc_peer_copy_offer; 0 until all candidates are known.
size_t srtc_loopback_copy_answer(srtc_loopback *_Nonnull loopback, char *_Nullable buffer,
                                 size_t capacity);
srtc_loopback_counts srtc_loopback_get_counts(srtc_loopback *_Nonnull loopback);
bool srtc_loopback_request_keyframe(srtc_loopback *_Nonnull loopback);
bool srtc_loopback_send_message(srtc_loopback *_Nonnull loopback, const char *_Nonnull text);

#ifdef __cplusplus
}
#endif

#endif
