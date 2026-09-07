#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { FF_STATUS = 1, FF_VISIBLE, FF_HIDDEN, FF_ENABLE, FF_PAUSE, FF_STOP };
#define FF_PROTOCOL 1
typedef struct {
    uint32_t version;
    bool enabled, owns, supported, profiles_valid, battery, charger, active, stopped;
    char model[64], name[96], keys[20][5];
    double values[20], interval, hold;
    char error[512];
} ff_snapshot;

bool ff_core_socket_path(char path[104]);
bool ff_core_request(const char *path, uint32_t command, ff_snapshot *snapshot, char error[512]);
bool ff_core_transfer(int fd, void *bytes, size_t count, bool writing);
void ff_core_socket_options(int fd);
