#include <Security/Security.h>
#include <dispatch/dispatch.h>
#include <signal.h>
#include <unistd.h>

// Keep the pressure source alive for the lifetime of the daemon.
void observe_pressure(void) {
    static dispatch_source_t source;
    source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
        DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_event_handler(source, ^{ kill(getpid(), SIGUSR1); });
    dispatch_resume(source);
}

// Each import uses fresh account IDs. Never replace a previous registry's credentials.
static const char service[] = "dev.levi.XNotch.MCP";
int store_launch(const char *id, const char *json) {
    return SecKeychainAddGenericPassword(NULL, sizeof(service)-1, service,
        (UInt32)strlen(id), id, (UInt32)strlen(json), json, NULL);
}
int load_launch(const char *id, char *out, unsigned capacity) {
    UInt32 size;
    void *bytes;
    OSStatus status = SecKeychainFindGenericPassword(NULL, sizeof(service)-1, service,
        (UInt32)strlen(id), id, &size, &bytes, NULL);
    if (status) return status;
    if (size < capacity) memcpy(out, bytes, size);
    SecKeychainItemFreeContent(NULL, bytes);
    return size < capacity ? 0 : errSecBufferTooSmall;
}
