// Matched read-only workload for MemoryBaseline.swift. Never starts the real core.
#include "CoreSupport.h"
#include <math.h>
#include <stdio.h>
#include <sys/resource.h>
#include <unistd.h>

int main(void) {
    sleep(5); // Capture the initialized language/process baseline before hardware I/O.
    ff_hardware hardware = ff_hardware_current();
    double values[20], hottest = NAN;
    ff_power power = {0};
    char error[512] = {0};
    int valid = 0, profiles = 0;
    for (int sample = 0; sample < 5; sample++) {
        ff_temperatures(&hardware, values);
        hottest = NAN;
        for (int i = 0; i < 20; i++)
            if (isfinite(values[i])) hottest = isnan(hottest) ? values[i] : fmax(hottest, values[i]);
        if (isfinite(hottest)) valid++;
        if (sample == 0 || sample == 4) profiles += ff_power_read(&power, false, error);
        sleep(10);
    }
    ff_smc_close();
    struct rusage usage;
    getrusage(RUSAGE_SELF, &usage);
    double cpu = usage.ru_utime.tv_sec + usage.ru_utime.tv_usec / 1e6 +
                 usage.ru_stime.tv_sec + usage.ru_stime.tv_usec / 1e6;
    printf("valid_samples=%d profiles=%d hottest=%.2f cpu_seconds=%.6f\n", valid, profiles, hottest, cpu);
    return valid == 5 && profiles == 2 ? 0 : 1;
}
