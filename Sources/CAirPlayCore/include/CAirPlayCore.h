#ifndef CAIRPLAY_CORE_H
#define CAIRPLAY_CORE_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct airplay_bridge_s airplay_bridge_t;

typedef struct airplay_bridge_callbacks_s {
    void *context;

    void (*on_audio_format)(void *ctx, uint8_t ct, uint16_t spf);
    void (*on_audio_packet)(void *ctx,
                            const uint8_t *data,
                            int len,
                            uint8_t ct,
                            uint32_t rtp_time,
                            uint16_t seqnum,
                            uint64_t ntp_remote,
                            uint64_t ntp_local);
    void (*on_audio_flush)(void *ctx);
    void (*on_audio_volume)(void *ctx, float volume_db);
    void (*on_audio_metadata)(void *ctx, const uint8_t *dmap_data, int len);
    void (*on_audio_coverart)(void *ctx, const uint8_t *img_data, int len);
    void (*on_audio_progress)(void *ctx, uint32_t start, uint32_t curr, uint32_t end);
    void (*on_client_connected)(void *ctx, const char *device_id, const char *model, const char *name);
    void (*on_client_disconnected)(void *ctx);
    void (*on_display_pin)(void *ctx, const char *pin);
    void (*on_log)(void *ctx, int level, const char *message);
} airplay_bridge_callbacks_t;

airplay_bridge_t *airplay_bridge_create(const char *server_name,
                                        const uint8_t hw_addr[6],
                                        const char *password,
                                        bool audio_only,
                                        uint16_t base_port,
                                        const airplay_bridge_callbacks_t *callbacks);

int airplay_bridge_start(airplay_bridge_t *bridge, uint16_t *out_port);
void airplay_bridge_stop(airplay_bridge_t *bridge);
void airplay_bridge_destroy(airplay_bridge_t *bridge);
bool airplay_bridge_is_running(airplay_bridge_t *bridge);

#ifdef __cplusplus
}
#endif

#endif /* CAIRPLAY_CORE_H */
