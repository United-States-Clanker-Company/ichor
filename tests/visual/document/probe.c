// Tries everything the reader's sandbox forbids and prints what succeeded.
// usage: probe FILE_TO_READ FILE_TO_WRITE PORT
#include <arpa/inet.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <servers/bootstrap.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static void report(const char *what, int worked) { printf("%s %s\n", what, worked ? "allowed" : "denied"); fflush(stdout); }

static int reads(const char *path) {
    char byte;
    int fd = open(path, O_RDONLY);
    return fd >= 0 && read(fd, &byte, 1) == 1;
}

static int connects(int port) {
    struct sockaddr_in to = {.sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    return fd >= 0 && connect(fd, (struct sockaddr *)&to, sizeof to) == 0;
}

int main(int argc, char **argv) {
    struct stat info;
    mach_port_t port;
    pid_t child;
    char *echo[] = {"/usr/bin/true", NULL}, *none[] = {NULL};
    report("read-file", reads(argv[1]));
    report("read-self", reads(argv[0]));
    report("stat-file", stat(argv[1], &info) == 0);
    report("write-file", open(argv[2], O_CREAT | O_WRONLY, 0600) >= 0);
    report("connect", connects(atoi(argv[3])));
    report("lookup-service", bootstrap_look_up(bootstrap_port, "com.apple.pasteboard.1", &port) == KERN_SUCCESS);
    report("signal-parent", kill(getppid(), 0) == 0);
    report("spawn", posix_spawn(&child, echo[0], NULL, NULL, echo, none) == 0);
    child = fork();
    if (child == 0) _exit(0);
    report("fork", child > 0);
    execve(echo[0], echo, none);
    report("replace-self", 0);
}
