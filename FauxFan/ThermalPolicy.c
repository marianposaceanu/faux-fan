#include "ThermalPolicy.h"

#include <math.h>

void ff_policy_init(ff_policy *policy) {
    policy->hold_duration = 120.0;
    policy->cooling_since = NAN;
    policy->hot_since = NAN;
    policy->cool_since = NAN;
    policy->last_sample = NAN;
    policy->last_release = NAN;
    policy->previous = NAN;
    policy->trend = 0.0;
}

int ff_policy_sample(ff_policy *policy, double temperature, double now, bool owns) {
    if (!isfinite(temperature)) {
        policy->hot_since = NAN;
        policy->cool_since = NAN;
        policy->previous = NAN;
        policy->last_sample = NAN;
        return 0;
    }

    const double gap = isnan(policy->last_sample) ? 0.0 : now - policy->last_sample;
    if (gap > 15.0) {
        policy->hot_since = NAN;
        policy->cool_since = NAN;
        policy->previous = NAN;
    }
    policy->trend = gap > 0.0 && gap <= 15.0
        ? (temperature - (isnan(policy->previous) ? temperature : policy->previous)) / gap
        : 0.0;
    policy->previous = temperature;
    policy->last_sample = now;

    if (owns) {
        policy->hot_since = NAN;
        if (temperature < 70.0 && policy->trend <= 0.1) {
            if (isnan(policy->cool_since)) policy->cool_since = now;
        } else {
            policy->cool_since = NAN;
        }
        if (!isnan(policy->cooling_since) && !isnan(policy->cool_since) &&
            now - policy->cooling_since >= policy->hold_duration &&
            now - policy->cool_since >= 45.0) {
            return 2;
        }
    } else {
        policy->cool_since = NAN;
        if (temperature > 80.0) {
            if (isnan(policy->hot_since)) policy->hot_since = now;
            if (temperature >= 90.0 || now - policy->hot_since >= 6.0) return 1;
        } else {
            policy->hot_since = NAN;
        }
    }
    return 0;
}

void ff_policy_enabled(ff_policy *policy, double now) {
    if (!isnan(policy->last_release) && now - policy->last_release < 600.0) {
        policy->hold_duration = fmin(600.0, policy->hold_duration * 2.0);
    } else {
        policy->hold_duration = 120.0;
    }
    policy->cooling_since = now;
    policy->hot_since = NAN;
    policy->cool_since = NAN;
}

void ff_policy_disabled(ff_policy *policy, double now) {
    policy->last_release = now;
    policy->cooling_since = NAN;
    policy->hot_since = NAN;
    policy->cool_since = NAN;
}

double ff_policy_interval(const ff_policy *policy, double temperature, bool owns,
                          bool menu_visible, bool low_power_active, double now) {
    if (!menu_visible) {
        if (low_power_active) {
            if (owns && !isnan(policy->cooling_since) && !isnan(temperature) &&
                temperature < 70.0 &&
                now - policy->cooling_since >= policy->hold_duration - 45.0) {
                return 2.0;
            }
            return 40.0;
        }
        return owns || (!isnan(temperature) ? temperature : 0.0) >= 75.0 ? 2.0 : 10.0;
    }
    if (isnan(temperature)) return 5.0;
    return owns || temperature >= 75.0 ? 2.0 : 5.0;
}

double ff_policy_tolerance(double interval, bool menu_visible) {
    return !menu_visible && interval >= 10 ? interval * 0.1 : 0.3;
}
