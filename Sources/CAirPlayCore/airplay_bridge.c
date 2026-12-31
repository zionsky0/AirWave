#include "include/CAirPlayCore.h"
#include "raop.h"
#include "dnssd.h"
#include "logger.h"

#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <pthread.h>
#include <unistd.h>
#include <sys/select.h>

struct airplay_bridge_s {
    raop_t *raop;
    dnssd_t *dnssd;
    airplay_bridge_callbacks_t cbs;
    char *server_name;
    char *password;
    uint8_t hw_addr[6];
    char hw_addr_str[18];
    bool audio_only;
    uint16_t base_port;
    uint16_t bound_port;
    bool running;
    pthread_t dnssd_thread;
    bool dnssd_thread_started;
    pthread_mutex_t lock;
};

static pthread_once_t g_ntp_once = PTHREAD_ONCE_INIT;
static void init_ntp_once(void) {
    ntp_global_init();
}

static void bridge_log(airplay_bridge_t *b, int level, const char *msg) {
    if (b && b->cbs.on_log && msg) {
        b->cbs.on_log(b->cbs.context, level, msg);
    }
}

static void cb_raop_log(void *cls, int level, const char *msg) {
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    bridge_log(b, level, msg);
}

static void cb_audio_process(void *cls, raop_ntp_t *ntp, audio_decode_struct *data) {
    (void)ntp;
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    if (!b || !data || !data->data || data->data_len <= 0) return;
    if (b->cbs.on_audio_packet) {
        b->cbs.on_audio_packet(
            b->cbs.context,
            data->data,
            data->data_len,
            data->ct,
            data->rtp_time,
            data->seqnum,
            data->ntp_time_remote,
            data->ntp_time_local
        );
    }
}

static void cb_video_process(void *cls, raop_ntp_t *ntp, video_decode_struct *data) {
    (void)cls; (void)ntp; (void)data;
}

static void cb_video_pause(void *cls) { (void)cls; }
static void cb_video_resume(void *cls) { (void)cls; }
static void cb_conn_feedback(void *cls) { (void)cls; }
static void cb_video_reset(void *cls, reset_type_t reset_type) { (void)cls; (void)reset_type; }
static int cb_video_set_codec_and_size(void *cls, video_codec_t codec,
                                       unsigned short ws, unsigned short hs,
                                       unsigned short xo, unsigned short yo,
                                       unsigned short w, unsigned short h) {
    (void)cls; (void)codec; (void)ws; (void)hs; (void)xo; (void)yo; (void)w; (void)h;
    return 0;
}
static double cb_audio_set_client_volume(void *cls) {
    (void)cls;
    return 0.0; /* 0.0 dB = 100% initial client volume */
}
static void cb_on_video_play(void *cls, const char *location, const float start_position) {
    (void)cls; (void)location; (void)start_position;
}
static void cb_on_video_scrub(void *cls, const float position) { (void)cls; (void)position; }
static void cb_on_video_rate(void *cls, const float rate) { (void)cls; (void)rate; }
static void cb_on_video_stop(void *cls) { (void)cls; }
static void cb_on_video_acquire_playback_info(void *cls, playback_info_t *info) {
    (void)cls;
    if (info) memset(info, 0, sizeof(*info));
}
static float cb_on_video_playlist_remove(void *cls) { (void)cls; return 0.0f; }

static void cb_audio_get_format(void *cls,
                                unsigned char *ct,
                                unsigned short *spf,
                                bool *usingScreen,
                                bool *isMedia,
                                uint64_t *audioFormat) {
    (void)usingScreen; (void)isMedia; (void)audioFormat;
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    if (!b) return;
    uint8_t codec = ct ? *ct : 2;
    uint16_t frames = spf ? *spf : 352;
    if (b->cbs.on_audio_format) {
        b->cbs.on_audio_format(b->cbs.context, codec, frames);
    }
}

static void cb_audio_flush(void *cls) {
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    if (b && b->cbs.on_audio_flush) {
        b->cbs.on_audio_flush(b->cbs.context);
    }
}

static void cb_audio_set_volume(void *cls, float volume) {
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    if (b && b->cbs.on_audio_volume) {
        b->cbs.on_audio_volume(b->cbs.context, volume);
    }
}

static void cb_audio_set_metadata(void *cls, const void *buffer, int buflen) {
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    if (b && b->cbs.on_audio_metadata && buffer && buflen > 0) {
        b->cbs.on_audio_metadata(b->cbs.context, (const uint8_t *)buffer, buflen);
    }
}

static void cb_audio_set_coverart(void *cls, const void *buffer, int buflen) {
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    if (b && b->cbs.on_audio_coverart && buffer && buflen > 0) {
        b->cbs.on_audio_coverart(b->cbs.context, (const uint8_t *)buffer, buflen);
    }
}

static void cb_audio_set_progress(void *cls, uint32_t *start, uint32_t *curr, uint32_t *end) {
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    if (b && b->cbs.on_audio_progress) {
        b->cbs.on_audio_progress(
            b->cbs.context,
            start ? *start : 0,
            curr ? *curr : 0,
            end ? *end : 0
        );
    }
}

static void cb_report_client_request(void *cls, char *deviceid, char *model, char *name, bool *admit) {
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    if (admit) *admit = true;
    if (b && b->cbs.on_client_connected) {
        b->cbs.on_client_connected(
            b->cbs.context,
            deviceid ? deviceid : "",
            model ? model : "",
            name ? name : "Apple Device"
        );
    }
}

static void cb_conn_destroy(void *cls) {
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    if (b && b->cbs.on_client_disconnected) {
        b->cbs.on_client_disconnected(b->cbs.context);
    }
}

static void cb_conn_reset(void *cls, int reason) {
    (void)reason;
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    if (b && b->cbs.on_client_disconnected) {
        b->cbs.on_client_disconnected(b->cbs.context);
    }
}

static void cb_display_pin(void *cls, char *pin) {
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    if (b && b->cbs.on_display_pin && pin) {
        b->cbs.on_display_pin(b->cbs.context, pin);
    }
}

static const char *cb_passwd(void *cls, int *len) {
    airplay_bridge_t *b = (airplay_bridge_t *)cls;
    if (!b || !b->password || b->password[0] == '\0') {
        if (len) *len = 0;
        return NULL;
    }
    if (len) *len = (int)strlen(b->password);
    return b->password;
}

static void *dnssd_service_loop(void *arg) {
    airplay_bridge_t *b = (airplay_bridge_t *)arg;
    while (1) {
        pthread_mutex_lock(&b->lock);
        bool keep_running = b->running;
        dnssd_t *dnssd = b->dnssd;
        pthread_mutex_unlock(&b->lock);
        if (!keep_running || !dnssd) break;

        int fd_raop = dnssd_get_service_fd(dnssd, DNSSD_SERVICE_RAOP);
        int fd_airplay = dnssd_get_service_fd(dnssd, DNSSD_SERVICE_AIRPLAY);
        if (fd_raop < 0 && fd_airplay < 0) {
            usleep(200000);
            continue;
        }

        fd_set rfds;
        FD_ZERO(&rfds);
        int maxfd = -1;
        if (fd_raop >= 0) {
            FD_SET(fd_raop, &rfds);
            if (fd_raop > maxfd) maxfd = fd_raop;
        }
        if (fd_airplay >= 0) {
            FD_SET(fd_airplay, &rfds);
            if (fd_airplay > maxfd) maxfd = fd_airplay;
        }

        struct timeval tv;
        tv.tv_sec = 0;
        tv.tv_usec = 250000;
        int ret = select(maxfd + 1, &rfds, NULL, NULL, &tv);
        if (ret > 0) {
            if (fd_raop >= 0 && FD_ISSET(fd_raop, &rfds)) {
                dnssd_process_service(dnssd, DNSSD_SERVICE_RAOP);
            }
            if (fd_airplay >= 0 && FD_ISSET(fd_airplay, &rfds)) {
                dnssd_process_service(dnssd, DNSSD_SERVICE_AIRPLAY);
            }
        }
    }
    return NULL;
}

airplay_bridge_t *airplay_bridge_create(const char *server_name,
                                        const uint8_t hw_addr[6],
                                        const char *password,
                                        bool audio_only,
                                        uint16_t base_port,
                                        const airplay_bridge_callbacks_t *callbacks) {
    pthread_once(&g_ntp_once, init_ntp_once);

    airplay_bridge_t *b = (airplay_bridge_t *)calloc(1, sizeof(airplay_bridge_t));
    if (!b) return NULL;

    pthread_mutex_init(&b->lock, NULL);
    b->server_name = strdup((server_name && server_name[0]) ? server_name : "MacBook AirWave");
    b->password = (password && password[0]) ? strdup(password) : NULL;
    memcpy(b->hw_addr, hw_addr, 6);
    snprintf(b->hw_addr_str, sizeof(b->hw_addr_str),
             "%02X:%02X:%02X:%02X:%02X:%02X",
             hw_addr[0], hw_addr[1], hw_addr[2],
             hw_addr[3], hw_addr[4], hw_addr[5]);
    b->audio_only = audio_only;
    b->base_port = base_port;
    if (callbacks) {
        b->cbs = *callbacks;
    }

    raop_callbacks_t rcbs;
    memset(&rcbs, 0, sizeof(rcbs));
    rcbs.cls = b;
    rcbs.audio_process = cb_audio_process;
    rcbs.video_process = cb_video_process;
    rcbs.video_pause = cb_video_pause;
    rcbs.video_resume = cb_video_resume;
    rcbs.conn_feedback = cb_conn_feedback;
    rcbs.video_reset = cb_video_reset;
    rcbs.video_set_codec_and_size = cb_video_set_codec_and_size;
    rcbs.audio_set_client_volume = cb_audio_set_client_volume;
    rcbs.audio_get_format = cb_audio_get_format;
    rcbs.audio_flush = cb_audio_flush;
    rcbs.audio_set_volume = cb_audio_set_volume;
    rcbs.audio_set_metadata = cb_audio_set_metadata;
    rcbs.audio_set_coverart = cb_audio_set_coverart;
    rcbs.audio_set_progress = cb_audio_set_progress;
    rcbs.report_client_request = cb_report_client_request;
    rcbs.conn_destroy = cb_conn_destroy;
    rcbs.conn_reset = cb_conn_reset;
    rcbs.display_pin = cb_display_pin;
    rcbs.on_video_play = cb_on_video_play;
    rcbs.on_video_scrub = cb_on_video_scrub;
    rcbs.on_video_rate = cb_on_video_rate;
    rcbs.on_video_stop = cb_on_video_stop;
    rcbs.on_video_acquire_playback_info = cb_on_video_acquire_playback_info;
    rcbs.on_video_playlist_remove = cb_on_video_playlist_remove;
    if (b->password) {
        rcbs.passwd = cb_passwd;
    }

    b->raop = raop_init(&rcbs);
    if (!b->raop) {
        airplay_bridge_destroy(b);
        return NULL;
    }

    raop_set_log_callback(b->raop, cb_raop_log, b);
    raop_set_log_level(b->raop, LOGGER_INFO);

    /* nohold=1 lets a new client smoothly take over this channel if needed */
    if (raop_init2(b->raop, 1, b->hw_addr_str, "") != 0) {
        bridge_log(b, LOGGER_ERR, "raop_init2 failed");
        airplay_bridge_destroy(b);
        return NULL;
    }

    if (b->audio_only) {
        raop_set_plist(b->raop, "audioOnly", 1);
    }
    if (b->password) {
        raop_set_plist(b->raop, "pin", 1);
    }

    return b;
}

int airplay_bridge_start(airplay_bridge_t *b, uint16_t *out_port) {
    if (!b || !b->raop) return -1;

    pthread_mutex_lock(&b->lock);
    if (b->running) {
        if (out_port) *out_port = b->bound_port;
        pthread_mutex_unlock(&b->lock);
        return 0;
    }
    pthread_mutex_unlock(&b->lock);

    unsigned short port = b->base_port;
    if (raop_start_httpd(b->raop, &port) != 1) {
        bridge_log(b, LOGGER_ERR, "raop_start_httpd failed");
        return -2;
    }

    int dnssd_err = 0;
    unsigned char pin_pw = b->password ? 1 : 0;
    b->dnssd = dnssd_init(b->server_name,
                          (int)strlen(b->server_name),
                          (const char *)b->hw_addr,
                          6,
                          pin_pw,
                          &dnssd_err);
    if (!b->dnssd || dnssd_err != 0) {
        bridge_log(b, LOGGER_ERR, "dnssd_init failed");
        raop_stop_httpd(b->raop);
        return -3;
    }

#if defined(__APPLE__) && defined(UXPLAY_HAVE_APPLE_P2P)
    dnssd_set_peer_to_peer(b->dnssd, 1);
#endif

    if (b->audio_only) {
        /* Disable video/screen-mirroring bits while keeping AirPlay 2 audio active */
        dnssd_set_airplay_features(b->dnssd, 0, 0);
        dnssd_set_airplay_features(b->dnssd, 1, 0);
        dnssd_set_airplay_features(b->dnssd, 7, 0);
    }

    raop_set_dnssd(b->raop, b->dnssd);

    if (dnssd_register_raop(b->dnssd, port) != 0) {
        bridge_log(b, LOGGER_ERR, "dnssd_register_raop failed");
    }
    if (dnssd_register_airplay(b->dnssd, port) != 0) {
        bridge_log(b, LOGGER_ERR, "dnssd_register_airplay failed");
    }

    pthread_mutex_lock(&b->lock);
    b->bound_port = port;
    b->running = true;
    pthread_mutex_unlock(&b->lock);

    if (pthread_create(&b->dnssd_thread, NULL, dnssd_service_loop, b) == 0) {
        b->dnssd_thread_started = true;
    }

    if (out_port) *out_port = port;
    return 0;
}

void airplay_bridge_stop(airplay_bridge_t *b) {
    if (!b) return;

    pthread_mutex_lock(&b->lock);
    bool was_running = b->running;
    b->running = false;
    pthread_mutex_unlock(&b->lock);

    if (b->dnssd_thread_started) {
        pthread_join(b->dnssd_thread, NULL);
        b->dnssd_thread_started = false;
    }

    if (was_running) {
        if (b->dnssd) {
            dnssd_unregister_raop(b->dnssd);
            dnssd_unregister_airplay(b->dnssd);
            dnssd_destroy(b->dnssd);
            b->dnssd = NULL;
        }
        if (b->raop) {
            raop_stop_httpd(b->raop);
        }
    }
}

void airplay_bridge_destroy(airplay_bridge_t *b) {
    if (!b) return;
    airplay_bridge_stop(b);
    if (b->raop) {
        raop_destroy(b->raop);
        b->raop = NULL;
    }
    free(b->server_name);
    if (b->password) {
        memset(b->password, 0, strlen(b->password));
        free(b->password);
    }
    pthread_mutex_destroy(&b->lock);
    free(b);
}

bool airplay_bridge_is_running(airplay_bridge_t *b) {
    if (!b) return false;
    pthread_mutex_lock(&b->lock);
    bool r = b->running;
    pthread_mutex_unlock(&b->lock);
    return r;
}
