#ifndef GARGANTUA_CEF_BRIDGE_H
#define GARGANTUA_CEF_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__GNUC__)
#define GARGANTUA_CEF_EXPORT __attribute__((visibility("default")))
#else
#define GARGANTUA_CEF_EXPORT
#endif

// Stable C boundary between Swift and the separately versioned Objective-C++/CEF helper.
#define GARGANTUA_CEF_ABI_VERSION 4

typedef struct GargantuaCEFHost GargantuaCEFHost;
typedef struct GargantuaCEFSession GargantuaCEFSession;

typedef struct {
    uint32_t size;
    uint32_t abi_version;
    const char *framework_path;
    const char *subprocess_path;
    const char *root_cache_path;
    const char *locale;
    const char *log_file;
} GargantuaCEFHostConfiguration;

typedef struct {
    uint32_t size;
    const char *session_id;
    const char *profile_id;
    const char *cache_path;
    const char *proxy_url;
    const char *proxy_credential;
    const char *dashboard_transport_prefix;
    uint8_t ephemeral;
    uint8_t enables_developer_tools;
    uint8_t java_script_enabled;
    uint8_t images_enabled;
    uint8_t local_storage_enabled;
    uint8_t extensions_enabled;
} GargantuaCEFSessionConfiguration;

typedef void (*GargantuaCEFEventCallback)(
    const char *session_id,
    const uint8_t *json,
    uint64_t json_length,
    void *context
);

GARGANTUA_CEF_EXPORT uint32_t gargantua_cef_abi_version(void);
GARGANTUA_CEF_EXPORT const char *gargantua_cef_chromium_version(void);

GARGANTUA_CEF_EXPORT int32_t gargantua_cef_create_host(
    const GargantuaCEFHostConfiguration *configuration,
    GargantuaCEFEventCallback callback,
    void *context,
    GargantuaCEFHost **out_host
);

GARGANTUA_CEF_EXPORT int32_t gargantua_cef_create_session(
    GargantuaCEFHost *host,
    const GargantuaCEFSessionConfiguration *configuration,
    GargantuaCEFSession **out_session
);

GARGANTUA_CEF_EXPORT void *gargantua_cef_native_view(GargantuaCEFSession *session);
GARGANTUA_CEF_EXPORT int32_t gargantua_cef_send_json(
    GargantuaCEFSession *session,
    const uint8_t *json,
    uint64_t length
);
GARGANTUA_CEF_EXPORT void gargantua_cef_close_session(GargantuaCEFSession *session);
GARGANTUA_CEF_EXPORT void gargantua_cef_shutdown_host(GargantuaCEFHost *host);

#ifdef __cplusplus
}
#endif

#endif
