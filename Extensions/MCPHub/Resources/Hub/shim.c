// One blocking relay per agent. No language runtime or server processes here.
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

int main(void) {
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    const char *home = getenv("HOME");
    if (!home || snprintf(address.sun_path, sizeof address.sun_path,
        "%s/Library/Application Support/XNotch/mcp/hub.sock", home) >= sizeof address.sun_path)
        return 1;
    if (connect(fd, (struct sockaddr *)&address, sizeof address)) {
        perror("XNotch MCP Hub");
        return 1;
    }
    struct pollfd ends[] = {{STDIN_FILENO, POLLIN, 0}, {fd, POLLIN, 0}};
    while (poll(ends, 2, -1) > 0) {
        for (int i = 0; i < 2; i++) {
            if (!ends[i].revents) continue;
            char buf[16384];
            ssize_t count = read(ends[i].fd, buf, sizeof buf);
            if (count <= 0) return count < 0;
            for (ssize_t offset = 0; offset < count;) {
                ssize_t n = write(i ? STDOUT_FILENO : fd, buf + offset, count - offset);
                if (n <= 0) return 1;
                offset += n;
            }
        }
    }
    return 1;
}
