#ifndef SL_RENEW_H
#define SL_RENEW_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int32_t (*sl_twofa_cb_t)(void *ctx, const char *prompt_json, char *out_code_buf, size_t buf_len);
typedef void (*sl_progress_cb_t)(void *ctx, int32_t percent, const char *message);

const char *sl_renew_ping(void);
void sl_string_free(char *ptr);

int32_t sl_apple_login(
    const char *apple_id,
    const char *password,
    const char *pro_key,
    const char *device_udid,
    const char *api_base_url,
    const char *storage_dir,
    sl_twofa_cb_t twofa_cb,
    void *ctx,
    char **out_message
);

int32_t sl_refresh_cert_only(
    const char *apple_id,
    const char *password,
    const char *pro_key,
    const char *device_udid,
    const char *api_base_url,
    const char *storage_dir,
    sl_twofa_cb_t twofa_cb,
    sl_progress_cb_t progress_cb,
    void *ctx,
    char **out_message
);

int32_t sl_self_renew_install(
    const char *apple_id,
    const char *password,
    const char *pro_key,
    const char *device_udid,
    const char *api_base_url,
    const char *storage_dir,
    const char *bundle_app_path,
    const char *rp_pairing_path,
    const char *lockdown_pairing_path,
    const char *target_ip,
    sl_twofa_cb_t twofa_cb,
    sl_progress_cb_t progress_cb,
    void *ctx,
    char **out_message
);

int32_t sl_backup_create_zip(
    const char *src_dir,
    const char *dest_zip,
    const char *skip_prefixes_csv,
    char **out_message
);

int32_t sl_backup_extract_zip(
    const char *src_zip,
    const char *dest_dir,
    char **out_message
);

#ifdef __cplusplus
}
#endif

#endif /* SL_RENEW_H */

