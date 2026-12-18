#ifndef BLINK_BASHKIT_H
#define BLINK_BASHKIT_H

#include <stddef.h>

// BashShell/include/blink_bashkit.h
typedef struct blink_bash blink_bash;
typedef int (*blink_bash_host_cb)(
    void *user_data,
    const char *name,
    const char *const *argv, int argc,
    const char *stdin_bytes, size_t stdin_len,
    const char *cwd,
    char **out_stdout, size_t *out_stdout_len,
    char **out_stderr, size_t *out_stderr_len,
    int *out_exit_code);
typedef void (*blink_bash_out_cb)(void *ctx, int stream, const char *bytes, size_t len);
blink_bash *blink_bash_create(const char *config_json,
    blink_bash_host_cb host_cb, blink_bash_out_cb out_cb, void *out_ctx,
    char **out_err);
int blink_bash_execute(blink_bash *h, const char *script, size_t script_len,
    int *out_exit_code, char **out_err);
void blink_bash_cancel(blink_bash *h);
void blink_bash_free(blink_bash *h);
const char *blink_bash_version(void);
// returns: 0 success, nonzero error (out_err malloc'd, freed via blink_bash_free_string)
void blink_bash_free_string(char *s);

/*
 * Host callback contract:
 * - Host callbacks run off the execute thread. On blink_bash_cancel() or
 *   exec_timeout_ms expiry the shim abandons an in-flight host callback so
 *   execute can return promptly; Blink must kill its in-flight ios_system
 *   host command when it observes cancel/timeout.
 * - blink_bash_free() waits for any in-flight host callback to return before
 *   tearing down handle state; the callback's user data/context must remain
 *   valid until then.
 * - host_cb out_stdout/out_stderr buffers must be malloc-allocated; the shim
 *   frees them with libc free (including abandoned callback results).
 */

#endif // BLINK_BASHKIT_H
