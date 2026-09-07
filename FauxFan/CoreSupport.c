#include "CoreSupport.h"

#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/ps/IOPSKeys.h>
#include <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

ff_hardware ff_hardware_current(void) {
    ff_hardware hardware = {0};
    size_t size = sizeof(hardware.model);
    if (sysctlbyname("hw.model", hardware.model, &size, NULL, 0) != 0)
        hardware.model[0] = '\0';
    hardware.model[sizeof(hardware.model) - 1] = '\0';

#if defined(__arm64__)
#define HARDWARE(ids, label, ...) do {                                      \
    static const char *const models[] = ids;                                \
    static const char *const keys[] = { __VA_ARGS__ };                      \
    for (size_t i = 0; i < sizeof(models) / sizeof(models[0]); i++) {        \
        if (strcmp(hardware.model, models[i]) == 0) {                        \
            hardware.name = label;                                          \
            hardware.count = sizeof(keys) / sizeof(keys[0]);                \
            for (size_t j = 0; j < hardware.count; j++) hardware.keys[j] = keys[j]; \
            return hardware;                                                \
        }                                                                   \
    }                                                                       \
} while (0)
    HARDWARE(((const char *const[]){"MacBookAir10,1"}), "MacBook Air · M1",
             "Tp09", "Tp0T", "Tp01", "Tp05", "Tp0D", "Tp0H");
    HARDWARE(((const char *const[]){"Mac14,2", "Mac14,15"}), "MacBook Air · M2",
             "Tp1h", "Tp1t", "Tp1p", "Tp1l", "Tp01", "Tp05", "Tp09", "Tp0D");
    HARDWARE(((const char *const[]){"Mac15,12", "Mac15,13"}), "MacBook Air · M3",
             "Te05", "Te0L", "Te0P", "Te0S", "Tp01", "Tp05", "Tp0D", "Tp0H");
    HARDWARE(((const char *const[]){"Mac16,12", "Mac16,13"}), "MacBook Air · M4",
             "Te05", "Te0S", "Te09", "Te0H", "Tp01", "Tp05", "Tp09", "Tp0D");
    HARDWARE(((const char *const[]){"Mac17,3", "Mac17,4"}), "MacBook Air · M5",
             "Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", "Tp0O", "Tp0R",
             "Tp0U", "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p",
             "Tp0u", "Tp0y");
#undef HARDWARE
#endif
    static char unsupported[96];
    (void)snprintf(unsupported, sizeof(unsupported), "Unsupported Mac · %s", hardware.model);
    hardware.name = unsupported;
    return hardware;
}

void ff_temperatures(const ff_hardware *hardware, double values[20]) {
    for (size_t i = 0; i < 20; i++) values[i] = NAN;
    if (hardware == NULL || hardware->count == 0 || !ff_smc_open()) return;
    double fans = ff_smc_read("FNum");
    if (isfinite(fans) && fans > 0) return;
    bool any = false;
    size_t count = hardware->count < 20 ? hardware->count : 20;
    for (size_t i = 0; i < count; i++) {
        double value = ff_smc_read(hardware->keys[i]);
        if (isfinite(value) && value >= 10 && value <= 125) {
            values[i] = value;
            any = true;
        }
    }
    if (!any) ff_smc_close();
}

static bool dictionary_mode(CFDictionaryRef preferences, CFStringRef source, bool *mode) {
    if (preferences == NULL || CFGetTypeID(preferences) != CFDictionaryGetTypeID()) return false;
    CFTypeRef profile = CFDictionaryGetValue(preferences, source);
    if (profile == NULL || CFGetTypeID(profile) != CFDictionaryGetTypeID()) return false;
    CFTypeRef value = CFDictionaryGetValue((CFDictionaryRef)profile, CFSTR("LowPowerMode"));
    if (value == NULL) return false;
    if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
        *mode = CFBooleanGetValue((CFBooleanRef)value);
        return true;
    }
    if (CFGetTypeID(value) != CFNumberGetTypeID()) return false;
    double number;
    if (!CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &number) ||
        !isfinite(number) || (number != 0.0 && number != 1.0)) return false;
    *mode = number == 1.0;
    return true;
}

bool ff_power_parse(CFDictionaryRef preferences, ff_power *power) {
    ff_power result;
    if (power == NULL ||
        !dictionary_mode(preferences, CFSTR("Battery Power"), &result.battery) ||
        !dictionary_mode(preferences, CFSTR("AC Power"), &result.charger)) return false;
    *power = result;
    return true;
}

bool ff_power_parse_text(const char *text, ff_power *power) {
    if (text == NULL || power == NULL) return false;
    ff_power result = {0};
    bool have_battery = false, have_charger = false;
    enum { NONE, BATTERY, CHARGER } section = NONE;
    char *copy = strdup(text);
    if (copy == NULL) return false;
    char *cursor = copy;
    for (char *line; (line = strsep(&cursor, "\n")) != NULL;) {
        while (*line == ' ' || *line == '\t' || *line == '\r') line++;
        char *end = line + strlen(line);
        while (end > line && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '\r')) *--end = '\0';
        if (strcmp(line, "Battery Power:") == 0) section = BATTERY;
        else if (strcmp(line, "AC Power:") == 0) section = CHARGER;
        else if (end > line && end[-1] == ':') section = NONE;

        char key[32], value[32], extra;
        if (sscanf(line, "%31s %31s %c", key, value, &extra) == 2 &&
            strcmp(key, "lowpowermode") == 0) {
            if (strcmp(value, "0") != 0 && strcmp(value, "1") != 0) {
                if (section == BATTERY) have_battery = false;
                else if (section == CHARGER) have_charger = false;
            } else {
                bool enabled = value[0] == '1';
                if (section == BATTERY) result.battery = enabled, have_battery = true;
                else if (section == CHARGER) result.charger = enabled, have_charger = true;
            }
        }
    }
    free(copy);
    if (!have_battery || !have_charger) return false;
    *power = result;
    return true;
}

static void set_error(char error[512], const char *message) {
    if (error != NULL) (void)snprintf(error, 512, "%s", message != NULL ? message : "Unknown error.");
}

static double monotonic_seconds(void) {
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return (double)time.tv_sec + (double)time.tv_nsec / 1000000000.0;
}

static bool run_process(const char *path, char *const argv[], char output[65536], char error[512]) {
    int pipes[2];
    if (pipe(pipes) != 0) { set_error(error, strerror(errno)); return false; }
    posix_spawn_file_actions_t actions;
    int action_error = posix_spawn_file_actions_init(&actions);
    if (action_error != 0) {
        close(pipes[0]); close(pipes[1]); set_error(error, strerror(action_error)); return false;
    }
    if (action_error == 0) action_error = posix_spawn_file_actions_adddup2(&actions, pipes[1], STDOUT_FILENO);
    if (action_error == 0) action_error = posix_spawn_file_actions_adddup2(&actions, pipes[1], STDERR_FILENO);
    if (action_error == 0) action_error = posix_spawn_file_actions_addclose(&actions, pipes[0]);
    if (action_error == 0) action_error = posix_spawn_file_actions_addclose(&actions, pipes[1]);
    if (action_error != 0) {
        posix_spawn_file_actions_destroy(&actions);
        close(pipes[0]); close(pipes[1]); set_error(error, strerror(action_error)); return false;
    }
    pid_t pid;
    int spawn_error = posix_spawn(&pid, path, &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(pipes[1]);
    if (spawn_error != 0) { close(pipes[0]); set_error(error, strerror(spawn_error)); return false; }
    (void)fcntl(pipes[0], F_SETFL, fcntl(pipes[0], F_GETFL) | O_NONBLOCK);
    size_t used = 0;
    int status = 0;
    bool exited = false, eof = false, timed_out = false;
    double deadline = monotonic_seconds() + 8.0;
    while (!exited || !eof) {
        char buffer[4096];
        ssize_t amount;
        while ((amount = read(pipes[0], buffer, sizeof(buffer))) > 0) {
            size_t room = 65535 - used;
            size_t keep = (size_t)amount < room ? (size_t)amount : room;
            memcpy(output + used, buffer, keep);
            used += keep;
        }
        if (amount == 0) eof = true;
        if (!exited) {
            pid_t waited = waitpid(pid, &status, WNOHANG);
            if (waited == pid) exited = true;
            else if (waited < 0 && errno != EINTR) { exited = true; status = -1; }
        }
        if (exited && eof) break;
        int remaining = (int)((deadline - monotonic_seconds()) * 1000.0);
        if (exited && remaining <= 0) break;
        if (!exited && remaining <= 0) {
            (void)kill(pid, SIGKILL);
            while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
            exited = true; timed_out = true;
        }
        struct pollfd descriptor = { pipes[0], POLLIN | POLLHUP, 0 };
        (void)poll(&descriptor, 1, exited ? 10 : (remaining < 100 ? remaining : 100));
    }
    close(pipes[0]);
    output[used] = '\0';
    while (used > 0 && (output[used - 1] == ' ' || output[used - 1] == '\t' ||
                        output[used - 1] == '\r' || output[used - 1] == '\n')) output[--used] = '\0';
    if (timed_out) { set_error(error, "The power command timed out."); return false; }
    if (status == -1 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        set_error(error, output[0] != '\0' ? output : "The power command failed.");
        return false;
    }
    if (error != NULL) error[0] = '\0';
    return true;
}

bool ff_power_read(ff_power *power, bool fresh, char error[512]) {
    if (power == NULL) { set_error(error, "Invalid power settings destination."); return false; }
    if (!fresh) {
        CFDictionaryRef preferences = ff_copy_power_preferences();
        if (preferences != NULL) {
            bool parsed = ff_power_parse(preferences, power);
            CFRelease(preferences);
            if (parsed) { if (error != NULL) error[0] = '\0'; return true; }
        }
    }
    char output[65536];
    char *const argv[] = { "/usr/bin/pmset", "-g", "custom", NULL };
    if (!run_process(argv[0], argv, output, error)) return false;
    if (!ff_power_parse_text(output, power)) {
        set_error(error, "Could not read both power profiles. Automation is paused.");
        return false;
    }
    return true;
}

bool ff_power_set(bool enabled, char error[512]) {
    char output[65536];
    char *const on[] = { "/usr/bin/sudo", "-n", "/usr/bin/pmset", "-a", "lowpowermode", "1", NULL };
    char *const off[] = { "/usr/bin/sudo", "-n", "/usr/bin/pmset", "-a", "lowpowermode", "0", NULL };
    if (!run_process("/usr/bin/sudo", enabled ? on : off, output, error)) return false;
    ff_power actual;
    if (!ff_power_read(&actual, true, error)) return false;
    if ((enabled && (!actual.battery || !actual.charger)) ||
        (!enabled && (actual.battery || actual.charger))) {
        set_error(error, "macOS did not apply the requested power mode.");
        return false;
    }
    return true;
}

bool ff_power_active(ff_power power) {
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (info != NULL) {
        CFStringRef source = IOPSGetProvidingPowerSourceType(info);
        bool result;
        if (source != NULL && CFEqual(source, CFSTR(kIOPSBatteryPowerValue))) result = power.battery;
        else if (source != NULL && CFEqual(source, CFSTR(kIOPSACPowerValue))) result = power.charger;
        else result = power.battery || power.charger;
        CFRelease(info);
        return result;
    }
    return power.battery || power.charger;
}
