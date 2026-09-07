#include <stddef.h>
#include "CoreIPC.h"
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

bool ff_core_socket_path(char path[104]) {
    char directory[104];
    size_t length = confstr(_CS_DARWIN_USER_TEMP_DIR, directory, sizeof(directory));
    if (!length || length + strlen("dev.fauxfan") >= sizeof(directory)) return false;
    strlcat(directory, "dev.fauxfan", sizeof(directory));
    if (mkdir(directory, 0700) != 0 && errno != EEXIST) return false;
    struct stat st;
    if (lstat(directory, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != getuid() ||
        (st.st_mode & 077) != 0) return false;
    return snprintf(path, 104, "%s/core.sock", directory) < 104;
}

void ff_core_socket_options(int fd) {
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    struct timeval timeout = {30, 0}; // A transition can require several bounded pmset calls.
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
}

bool ff_core_transfer(int fd, void *bytes, size_t count, bool writing) {
    char *cursor = bytes;
    while (count) {
        ssize_t n = writing ? send(fd, cursor, count, 0) : recv(fd, cursor, count, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        cursor += n;
        count -= (size_t)n;
    }
    return true;
}

bool ff_core_request(const char *path, uint32_t command, ff_snapshot *snapshot, char error[512]) {
    char default_path[104];
    if (!path) {
        if (!ff_core_socket_path(default_path)) {
            snprintf(error, 512, "Cannot access the private core socket directory.");
            return false;
        }
        path = default_path;
    }
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    if (strlcpy(address.sun_path, path, sizeof(address.sun_path)) >= sizeof(address.sun_path)) return false;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return false;
    ff_core_socket_options(fd);
    uid_t uid; gid_t gid;
    bool ok = connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0 &&
        getpeereid(fd, &uid, &gid) == 0 && uid == getuid() &&
        ff_core_transfer(fd, &command, sizeof(command), true) &&
        ff_core_transfer(fd, snapshot, sizeof(*snapshot), false) && snapshot->version == FF_PROTOCOL;
    close(fd);
    if (!ok) snprintf(error, 512, "Cannot connect to the Faux Fan core. Reopen the app to reconnect; power settings were not changed by the UI.");
    return ok;
}
