#define FF_CORE_TESTING 1
#define main core_main
#include "../Core/main.c"
#undef main

#include <assert.h>
#include <stdio.h>

static ff_hardware fake_hardware;
static double fake_temperature;
static ff_power fake_power;
static bool fake_read_ok, fake_set_ok;
static int fake_set_calls;
static bool fake_last_set;

ff_hardware ff_hardware_current(void) { return fake_hardware; }
void ff_temperatures(const ff_hardware *unused, double values[20]) {
    (void)unused;
    for (size_t i = 0; i < 20; i++) values[i] = NAN;
    if (fake_hardware.count) values[0] = fake_temperature;
}
bool ff_power_read(ff_power *power, bool fresh, char error[512]) {
    (void)fresh;
    if (!fake_read_ok) { strlcpy(error, "fake read failure", 512); return false; }
    *power = fake_power;
    error[0] = 0;
    return true;
}
bool ff_power_set(bool enabled, char error[512]) {
    fake_set_calls++;
    fake_last_set = enabled;
    if (!fake_set_ok) { strlcpy(error, "fake write failure", 512); return false; }
    fake_power.battery = fake_power.charger = enabled;
    return true;
}
bool ff_power_active(ff_power power) { return power.battery || power.charger; }
void ff_smc_close(void) {}

static void reset(bool supported) {
    memset(&hardware, 0, sizeof(hardware));
    memset(&state, 0, sizeof(state));
    memset(&policy, 0, sizeof(policy));
    visible_until = profiles_at = last_wall = next_sample = 0;
    fake_hardware = (ff_hardware){.name = "Fake CPU", .count = supported ? 1U : 0U};
    strlcpy(fake_hardware.model, "FakeModel1,1", sizeof(fake_hardware.model));
    fake_hardware.keys[0] = "TC0P";
    fake_temperature = 55;
    fake_power = (ff_power){false, false};
    fake_read_ok = fake_set_ok = true;
    fake_set_calls = 0;
    fake_last_set = false;
    initialize();
}

static void test_snapshot_and_missing_sensors(void) {
    reset(true);
    assert(state.version == FF_PROTOCOL && state.supported);
    assert(strcmp(state.model, "FakeModel1,1") == 0);
    assert(strcmp(state.name, "Fake CPU") == 0);
    assert(strcmp(state.keys[0], "TC0P") == 0);
    assert(isnan(state.values[0]));

    reset(false);
    command(FF_ENABLE);
    assert(!state.enabled && strstr(state.error, "Valid CPU sensors"));

    reset(true);
    fake_temperature = NAN;
    command(FF_ENABLE);
    assert(!state.enabled && strstr(state.error, "Valid CPU sensors"));
}

static void test_hide_and_manual_profiles(void) {
    reset(true);
    state.enabled = state.owns = true;
    fake_power = (ff_power){true, true};
    command(FF_HIDDEN);
    assert(state.enabled && state.owns && fake_set_calls == 0);

    reset(true);
    fake_power = (ff_power){true, true}; /* Manually enabled: not ours. */
    state.battery = state.charger = state.active = true;
    state.profiles_valid = true;
    command(FF_PAUSE);
    assert(fake_set_calls == 0 && !state.owns && !state.enabled);

    reset(true);
    fake_power = (ff_power){true, true};
    state.enabled = state.owns = true;
    command(FF_PAUSE);
    assert(fake_set_calls == 1 && !fake_last_set && !state.owns && !state.stopped);

    reset(true);
    fake_power = (ff_power){true, true};
    state.enabled = state.owns = true;
    command(FF_STOP);
    assert(fake_set_calls == 1 && !fake_last_set && !state.owns && state.stopped);
}

static void test_external_change_and_failed_restore(void) {
    reset(true);
    state.enabled = state.owns = true;
    fake_power = (ff_power){true, false};
    sample(true);
    assert(!state.enabled && !state.owns && fake_set_calls == 0);
    assert(strstr(state.error, "outside Faux Fan"));

    reset(true);
    state.enabled = state.owns = true;
    fake_power = (ff_power){true, true};
    fake_set_ok = false;
    command(FF_STOP);
    assert(!state.stopped && !state.enabled && state.owns);
    assert(fake_set_calls == 1 && strstr(state.error, "fake write failure"));
    sample(true);
    assert(strstr(state.error, "fake write failure")); // A later successful read must not erase the failure.
}

static void test_full_cycle(void) {
    reset(true);
    command(FF_ENABLE);
    fake_temperature = 90;
    sample(true);
    assert(state.enabled && state.owns && fake_set_calls == 1 && fake_last_set);
    assert(fake_power.battery && fake_power.charger);
    command(FF_HIDDEN);
    assert(state.owns && state.interval == 40);
    fake_temperature = 65;
    policy.cooling_since = now() - 125;
    policy.cool_since = now() - 46;
    policy.last_sample = now() - 2;
    policy.previous = 65;
    sample(true);
    assert(!state.owns && state.enabled && fake_set_calls == 2 && !fake_last_set);
}

static void test_expired_visible_lease(void) {
    reset(true);
    state.enabled = true;
    state.values[0] = 55;
    state.profiles_valid = true;
    visible_until = now() + 5;
    cadence();
    assert(state.interval == 5);
    visible_until = now() - 1;
    cadence();
    assert(state.interval == 10);
}

int main(void) {
    test_snapshot_and_missing_sensors();
    test_hide_and_manual_profiles();
    test_external_change_and_failed_restore();
    test_full_cycle();
    test_expired_visible_lease();
    puts("CoreChecks: passed");
    return 0;
}
