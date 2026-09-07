// Developer tool for an explicitly supplied fixture socket. Never uses the live socket by default.
#include "CoreIPC.h"
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    if (argc != 3) return 1;
    ff_snapshot snapshot;
    char error[512] = {0};
    if (!ff_core_request(argv[1], (uint32_t)atoi(argv[2]), &snapshot, error)) {
        fprintf(stderr, "%s\n", error);
        return 1;
    }
    printf("enabled=%d owns=%d interval=%.0f stopped=%d CPU=%.1f error=%s\n",
           snapshot.enabled, snapshot.owns, snapshot.interval, snapshot.stopped, snapshot.values[0], snapshot.error);
    return 0;
}
