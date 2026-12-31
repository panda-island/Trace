#include <stdint.h>

typedef struct LimiterHevEngine LimiterHevEngine;
typedef void (*LimiterHevStarted)(void *context);

LimiterHevEngine *limiter_hev_create(void);
void limiter_hev_destroy(LimiterHevEngine *engine);
int limiter_hev_run(LimiterHevEngine *engine, const uint8_t *config, uint32_t length,
                    int tunnel_fd, LimiterHevStarted started, void *context);
void limiter_hev_stop(LimiterHevEngine *engine);
