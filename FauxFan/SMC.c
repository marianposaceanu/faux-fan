// Read-only AppleSMC client. Wire ABI documented by Apple's PowerManagement-211
// pmconfigd/PrivateLib.c. No SMC writes are implemented.
#include "SMC.h"
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

CFDictionaryRef ff_copy_power_preferences(void) {
    // Private SPI used by pmset -g custom. Resolve optionally so its removal
    // cannot prevent launch; the Swift caller retains a subprocess fallback.
    typedef CFDictionaryRef (*CopyPreferences)(void);
    CopyPreferences copy = (CopyPreferences)dlsym(RTLD_DEFAULT, "IOPMCopyPMPreferences");
    return copy ? copy() : NULL;
}

typedef struct {
    uint32_t key;
    struct { uint8_t major, minor, build, reserved; uint16_t release; } version;
    struct { uint16_t version, length; uint32_t cpu, gpu, memory; } limits;
    struct { uint32_t size, type; uint8_t attributes; } info;
    uint8_t result, status, command;
    uint32_t index;
    uint8_t bytes[32];
} Message;
_Static_assert(sizeof(Message) == 80, "AppleSMC ABI must be 80 bytes");
static io_connect_t connection;
// Metadata is immutable for a connection. Keep a bounded cache large enough
// for every supported Air's CPU keys plus FNum; never cache failed lookups.
static struct { uint32_t key, size, type; uint8_t attributes; } metadata[32];
static size_t metadata_count;

bool ff_smc_open(void) {
    if (connection) return true;
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return false;
    kern_return_t result = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    return result == KERN_SUCCESS;
}

void ff_smc_close(void) {
    if (connection) IOServiceClose(connection);
    connection = 0;
    metadata_count = 0;
}

static uint32_t code(const char *s) {
    return (uint32_t)s[0] << 24 | (uint32_t)s[1] << 16 | (uint32_t)s[2] << 8 | (uint32_t)s[3];
}

static bool call(Message *input, Message *output) {
    size_t size = sizeof(*output);
    return IOConnectCallStructMethod(connection, 2, input, sizeof(*input), output, &size) == KERN_SUCCESS
        && size == sizeof(*output) && output->result == 0;
}

double ff_smc_read(const char *key) {
    if (!connection || strlen(key) != 4) return NAN;
    Message input = {0}, output = {0};
    input.key = code(key);
    size_t index = 0;
    while (index < metadata_count && metadata[index].key != input.key) index++;
    if (index < metadata_count) {
        input.info.size = metadata[index].size;
        input.info.type = metadata[index].type;
        input.info.attributes = metadata[index].attributes;
    } else {
        input.command = 9; // Get key metadata once per connection.
        if (!call(&input, &output) || output.info.size > 32) return NAN;
        input.info = output.info;
        if (metadata_count < sizeof(metadata) / sizeof(metadata[0])) {
            metadata[index].key = input.key;
            metadata[index].size = input.info.size;
            metadata[index].type = input.info.type;
            metadata[index].attributes = input.info.attributes;
            metadata_count++;
        }
    }
    input.command = 5; // Read bytes.
    if (!call(&input, &output)) return NAN;
    if (input.info.type == code("flt ") && input.info.size == 4) {
        float value;
        memcpy(&value, output.bytes, sizeof(value));
        return value;
    }
    if (input.info.type == code("sp78") && input.info.size == 2)
        return (int16_t)((uint16_t)output.bytes[0] << 8 | output.bytes[1]) / 256.0;
    if (input.info.type == code("ui8 ") && input.info.size == 1) return output.bytes[0];
    return NAN;
}
