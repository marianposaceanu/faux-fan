#include <stdbool.h>
#include <CoreFoundation/CoreFoundation.h>
bool ff_smc_open(void);
void ff_smc_close(void);
double ff_smc_read(const char *key);
CFDictionaryRef ff_copy_power_preferences(void) CF_RETURNS_RETAINED;
