#include "../FauxFan/ThermalPolicy.h"

#include <assert.h>
#include <math.h>

int main(void) {
    ff_policy policy;
    ff_policy_init(&policy);
    assert(ff_policy_sample(&policy, 80, 0, false) == 0);
    assert(ff_policy_sample(&policy, 81, 2, false) == 0);
    assert(ff_policy_sample(&policy, 82, 6, false) == 0);
    assert(ff_policy_sample(&policy, 83, 8, false) == 1);
    ff_policy_enabled(&policy, 8);
    for (double now = 10; now < 128; now += 2)
        assert(ff_policy_sample(&policy, 65, now, true) == 0);
    assert(ff_policy_sample(&policy, 65, 128, true) == 2);
    ff_policy_disabled(&policy, 128);
    assert(ff_policy_sample(&policy, 90, 130, false) == 1);
    ff_policy_enabled(&policy, 130);
    assert(policy.hold_duration == 240);

    ff_policy_init(&policy);
    assert(ff_policy_sample(&policy, 85, 0, false) == 0);
    assert(ff_policy_sample(&policy, NAN, 4, false) == 0);
    assert(ff_policy_sample(&policy, 85, 8, false) == 0);
    assert(ff_policy_sample(&policy, 85, 100, false) == 0);
    assert(ff_policy_interval(&policy, 50, false, false, false, 0) == 10);
    assert(ff_policy_interval(&policy, 78, false, false, false, 0) == 2);
    assert(ff_policy_interval(&policy, 85, false, false, true, 0) == 40);
    return 0;
}
