#ifndef SL_EASYTIER_MOBILE_H
#define SL_EASYTIER_MOBILE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Callback invoked whenever the normalized MobileState JSON snapshot changes.
 *
 * Threading & Reentrancy:
 *   May be invoked concurrently on background worker threads. Implementations
 *   MUST NOT retain `state_json` after returning (copy it if dispatching
 *   asynchronously) and MUST NOT synchronously call blocking control functions
 *   (`sl_et_start`, `sl_et_stop`, `sl_et_destroy`, `sl_et_select_target`,
 *   `sl_et_clear_target`, `sl_et_refresh_peers`, `sl_et_warmup_peers`,
 *   `sl_et_wait_for_direct`, `sl_et_probe_host`, `sl_et_is_proxying_loopback`)
 *   from inside this callback; always dispatch asynchronously to your own
 *   thread/queue. Only `sl_et_state_json` (and `sl_et_string_free`) is safe to
 *   call synchronously from inside this callback.
 *
 * Lifetime guarantee:
 *   Once `sl_et_destroy(handle)` returns, this callback is guaranteed NEVER to
 *   be invoked again for that handle.
 */
typedef void (*sl_et_state_cb)(void *user_data, const char *state_json);

/**
 * Creates a new pure-userspace EasyTier mobile engine handle.
 *
 * @param state_dir Optional UTF-8 directory path used to persist the node's
 *                  stable `instance_id` UUID (may be NULL or empty).
 * @param cb        Optional state-change callback (may be NULL).
 * @param user_data Opaque pointer forwarded verbatim to `cb`.
 * @return Non-NULL opaque handle on success, or NULL if runtime initialization fails.
 */
void *sl_et_create(const char *state_dir, sl_et_state_cb cb, void *user_data);

/**
 * Starts (or restarts) the EasyTier instance using a JSON configuration string:
 *   {
 *     "networkName": "sl-...",
 *     "networkSecret": "...",
 *     "peers": ["tcp://host:11010", "udp://[240e:...]:11010"],
 *     "hostname": "iPhone-sl-mobile"
 *   }
 *
 * Enforces BYO Node mode: rejects empty networkName/networkSecret or empty/invalid peers.
 *
 * @return NULL on success, or a newly allocated UTF-8 error string that the
 *         caller MUST free with `sl_et_string_free`.
 */
char *sl_et_start(void *handle, const char *config_json);

/**
 * Stops the running EasyTier instance, clears any active loopback forwarders,
 * and emits a "stopped" state snapshot. Safe to call repeatedly or when stopped.
 */
void sl_et_stop(void *handle);

/**
 * Stops the engine, tears down its internal Tokio runtime, and frees `handle`.
 * Guarantees `cb` will NEVER be invoked after `sl_et_destroy` returns.
 * Passing NULL is a no-op.
 */
void sl_et_destroy(void *handle);

/**
 * Returns the latest normalized MobileState JSON snapshot as a newly allocated
 * UTF-8 string (caller MUST free with `sl_et_string_free`), or NULL if `handle` is NULL.
 */
char *sl_et_state_json(void *handle);

/**
 * Immediately refreshes peer/route snapshots and triggers 47980 discovery for
 * online SideLantern peers (bypassing discovery cooldown).
 */
void sl_et_refresh_peers(void *handle);

/**
 * Triggers non-blocking overlay warmup / hole-punch probes and fast status burst
 * for a JSON array of IPv4 strings (e.g. `["10.126.126.2"]`).
 */
void sl_et_warmup_peers(void *handle, const char *ips_json);

/**
 * Polls peer route state up to `timeout_ms` (clamped to [0, 3000]) waiting for
 * `target_ip` to reach `connectionMode == "direct"`.
 *
 * @return Newly allocated UTF-8 mode string ("direct", "relay", or "idle") that
 *         the caller MUST free with `sl_et_string_free`.
 */
char *sl_et_wait_for_direct(void *handle, const char *target_ip, int32_t timeout_ms);

/**
 * Non-disruptive overlay TCP reachability probe to `target_ip:base_port`.
 * Does NOT disturb any active loopback proxy target.
 *
 * @return 1 if reachable, 0 otherwise.
 */
int32_t sl_et_probe_host(void *handle,
                         const char *target_ip,
                         int32_t base_port,
                         int32_t timeout_ms);

/**
 * Binds the 6 fixed GameStream loopback ports on 127.0.0.1
 * (TCP: base-5, base, base+21; UDP: base+9, base+10, base+11; never base+1)
 * forwarding to `target_ip` over EasyTier's userspace DataPlane.
 *
 * @return NULL on success, or a newly allocated UTF-8 error string that the
 *         caller MUST free with `sl_et_string_free`.
 */
char *sl_et_select_target(void *handle, const char *target_ip, int32_t base_port);

/**
 * Closes all active 127.0.0.1 loopback forwarders and clears target state.
 */
void sl_et_clear_target(void *handle);

/**
 * Reports whether all 6 loopback forwarders are currently bound and alive.
 *
 * @return 1 if proxying loopback, 0 otherwise.
 */
int32_t sl_et_is_proxying_loopback(void *handle);

/**
 * Frees any heap string returned by `sl_et_*` functions. Passing NULL is a no-op.
 */
void sl_et_string_free(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* SL_EASYTIER_MOBILE_H */
