// Per-login, unprivileged headless core. No AppKit, Foundation, Swift or UI.
#include "CoreSupport.h"
#include "CoreIPC.h"
#include "ThermalPolicy.h"
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

static ff_hardware hardware;
static ff_snapshot state;
static ff_policy policy;
static double visible_until, profiles_at, last_wall, next_sample;

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static bool save(void) {
#ifndef FF_CORE_TESTING
    CFPreferencesSetAppValue(CFSTR("automationEnabled"), state.enabled ? kCFBooleanTrue : kCFBooleanFalse, CFSTR("dev.fauxfan.app"));
    CFPreferencesSetAppValue(CFSTR("ownsLowPower"), state.owns ? kCFBooleanTrue : kCFBooleanFalse, CFSTR("dev.fauxfan.app"));
    if (!CFPreferencesAppSynchronize(CFSTR("dev.fauxfan.app"))) {
        state.enabled = false;
        strlcpy(state.error, "Cannot save cooling ownership. Automation paused; reopen the app to recover.", sizeof(state.error));
        return false;
    }
#endif
    return true;
}

static void failure(void) {
    state.enabled = false;
    save(); // Keep ownership journaled when a write or restore fails.
}

static double hottest(void) {
    double result = NAN;
    for (size_t i = 0; i < 20; i++) if (isfinite(state.values[i])) result = fmax(result, state.values[i]);
    return result;
}

static void cadence(void) {
    bool visible = now() < visible_until;
    state.interval = state.supported && (visible || state.enabled || state.owns)
        ? ff_policy_interval(&policy, hottest(), state.owns, visible, state.active, now()) : 0;
    state.hold = policy.hold_duration;
}

static bool profiles(bool fresh) {
    ff_power power;
    char error[512] = {0};
    if (!ff_power_read(&power, fresh, error)) {
        strlcpy(state.error, error, sizeof(state.error));
        state.profiles_valid = false;
        failure();
        return false;
    }
    state.profiles_valid = true;
    state.battery = power.battery;
    state.charger = power.charger;
    state.active = ff_power_active(power);
    profiles_at = now();
    return true;
}

static bool restore(void) {
    if (!state.owns) return true;
    if (!profiles(true)) return false;
    // Respect externally edited/mixed profiles. Only undo our still-matching cycle.
    if (state.battery && state.charger) {
        if (!ff_power_set(false, state.error)) { failure(); return false; }
        state.battery = state.charger = state.active = false;
    }
    state.owns = false;
    ff_policy_disabled(&policy, now());
    return save();
}

static void sample(bool fresh_details) {
    if (!state.supported) return;
    ff_temperatures(&hardware, state.values);
    double time = now(), wall = CFAbsoluteTimeGetCurrent();
    if (last_wall && wall - last_wall > 15) ff_policy_sample(&policy, NAN, time, state.owns);
    last_wall = wall;
    int decision = ff_policy_sample(&policy, hottest(), time, state.owns);
    bool transition = state.enabled && (decision == 1 || (decision == 2 && state.owns));
    if (fresh_details || !state.profiles_valid || time - profiles_at >= (time < visible_until ? 5 : 40) || transition) {
        if (!profiles(transition)) return;
    } else {
        state.active = ff_power_active((ff_power){state.battery, state.charger});
    }
    if (state.owns && !(state.battery && state.charger)) {
        state.owns = state.enabled = false;
        ff_policy_init(&policy);
        strlcpy(state.error, "Power settings changed outside Faux Fan. Automation paused to respect your choice.", sizeof(state.error));
        save();
        return;
    }
    if (state.enabled && decision == 1 && !state.battery && !state.charger) {
        state.owns = true;
        if (!save()) return; // Journal BEFORE the privileged write.
        if (!ff_power_set(true, state.error)) { failure(); return; }
        state.battery = state.charger = state.active = true;
        ff_policy_enabled(&policy, now());
    } else if (state.enabled && decision == 2 && state.owns) {
        restore();
    }
}

static void command(uint32_t request) {
    switch (request) {
    case FF_STATUS: break; // No sensor work for a hidden UI status request.
    case FF_VISIBLE: {
        bool opening = now() >= visible_until;
        visible_until = now() + 8; // Lease expires even if the UI crashes while tracking.
        // Heartbeats return snapshots, not duplicate sensor/profile polls.
        if (opening || !next_sample || now() >= next_sample) {
            sample(opening);
            next_sample = 0;
        }
        break;
    }
    case FF_HIDDEN:
        visible_until = 0;
        next_sample = 0;
        break;
    case FF_ENABLE:
        sample(true);
        if (!state.supported || !isfinite(hottest()) || !state.profiles_valid) {
            strlcpy(state.error, "Valid CPU sensors and both power profiles are required to enable cooling.", sizeof(state.error));
            break;
        }
        state.error[0] = 0;
        ff_policy_init(&policy);
        if (state.owns) ff_policy_enabled(&policy, now());
        state.enabled = true;
        save();
        next_sample = 0;
        break;
    case FF_PAUSE:
    case FF_STOP:
        state.error[0] = 0;
        state.enabled = false;
        if (save() && restore()) state.stopped = request == FF_STOP;
        next_sample = 0;
        break;
    default:
        strlcpy(state.error, "Unknown core command. Reopen a matching version of Faux Fan.", sizeof(state.error));
    }
    cadence();
}

static void initialize(void) {
    hardware = ff_hardware_current();
    state.version = FF_PROTOCOL;
    state.supported = hardware.count > 0;
    strlcpy(state.model, hardware.model, sizeof(state.model));
    strlcpy(state.name, hardware.name, sizeof(state.name));
    for (size_t i = 0; i < 20; i++) {
        state.values[i] = NAN;
        if (i < hardware.count) strlcpy(state.keys[i], hardware.keys[i], sizeof(state.keys[i]));
    }
    ff_policy_init(&policy);
#ifndef FF_CORE_TESTING
    state.enabled = state.supported && CFPreferencesGetAppBooleanValue(CFSTR("automationEnabled"), CFSTR("dev.fauxfan.app"), NULL);
    state.owns = state.supported && CFPreferencesGetAppBooleanValue(CFSTR("ownsLowPower"), CFSTR("dev.fauxfan.app"), NULL);
#endif
    if (state.owns) ff_policy_enabled(&policy, now());
    if (state.enabled || state.owns) sample(true);
    cadence();
}

int main(int argc, char **argv) {
    if (getuid() == 0 || getuid() != geteuid()) return 1;
    char path[104];
#ifdef FF_CORE_TESTING
    if ((argc != 2 && argc != 3) || (argc == 3 && strcmp(argv[2], "--daemon")) ||
        strlcpy(path, argv[1], sizeof(path)) >= sizeof(path)) return 1;
    bool detach = argc == 3;
#else
    if (argc > 2 || (argc == 2 && strcmp(argv[1], "--daemon") != 0) || !ff_core_socket_path(path)) return 1;
    bool detach = argc == 2;
#endif
    // A separate lock file survives socket replacement and closes the startup race.
    char lock_path[112];
    snprintf(lock_path, sizeof(lock_path), "%s.lock", path);
    int lock = open(lock_path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    struct stat st;
    if (lock < 0 || fstat(lock, &st) || st.st_uid != getuid() || !S_ISREG(st.st_mode) ||
        (st.st_mode & 077) || flock(lock, LOCK_EX | LOCK_NB)) return 1;
    if (detach) {
        // Detach before initializing CoreFoundation/IOKit. The launcher exits;
        // the core survives the UI and is reaped by launchd when it eventually exits.
        pid_t child = fork();
        if (child < 0) return 1;
        if (child > 0) return 0;
        if (setsid() < 0) _exit(1);
        child = fork();
        if (child < 0) _exit(1);
        if (child > 0) _exit(0);
        int null = open("/dev/null", O_RDWR);
        if (null < 0) _exit(1);
        for (int i = 0; i < 3; i++) dup2(null, i);
        if (null > 2) close(null);
    }
    umask(077);
    int server = socket(AF_UNIX, SOCK_STREAM, 0);
    int queue = kqueue();
    if (server < 0 || queue < 0) return 1;
    fcntl(server, F_SETFD, FD_CLOEXEC);
    fcntl(queue, F_SETFD, FD_CLOEXEC);
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    strlcpy(address.sun_path, path, sizeof(address.sun_path));
    unlink(path); // Only the lock holder may replace a stale socket.
    if (bind(server, (struct sockaddr *)&address, sizeof(address)) || listen(server, 4)) return 1;
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, SIG_IGN);
    signal(SIGINT, SIG_IGN);
    struct kevent64_s events[3];
    EV_SET64(&events[0], server, EVFILT_READ, EV_ADD, 0, 0, 0, 0, 0);
    EV_SET64(&events[1], SIGTERM, EVFILT_SIGNAL, EV_ADD, 0, 0, 0, 0, 0);
    EV_SET64(&events[2], SIGINT, EVFILT_SIGNAL, EV_ADD, 0, 0, 0, 0, 0);
    if (kevent64(queue, events, 3, NULL, 0, 0, NULL) < 0) return 1;
    initialize();
    while (!state.stopped) {
        cadence();
        struct kevent64_s timer;
        double delay = 0;
        if (state.interval > 0) {
            if (!next_sample) next_sample = now() + state.interval;
            delay = fmax(0.001, next_sample - now());
        }
        // An abandoned menu lease must expire even with automation disabled.
        if (visible_until > now() && (!delay || visible_until - now() < delay)) delay = visible_until - now();
        if (delay) {
            double tolerance = ff_policy_tolerance(state.interval, now() < visible_until);
            EV_SET64(&timer, 1, EVFILT_TIMER, EV_ADD | EV_ONESHOT, NOTE_LEEWAY, (int64_t)(delay * 1000), 0, 0, (uint64_t)(tolerance * 1000));
            if (kevent64(queue, &timer, 1, NULL, 0, 0, NULL) < 0) break;
        } else {
            EV_SET64(&timer, 1, EVFILT_TIMER, EV_DELETE, 0, 0, 0, 0, 0);
            kevent64(queue, &timer, 1, NULL, 0, 0, NULL);
        }
        struct kevent64_s event;
        if (kevent64(queue, NULL, 0, &event, 1, 0, NULL) < 0) { if (errno == EINTR) continue; break; }
        if (event.filter == EVFILT_SIGNAL) command(FF_STOP);
        else if (event.filter == EVFILT_TIMER) {
            cadence();
            if (state.interval > 0) sample(false);
            next_sample = 0;
        } else if (event.filter == EVFILT_READ) {
            int client = accept(server, NULL, NULL);
            if (client < 0) continue;
            fcntl(client, F_SETFD, FD_CLOEXEC);
            ff_core_socket_options(client);
            struct timeval timeout = {1, 0};
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
            uid_t uid; gid_t gid;
            uint32_t request;
            if (!getpeereid(client, &uid, &gid) && uid == getuid() && ff_core_transfer(client, &request, sizeof(request), false)) {
                command(request);
                ff_core_transfer(client, &state, sizeof(state), true);
            }
            close(client);
        }
    }
    ff_smc_close();
    close(server);
    unlink(path);
    close(queue);
    close(lock);
    return state.stopped ? 0 : 1;
}
