/* Lifecycle adapter for the pinned HevSocks5Tunnel dependency. */
#include "LimiterHevEngine.h"
#include "../../ThirdParty/hev-socks5-tunnel/src/hev-config.h"
#include "../../ThirdParty/hev-socks5-tunnel/src/misc/hev-logger.h"
#include "../../ThirdParty/hev-socks5-tunnel/src/core/src/hev-socks5-logger.h"
#include <pthread.h>
#include <stdbool.h>
#include <stdlib.h>

/* These Hev/lwIP entry points are linked from the same pinned source target. */
extern void lwip_init(void);
extern int hev_task_system_init(void);
extern void hev_task_system_fini(void);
extern int hev_socks5_tunnel_init(int fd);
extern int hev_socks5_tunnel_run(void);
extern void hev_socks5_tunnel_stop(void);
extern void hev_socks5_tunnel_fini(void);
extern void hev_socks5_set_connect_timeout(int timeout);
extern void hev_socks5_set_tcp_timeout(int timeout);
extern void hev_socks5_set_udp_timeout(int timeout);
extern void hev_socks5_set_udp_recv_buffer_size(int size);

struct LimiterHevEngine {
    pthread_mutex_t mutex;
    bool running;
    bool stopping;
};

/* The dependency uses global tunnel state, so only one worker can own it. */
static pthread_mutex_t worker = PTHREAD_MUTEX_INITIALIZER;

LimiterHevEngine *limiter_hev_create(void) {
    LimiterHevEngine *engine = calloc(1, sizeof(*engine));
    if (engine && pthread_mutex_init(&engine->mutex, NULL)) {
        free(engine);
        return NULL;
    }
    return engine;
}

void limiter_hev_destroy(LimiterHevEngine *engine) {
    pthread_mutex_destroy(&engine->mutex);
    free(engine);
}

void limiter_hev_stop(LimiterHevEngine *engine) {
    pthread_mutex_lock(&engine->mutex);
    if (!engine->stopping) {
        engine->stopping = true;
        if (engine->running) hev_socks5_tunnel_stop();
    }
    pthread_mutex_unlock(&engine->mutex);
}

int limiter_hev_run(LimiterHevEngine *engine, const uint8_t *config, uint32_t length,
                    int tunnel_fd, LimiterHevStarted started, void *context) {
    pthread_mutex_lock(&worker);
    int result = hev_config_init_from_str(config, length);
    if (result < 0) goto release_worker;

    hev_socks5_set_connect_timeout(hev_config_get_misc_connect_timeout());
    hev_socks5_set_tcp_timeout(hev_config_get_misc_tcp_read_write_timeout());
    hev_socks5_set_udp_timeout(hev_config_get_misc_udp_read_write_timeout());
    hev_socks5_set_udp_recv_buffer_size(hev_config_get_misc_udp_recv_buffer_size());

    result = hev_logger_init(HEV_LOGGER_UNSET, "/dev/null");
    if (result < 0) goto release_config;
    result = hev_socks5_logger_init(HEV_SOCKS5_LOGGER_UNSET, "/dev/null");
    if (result < 0) goto release_logger;
    result = hev_task_system_init();
    if (result < 0) goto release_socks_logger;

    lwip_init();
    result = hev_socks5_tunnel_init(tunnel_fd);
    if (result < 0) goto release_tasks;

    pthread_mutex_lock(&engine->mutex);
    bool should_run = !engine->stopping;
    engine->running = should_run;
    pthread_mutex_unlock(&engine->mutex);
    if (should_run) {
        started(context);
        result = hev_socks5_tunnel_run();
        pthread_mutex_lock(&engine->mutex);
        engine->running = false;
        pthread_mutex_unlock(&engine->mutex);
    }
    hev_socks5_tunnel_fini();

release_tasks:
    hev_task_system_fini();
release_socks_logger:
    hev_socks5_logger_fini();
release_logger:
    hev_logger_fini();
release_config:
    hev_config_fini();
release_worker:
    pthread_mutex_unlock(&worker);
    return result;
}
