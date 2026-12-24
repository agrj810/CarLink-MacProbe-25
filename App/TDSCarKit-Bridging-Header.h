#include "TDSCarKitCrypto.h"
#import "DirectAccessoryTransport.h"


#include <stdbool.h>

#include <stddef.h>
#include <stdint.h>
// CarLink 直连 ABI（OpenXPlay-Stream oxp-clink / carmode_link）
struct CMCarLinkSession;
typedef void (*cm_link_event_callback)(uint64_t token, const char *message);
struct CMCarLinkSession *cm_link_open(const char *local, const char *peer, uint16_t port,
                                      const char *peer_id, const char *device_id,
                                      const char *directory, uint64_t token,
                                      cm_link_event_callback callback);
bool cm_link_format(struct CMCarLinkSession *session, const uint8_t *config, size_t length);
void cm_link_video(struct CMCarLinkSession *session, const uint8_t *data, size_t length, int64_t pts_ms, bool key);
void cm_link_music(struct CMCarLinkSession *session, const uint8_t *data, size_t length, int64_t pts_us);
void cm_link_reply(struct CMCarLinkSession *session, uint64_t token, const char *value);
void cm_link_cancel(struct CMCarLinkSession *session);
bool cm_link_request_receiver_home(struct CMCarLinkSession *session);
void cm_link_free(struct CMCarLinkSession *session);

// CarMode CarLink-only 扩展：通话语音下行 + 车机麦克风上行
bool cm_link_voice_config(struct CMCarLinkSession *session, uint32_t stream, uint32_t sample_rate, uint8_t channels);
void cm_link_voice_stop(struct CMCarLinkSession *session, uint32_t stream);
void cm_link_voice_packet(struct CMCarLinkSession *session, uint32_t stream, const uint8_t *data, size_t length, int64_t pts_ms);
bool cm_link_microphone(struct CMCarLinkSession *session, uint32_t stream, bool enabled, uint32_t sample_rate, uint8_t channels);
