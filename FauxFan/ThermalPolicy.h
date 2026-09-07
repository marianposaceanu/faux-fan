#ifndef FAUX_FAN_THERMAL_POLICY_H
#define FAUX_FAN_THERMAL_POLICY_H

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ff_policy {
    double hold_duration;
    double cooling_since;
    double hot_since;
    double cool_since;
    double last_sample;
    double last_release;
    double previous;
    double trend;
} ff_policy;

void ff_policy_init(ff_policy *policy);
int ff_policy_sample(ff_policy *policy, double temperature, double now, bool owns);
void ff_policy_enabled(ff_policy *policy, double now);
void ff_policy_disabled(ff_policy *policy, double now);
double ff_policy_interval(const ff_policy *policy, double temperature, bool owns,
                          bool menu_visible, bool low_power_active, double now);
double ff_policy_tolerance(double interval, bool menu_visible);

#ifdef __cplusplus
}
#endif

#endif
