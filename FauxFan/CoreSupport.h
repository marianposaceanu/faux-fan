#pragma once

#include "SMC.h"

#include <stdbool.h>
#include <stddef.h>

typedef struct {
    char model[64];
    const char *name;
    const char *keys[20];
    size_t count;
} ff_hardware;

ff_hardware ff_hardware_current(void);
void ff_temperatures(const ff_hardware *hardware, double values[20]);

typedef struct {
    bool battery;
    bool charger;
} ff_power;

bool ff_power_parse(CFDictionaryRef preferences, ff_power *power);
bool ff_power_parse_text(const char *text, ff_power *power);
bool ff_power_read(ff_power *power, bool fresh, char error[512]);
bool ff_power_set(bool enabled, char error[512]);
bool ff_power_active(ff_power power);
