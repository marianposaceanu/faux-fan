#define FF_CORE_TESTING 1
#define main core_main
#include "../Core/main.c"
#undef main

#include <assert.h>
#include <stdio.h>
#include <sys/wait.h>

ff_hardware ff_hardware_current(void) {
    ff_hardware result = {.name = "Fake CPU", .count = 1};
    strlcpy(result.model, "FakeModel1,1", sizeof(result.model));
    result.keys[0] = "TC0P";
    return result;
}
void ff_temperatures(const ff_hardware *unused, double values[20]) {
    (void)unused;
    static int readings;
    for (size_t i = 0; i < 20; i++) values[i] = NAN;
    values[0] = 55 + (++readings * 0.1);
}
bool ff_power_read(ff_power *power, bool fresh, char error[512]) {
    (void)fresh; (void)error;
    *power = (ff_power){false, false};
    return true;
}
bool ff_power_set(bool enabled, char error[512]) { (void)enabled; (void)error; return true; }
bool ff_power_active(ff_power power) { return power.battery || power.charger; }
void ff_smc_close(void) {}

static pid_t launch(const char *path, bool detach) {
    pid_t pid = fork();
    assert(pid >= 0);
    if (!pid) {
        char *argv[] = {"CoreIntegration", (char *)path, "--daemon", NULL};
        _exit(core_main(detach ? 3 : 2, argv));
    }
    return pid;
}

int main(void) {
    char directory[] = "/tmp/faux-fan-core.XXXXXX";
    assert(mkdtemp(directory));
    char path[104], lock_path[112], error[512] = {0};
    assert(snprintf(path, sizeof(path), "%s/core.sock", directory) < (int)sizeof(path));
    assert(snprintf(lock_path, sizeof(lock_path), "%s.lock", path) < (int)sizeof(lock_path));

    pid_t core = launch(path, false);
    ff_snapshot snapshot;
    bool connected = false;
    for (int i = 0; i < 100 && !connected; i++) {
        connected = ff_core_request(path, FF_STATUS, &snapshot, error);
        if (!connected) usleep(10000);
    }
    assert(connected && snapshot.supported && snapshot.version == FF_PROTOCOL);

    /* An incomplete client must not take down the server. */
    int abandoned = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(abandoned >= 0);
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    strlcpy(address.sun_path, path, sizeof(address.sun_path));
    assert(connect(abandoned, (struct sockaddr *)&address, sizeof(address)) == 0);
    close(abandoned);
    assert(ff_core_request(path, FF_STATUS, &snapshot, error));

    pid_t contender = launch(path, false);
    int status;
    assert(waitpid(contender, &status, 0) == contender);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 1);

    assert(ff_core_request(path, FF_STOP, &snapshot, error) && snapshot.stopped);
    assert(waitpid(core, &status, 0) == core);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    assert(access(path, F_OK) != 0);

    // The actual daemonization path: the launcher exits but monitoring survives.
    pid_t launcher = launch(path, true);
    assert(waitpid(launcher, &status, 0) == launcher && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    connected = false;
    for (int i = 0; i < 100 && !connected; i++) {
        connected = ff_core_request(path, FF_ENABLE, &snapshot, error);
        if (!connected) usleep(10000);
    }
    assert(connected && snapshot.enabled);
    double first = snapshot.values[0];
    assert(ff_core_request(path, FF_HIDDEN, &snapshot, error) && snapshot.enabled && snapshot.interval == 10);
    sleep(12); // No UI/client connection during a full background sample interval plus leeway.
    assert(ff_core_request(path, FF_STATUS, &snapshot, error) && snapshot.enabled && snapshot.values[0] > first);
    assert(ff_core_request(path, FF_STOP, &snapshot, error) && snapshot.stopped);
    for (int i = 0; i < 100 && access(path, F_OK) == 0; i++) usleep(10000);
    assert(access(path, F_OK) != 0);
    assert(unlink(lock_path) == 0);
    assert(rmdir(directory) == 0);
    puts("CoreIntegration: passed");
    return 0;
}
