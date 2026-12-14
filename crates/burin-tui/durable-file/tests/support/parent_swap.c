// Fault injection at the real Unix publication/write syscalls. Use raw
// syscalls for the fixture's own rename so injection cannot recurse.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

static int fired;
static int flush_armed;
static int flush_fault_descriptor = -1;

static void mark_boundary(void) {
    char marker[4096];
    snprintf(marker, sizeof(marker), "%s/boundary-fired", getenv("BURIN_PARENT_SWAP_ROOT"));
    int descriptor = open(marker, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (descriptor < 0 || syscall(SYS_write, descriptor, "reached", 7) != 7) _exit(124);
    close(descriptor);
}

static int fail_before_publication(const char *destination) {
    const char *phase = getenv("BURIN_PARENT_SWAP_PHASE");
    if (!strcmp(destination, "proof.json") && phase && !strcmp(phase, "pre-publication-failure") && !fired++) {
        mark_boundary();
        errno = EIO;
        return 1;
    }
    return 0;
}

static void arm_flush(const char *destination, int result) {
    const char *phase = getenv("BURIN_PARENT_SWAP_PHASE");
    if (!result && !strcmp(destination, "proof.json") && phase && !strcmp(phase, "flush-directory")) {
        flush_armed = 1;
        // A subsequent publication is rollback, not sync_all's fallback.
        if (fired) flush_fault_descriptor = -1;
    }
}

static void swap_parent(const char *source) {
    if (fired++) return;
    const char *root = getenv("BURIN_PARENT_SWAP_ROOT");
    char parent[4096], displaced[4096], outside[4096], staged[8192], marker[4096];
    snprintf(parent, sizeof(parent), "%s/parent", root);
    snprintf(displaced, sizeof(displaced), "%s/displaced", root);
    snprintf(outside, sizeof(outside), "%s/outside", root);
    snprintf(marker, sizeof(marker), "%s/boundary-fired", root);
    char name[1024] = {0};
    if (!source) {
        DIR *directory = opendir(parent);
        if (!directory) _exit(120);
        struct dirent *entry;
        while ((entry = readdir(directory))) {
            if (strstr(entry->d_name, ".tmp-")) {
                snprintf(name, sizeof(name), "%s", entry->d_name);
                break;
            }
        }
        closedir(directory);
        if (!name[0]) _exit(121);
        source = name;
    }
    const char *leaf = strrchr(source, '/');
    leaf = leaf ? leaf + 1 : source;
    snprintf(staged, sizeof(staged), "%s/%s", outside, leaf);
    if (syscall(SYS_renameat, AT_FDCWD, parent, AT_FDCWD, displaced) ||
        symlink(outside, parent)) _exit(122);
    int descriptor = open(staged, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (descriptor < 0 || write(descriptor, "foreign staged bytes", 20) != 20) _exit(123);
    close(descriptor);
    descriptor = open(marker, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (descriptor < 0 || write(descriptor, "reached", 7) != 7) _exit(124);
    close(descriptor);
}

static int publication(void) {
    const char *phase = getenv("BURIN_PARENT_SWAP_PHASE");
    return phase && !strcmp(phase, "publication");
}

static int race_rename(const char *source, const char *destination) {
    const char *leaf = strrchr(destination, '/');
    leaf = leaf ? leaf + 1 : destination;
    if (publication() && !strcmp(leaf, "proof.json")) swap_parent(source);
    if (fail_before_publication(leaf)) return -1;
    int result = (int)syscall(SYS_renameat, AT_FDCWD, source, AT_FDCWD, destination);
    arm_flush(leaf, result);
    return result;
}

static int race_renameat(int source_fd, const char *source, int destination_fd, const char *destination) {
    if (publication() && !strcmp(destination, "proof.json")) swap_parent(source);
    if (fail_before_publication(destination)) return -1;
    int result = (int)syscall(SYS_renameat, source_fd, source, destination_fd, destination);
    arm_flush(destination, result);
    return result;
}

static int fail_directory_flush(int descriptor) {
    struct stat attributes;
    if (flush_armed && !fired && !fstat(descriptor, &attributes) && S_ISDIR(attributes.st_mode)) {
        fired++;
        flush_fault_descriptor = descriptor;
        mark_boundary();
    }
    return descriptor >= 0 && descriptor == flush_fault_descriptor;
}

static int race_fsync(int descriptor) {
    if (fail_directory_flush(descriptor)) { errno = EIO; return -1; }
    return (int)syscall(SYS_fsync, descriptor);
}

static ssize_t race_write(int descriptor, const void *bytes, size_t length) {
    const char *phase = getenv("BURIN_PARENT_SWAP_PHASE");
    struct stat attributes;
    if (!fired && phase && (!strcmp(phase, "cleanup") || !strcmp(phase, "before-publication")) &&
        length == 22 && !memcmp(bytes, "authorized replacement", 22) &&
        !fstat(descriptor, &attributes) && S_ISREG(attributes.st_mode)) {
        swap_parent(NULL);
        if (!strcmp(phase, "cleanup")) {
            errno = EIO;
            return -1;
        }
    }
    return (ssize_t)syscall(SYS_write, descriptor, bytes, length);
}

#ifdef __APPLE__
// Rust 1.95 sync_all uses F_FULLFSYNC on macOS. The next real publication
// releases the fault latch so rollback can flush normally.
static int race_fcntl(int descriptor, int command, ...) {
    if (command == F_FULLFSYNC && fail_directory_flush(descriptor)) { errno = EIO; return -1; }
    long argument = 0;
    va_list arguments;
    va_start(arguments, command);
    switch (command) {
        case F_GETFD: case F_GETFL: case F_GETOWN:
        case F_FULLFSYNC: case F_BARRIERFSYNC:
            break;
        case F_SETFD: case F_SETFL: case F_SETOWN:
        case F_DUPFD: case F_DUPFD_CLOEXEC:
        case F_NOCACHE: case F_RDAHEAD: case F_SETNOSIGPIPE:
            argument = va_arg(arguments, int);
            break;
        default:
            argument = (long)va_arg(arguments, void *);
            break;
    }
    va_end(arguments);
    return (int)syscall(SYS_fcntl, descriptor, command, argument);
}

#define INTERPOSE(replacement, original) \
    __attribute__((used)) static struct { const void *to; const void *from; } \
    interpose_##original __attribute__((section("__DATA,__interpose"))) = { \
        (const void *)&replacement, (const void *)&original \
    }
INTERPOSE(race_rename, rename);
INTERPOSE(race_renameat, renameat);
INTERPOSE(race_write, write);
INTERPOSE(race_fsync, fsync);
INTERPOSE(race_fcntl, fcntl);
#else
int rename(const char *source, const char *destination) { return race_rename(source, destination); }
int renameat(int source_fd, const char *source, int destination_fd, const char *destination) {
    return race_renameat(source_fd, source, destination_fd, destination);
}
ssize_t write(int descriptor, const void *bytes, size_t length) { return race_write(descriptor, bytes, length); }
int fsync(int descriptor) { return race_fsync(descriptor); }
#endif
