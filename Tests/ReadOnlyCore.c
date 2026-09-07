// Real SMC/profile reads, but no preferences and no possible power-setting writes.
// Use an isolated socket path argument, optionally followed by --daemon.
#define FF_CORE_TESTING 1
#define ff_power_set denied_power_write
#include "../Core/main.c"
#undef ff_power_set

bool denied_power_write(bool enabled, char error[512]) {
    (void)enabled;
    strlcpy(error, "Read-only fixture: power writes are disabled.", 512);
    return false;
}
