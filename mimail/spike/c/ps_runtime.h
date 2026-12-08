#ifndef PS_RUNTIME_H
#define PS_RUNTIME_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef long (*ps_host_callback)(
    void *ctx,
    const char *name,
    const char *args_json,
    char *out,
    size_t out_cap
);

/* Returns bytes written to out, or -1 (bad args/panic), -2 (out too small). */
long ps_run(
    const char *source,
    const char *input_json,
    ps_host_callback host_cb,
    void *ctx,
    unsigned mode, /* 0 = agent, 1 = stored rule */
    char *out,
    size_t out_cap
);

unsigned ps_abi_version(void);

#ifdef __cplusplus
}
#endif

#endif
