/* os_posix.c -- The OS interface for Linux, macOS, and the BSDs.
 *
 * On Windows this file compiles to a single placeholder declaration,
 * because ISO C forbids an empty translation unit. That lets every
 * platform build the same list of files.
 */

#ifndef _WIN32

/* Make POSIX and BSD declarations such as MAP_ANON and madvise
 * visible under -std=c11, before any header is included. glibc before
 * 2.19, which releases are built against, knows _DEFAULT_SOURCE by its
 * parts: POSIX.1-2008 and _BSD_SOURCE. */
#define _DEFAULT_SOURCE
#ifdef __linux__
#define _POSIX_C_SOURCE 200809L
#define _BSD_SOURCE
#endif

#include <ctype.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "layout.h"
#include "os.h"
#include "os_socket.h"

#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

#ifndef MAP_ANON
#define MAP_ANON MAP_ANONYMOUS
#endif

size_t os_page_size(void)
{
    static size_t size;

    if (!size) {
        size = (size_t)sysconf(_SC_PAGESIZE);
    }
    return size;
}

static void *reserve_pages(void *at, size_t bytes, int flags)
{
    void *p = mmap(at, bytes, PROT_NONE, MAP_PRIVATE | MAP_ANON | flags, -1, 0);

#ifdef MADV_NOHUGEPAGE
    /* A transparent huge page would make 2 MB resident for one touched
     * page. */
    if (p != MAP_FAILED) {
        madvise(p, bytes, MADV_NOHUGEPAGE);
    }
#endif
    return p;
}

void *os_reserve(size_t bytes, size_t align)
{
    size_t extra = align > os_page_size() ? align : 0;
    char *p = reserve_pages(0, bytes + extra, 0);
    size_t head;

    if (p == MAP_FAILED) {
        return 0;
    }
    if (!extra) {
        return p;
    }
    head = (align - (uintptr_t)p % align) % align;
    if (head) {
        munmap(p, head);
    }
    munmap(p + head + bytes, extra - head);
    return p + head;
}

int os_commit(void *p, size_t bytes)
{
    return mprotect(p, bytes, PROT_READ | PROT_WRITE);
}

void os_decommit(void *p, size_t bytes)
{
#ifdef __EMSCRIPTEN__
    /* Linear memory cannot be remapped at a fixed address. Restore the
     * zeroes that a later commit would see, keeping the reservation. */
    memset(p, 0, bytes);
#else
#ifdef __linux__
    /* Discard private anonymous pages without replacing the mapping:
     * mprotect preserves its huge-page advice, MAP_FIXED does not. */
    if (mprotect(p, bytes, PROT_NONE) == 0 && madvise(p, bytes, MADV_DONTNEED) == 0) {
        return;
    }
#endif
    /* On macOS MADV_DONTNEED does not free the pages at once. */
    if (reserve_pages(p, bytes, MAP_FIXED) == MAP_FAILED) {
        perror("miser: cannot decommit pages");
        abort();
    }
#endif
}

void os_release(void *p, size_t bytes)
{
    munmap(p, bytes);
}

/* Errors. */

static long fail(void)
{
    return -(long)errno;
}

int os_error_kind(long code)
{
    switch (-code) {
    case ENOENT:
    case ENOTDIR:
        return OS_ERROR_MISSING;
    case EEXIST:
        return OS_ERROR_EXISTS;
    case EINTR:
        return OS_ERROR_INTERRUPTED;
    default:
        return OS_ERROR_OTHER;
    }
}

long os_invalid(void)
{
    return -EINVAL;
}

long os_no_memory(void)
{
    return -ENOMEM;
}

void os_error_message(long code, char *buf, size_t size)
{
    /* strerror may use a static buffer. */
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

    pthread_mutex_lock(&lock);
    snprintf(buf, size, "%s", strerror((int)-code));
    pthread_mutex_unlock(&lock);
}

/* Descriptors. */

long os_open(const char *path, unsigned flags)
{
    int mode = flags & MISER_OPEN_OUTPUT ? (flags & MISER_OPEN_INPUT ? O_RDWR : O_WRONLY)
                                         : O_RDONLY;
    int fd;

    mode |= O_CLOEXEC;
    mode |= flags & MISER_OPEN_CREATE ? O_CREAT : 0;
    mode |= flags & MISER_OPEN_TRUNCATE ? O_TRUNC : 0;
    mode |= flags & MISER_OPEN_APPEND ? O_APPEND : 0;
    /* O_EXCL without O_CREAT is undefined. */
    mode |= (flags & MISER_OPEN_CREATE) && (flags & MISER_OPEN_EXCLUSIVE) ? O_EXCL : 0;
    do {
        fd = open(path, mode, 0666);
    } while (fd < 0 && errno == EINTR);
    if (fd >= 0 && (flags & MISER_OPEN_APPEND)) {
        lseek(fd, 0, SEEK_END);
    }
    return fd < 0 ? fail() : fd;
}

/* Put the null device on descriptor fd, which processes this one
 * starts inherit. */
static long make_null(int fd)
{
    int null = open("/dev/null", O_RDWR);
    long code = null < 0 ? fail() : null == fd || dup2(null, fd) >= 0 ? 0 : fail();

    if (null >= 0 && null != fd) {
        close(null);
    }
    return code;
}

long os_close(long fd)
{
    /* Descriptors 0 to 2 stay open, on the null device, so that a file
     * opened later is not taken for standard input or output. */
    if (fd >= 0 && fd <= 2) {
        return make_null((int)fd);
    }
    return close((int)fd) == 0 ? 0 : fail();
}

long os_read(long fd, void *buf, size_t bytes)
{
    ssize_t n = read((int)fd, buf, bytes);

    return n < 0 ? fail() : (long)n;
}

long os_write(long fd, const void *buf, size_t bytes)
{
    const char *at = buf;
    size_t done = 0;

    while (done < bytes) {
        ssize_t n = write((int)fd, at + done, bytes - done);

        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0) {
            return fail();
        }
        done += (size_t)n;
    }
    return (long)done;
}

int64_t os_seek(long fd, int64_t offset, int whence)
{
    off_t at = lseek((int)fd, (off_t)offset,
                     whence == 0 ? SEEK_SET : whence == 1 ? SEEK_CUR : SEEK_END);

    return at < 0 ? fail() : (int64_t)at;
}

int64_t os_file_size(long fd)
{
    struct stat s;

    return fstat((int)fd, &s) == 0 ? (int64_t)s.st_size : fail();
}

int os_terminal(long fd)
{
    return isatty((int)fd);
}

int os_read_file(long fd, uint64_t offset, void *buf, size_t bytes)
{
    char *at = buf;

    while (bytes > 0) {
        ssize_t n = pread((int)fd, at, bytes, (off_t)offset);

        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            return -1;
        }
        at += n;
        offset += (uint64_t)n;
        bytes -= (size_t)n;
    }
    return 0;
}

void *os_map_file(long fd, uint64_t offset, size_t bytes, void *want)
{
#ifdef __EMSCRIPTEN__
    want = NULL; /* Emscripten rejects address hints. The loader can relocate. */
#endif
    void *p = mmap(want, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE, (int)fd, (off_t)offset);

    return p == MAP_FAILED ? 0 : p;
}

void os_unmap_file(void *p, size_t bytes)
{
    munmap(p, bytes);
}

size_t os_map_alignment(void)
{
    return os_page_size();
}

/* Files by name. */

long os_stat(const char *path, struct os_stat *st)
{
    struct stat s;

    if (stat(path, &s) != 0) {
        return fail();
    }
    st->kind = S_ISREG(s.st_mode) ? 0 : S_ISDIR(s.st_mode) ? 1 : 2;
    st->size = (int64_t)s.st_size;
    st->modified = (int64_t)s.st_mtime;
    return 0;
}

long os_delete_file(const char *path)
{
    return unlink(path) == 0 ? 0 : fail();
}

long os_make_executable(const char *path)
{
    struct stat st;

    if (stat(path, &st) != 0) {
        return fail();
    }
    return chmod(path, (mode_t)((st.st_mode & 07777) | (st.st_mode & 0444) >> 2)) == 0 ? 0 : fail();
}

long os_rename_file(const char *from, const char *to)
{
    return rename(from, to) == 0 ? 0 : fail();
}

long os_replace_file(const char *from, const char *to)
{
    struct stat s;

    if (stat(to, &s) == 0) {
        /* Without the owner of the file replaced, the new file does not
         * take its set-user-ID and set-group-ID bits. */
        if (chown(from, s.st_uid, s.st_gid) != 0) {
            s.st_mode &= ~(mode_t)(S_ISUID | S_ISGID);
        }
        if (chmod(from, s.st_mode & 07777) != 0) {
            return fail();
        }
    }
    return rename(from, to) == 0 ? 0 : fail();
}

long os_make_directory(const char *path)
{
    return mkdir(path, 0777) == 0 ? 0 : fail();
}

long os_delete_directory(const char *path)
{
    return rmdir(path) == 0 ? 0 : fail();
}

static long delete_entry(int parent, const char *name);

/* Delete everything in the directory open as fd, which this closes,
 * without following links. The names are read first, since a directory
 * changed while it is read may not list every name. */
static long empty_directory(int fd)
{
    DIR *d = fdopendir(fd);
    char **names = 0;
    size_t n = 0, capacity = 0, i;
    struct dirent *e;
    long code = 0;

    if (!d) {
        code = fail();
        close(fd);
        return code;
    }
    for (errno = 0; (e = readdir(d)) != 0; errno = 0) {
        if (strcmp(e->d_name, ".") != 0 && strcmp(e->d_name, "..") != 0 &&
            os_add_string(&names, &n, &capacity, strdup(e->d_name)) != 0) {
            code = -ENOMEM;
            break;
        }
    }
    if (!code && errno) {
        code = fail();
    }
    for (i = 0; i < n && !code; i++) {
        code = delete_entry(dirfd(d), names[i]);
    }
    os_free_strings(names, n);
    closedir(d);
    return code;
}

/* Delete the entry name of the directory open as parent: a directory
 * with everything in it, or anything else, links included, by itself. */
static long delete_entry(int parent, const char *name)
{
    struct stat s;
    long code;
    int fd;

    if (fstatat(parent, name, &s, AT_SYMLINK_NOFOLLOW) != 0) {
        return fail();
    }
    if (!S_ISDIR(s.st_mode)) {
        return unlinkat(parent, name, 0) == 0 ? 0 : fail();
    }
    fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        return fail();
    }
    code = empty_directory(fd);
    return code ? code : unlinkat(parent, name, AT_REMOVEDIR) == 0 ? 0 : fail();
}

long os_delete_tree(const char *path)
{
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    long code;

    if (fd < 0) {
        return fail();
    }
    code = empty_directory(fd);
    return code ? code : rmdir(path) == 0 ? 0 : fail();
}

long os_list_directory(const char *path, char ***names, size_t *count)
{
    DIR *d = opendir(path);
    char **list = 0;
    size_t n = 0, capacity = 0;
    long status = 0;
    struct dirent *e;

    if (!d) {
        return fail();
    }
    for (errno = 0; (e = readdir(d)) != 0; errno = 0) {
        if (strcmp(e->d_name, ".") != 0 && strcmp(e->d_name, "..") != 0 &&
            os_add_string(&list, &n, &capacity, strdup(e->d_name)) != 0) {
            status = -ENOMEM;
            break;
        }
    }
    if (!status && errno) {
        status = fail();
    }
    closedir(d);
    if (status) {
        os_free_strings(list, n);
        return status;
    }
    *names = list;
    *count = n;
    return 0;
}

long os_current_directory(char **name)
{
    size_t size;

    for (size = 256;; size *= 2) {
        char *buf = malloc(size);
        int e;

        if (!buf) {
            return -ENOMEM;
        }
        if (getcwd(buf, size)) {
            *name = buf;
            return 0;
        }
        e = errno;
        free(buf);
        if (e != ERANGE) {
            return -(long)e;
        }
    }
}

long os_set_current_directory(const char *path)
{
    return chdir(path) == 0 ? 0 : fail();
}

long os_truename(const char *path, char **name)
{
    char *resolved = realpath(path, 0);

    if (!resolved) {
        return fail();
    }
    *name = resolved;
    return 0;
}

/* Time. */

static int64_t clock_microseconds(clockid_t clock)
{
    struct timespec t;

    clock_gettime(clock, &t);
    return (int64_t)t.tv_sec * 1000000 + t.tv_nsec / 1000;
}

int64_t os_unix_time(void)
{
    return clock_microseconds(CLOCK_REALTIME) / 1000000;
}

int64_t os_real_time(void)
{
    return clock_microseconds(CLOCK_MONOTONIC);
}

int64_t os_run_time(void)
{
    return clock_microseconds(CLOCK_PROCESS_CPUTIME_ID);
}

long os_time_zone(int64_t time, int64_t *seconds_west, int *dst)
{
    time_t t = (time_t)time;
    struct tm local;

    if (!localtime_r(&t, &local)) {
        return fail();
    }
    *seconds_west = -(int64_t)local.tm_gmtoff;
    *dst = local.tm_isdst > 0;
    return 0;
}

void os_sleep(int64_t microseconds)
{
    struct timespec t;

    t.tv_sec = (time_t)(microseconds / 1000000);
    t.tv_nsec = (long)(microseconds % 1000000) * 1000;
    nanosleep(&t, 0);
}

/* Other processes. */

/* os_spawn holds this while it makes the pipes of a new process and
 * forks, so that no process another thread starts inherits them before
 * they are closed on exec; and the environment's functions hold it, so
 * that a new process copies a whole environment. */
static pthread_mutex_t process_lock = PTHREAD_MUTEX_INITIALIZER;

extern char **environ;

static void close_on_exec(int fd)
{
    fcntl(fd, F_SETFD, FD_CLOEXEC);
}

/* Set *path to a new copy of the file that program names: program
 * itself if it has a slash, else the first executable regular file of
 * that name in the directories of PATH, where an empty one is the
 * current directory. The caller holds the process lock. */
static long find_program(const char *program, char **path)
{
    const char *dirs = getenv("PATH");
    size_t length = strlen(program);
    char *name;

    if (strchr(program, '/')) {
        *path = strdup(program);
        return *path ? 0 : -ENOMEM;
    }
    dirs = dirs ? dirs : "/usr/bin:/bin";
    name = malloc(strlen(dirs) + length + 3);
    if (!name) {
        return -ENOMEM;
    }
    while (*program && dirs) {
        const char *end = strchr(dirs, ':');
        size_t n = end ? (size_t)(end - dirs) : strlen(dirs);
        struct stat s;

        if (n) {
            memcpy(name, dirs, n);
        } else {
            name[0] = '.';
            n = 1;
        }
        name[n] = '/';
        memcpy(name + n + 1, program, length + 1);
        if (stat(name, &s) == 0 && S_ISREG(s.st_mode) && access(name, X_OK) == 0) {
            *path = name;
            return 0;
        }
        dirs = end ? end + 1 : 0;
    }
    free(name);
    return -ENOENT;
}

/* In a new process, which may only make calls that are safe after fork
 * until it runs the program: put the streams in place, and run file
 * with argv and env, or if the system does not know how to run it, the
 * shell with script; or write the error number to report. */
static _Noreturn void run_child(int from[3], const char *file, char **argv, char **script,
                                char **env, const char *directory, int report)
{
    sigset_t none;
    int i, e;

    /* Move each stream's source above 2 first, out of the others' way. */
    for (i = 0; i < 3; i++) {
        if (from[i] >= 0 && from[i] < 3) {
            from[i] = fcntl(from[i], F_DUPFD_CLOEXEC, 3);
        }
    }
    for (i = 0; i < 3; i++) {
        if (from[i] >= 0) {
            dup2(from[i], i);
        }
    }
    /* Ignored and blocked signals stay so after exec, and a thread other
     * than the main one blocks SIGINT. */
    signal(SIGPIPE, SIG_DFL);
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, 0);
    if (!directory || chdir(directory) == 0) {
        execve(file, argv, env);
        if (errno == ENOEXEC && script) {
            execve("/bin/sh", script, env);
        }
    }
    e = errno;
    while (write(report, &e, sizeof e) < 0 && errno == EINTR) {
    }
    _exit(127);
}

long os_spawn(char **argv, char **env, int shell, int search, const char *directory,
              long streams[3])
{
    char *sh[] = {"/bin/sh", "-c", 0, 0}, *file = 0, **script = 0;
    int from[3] = {-1, -1, -1}, ours[3] = {-1, -1, -1}, owned[3] = {0, 0, 0};
    int report[2] = {-1, -1}, error = 0, i;
    size_t n;
    pid_t pid = -1;

    pthread_mutex_lock(&process_lock);
    if (shell) {
        sh[2] = argv[0];
        file = strdup(sh[0]);
    } else if (search) {
        error = (int)-find_program(argv[0], &file);
    } else {
        file = strdup(argv[0]);
    }
    error = error ? error : !file ? ENOMEM : 0;
    if (!error && !shell && file[0] != '/') {
        /* The process changes to its directory before it runs the file. */
        char *cwd = 0, *full = 0;

        error = (int)-os_current_directory(&cwd);
        full = error ? 0 : malloc(strlen(cwd) + strlen(file) + 2);
        if (full) {
            size_t n = strlen(cwd);

            memcpy(full, cwd, n);
            full[n] = '/';
            memcpy(full + n + 1, file, strlen(file) + 1);
            free(file);
            file = full;
        }
        error = error ? error : full ? 0 : ENOMEM;
        free(cwd);
    }
    if (!error && !shell) {
        /* The shell runs a file that is not a program as a script. */
        for (n = 0; argv[n]; n++) {
        }
        script = malloc((n + 2) * sizeof *script);
        if (script) {
            script[0] = sh[0];
            script[1] = file;
            memcpy(script + 2, argv + 1, n * sizeof *argv);
        }
        error = script ? 0 : ENOMEM;
    }
    for (i = 0; i < 3 && !error; i++) {
        int p[2];

        if (streams[i] == OS_STREAM_PIPE) {
            if (pipe(p) != 0) {
                error = errno;
                break;
            }
            close_on_exec(p[0]);
            close_on_exec(p[1]);
            /* The process reads its input and writes the others. */
            ours[i] = i == 0 ? p[1] : p[0];
            from[i] = i == 0 ? p[0] : p[1];
            owned[i] = 1;
        } else if (streams[i] == OS_STREAM_NULL) {
            from[i] = open("/dev/null", O_RDWR | O_CLOEXEC);
            owned[i] = from[i] >= 0;
            error = from[i] < 0 ? errno : 0;
        } else if (streams[i] == OS_STREAM_OUTPUT) {
            from[i] = from[1] >= 0 ? from[1] : 1;
        } else if (streams[i] >= 0) {
            from[i] = (int)streams[i];
            error = fcntl(from[i], F_GETFD) < 0 ? errno : 0;
        }
    }
    /* The new process reports on this pipe why it could not run the
     * program; if it runs it, exec closes the pipe. */
    if (!error && pipe(report) != 0) {
        error = errno;
        report[0] = report[1] = -1;
    }
    if (!error) {
        close_on_exec(report[0]);
        close_on_exec(report[1]);
        pid = fork();
        if (pid == 0) {
            run_child(from, file, shell ? sh : argv, script, env ? env : environ, directory,
                      report[1]);
        }
        error = pid < 0 ? errno : 0;
    }
    pthread_mutex_unlock(&process_lock);
    if (report[1] >= 0) {
        close(report[1]);
    }
    if (pid > 0) {
        ssize_t got;
        int e;

        do {
            got = read(report[0], &e, sizeof e);
        } while (got < 0 && errno == EINTR);
        if (got == (ssize_t)sizeof e) {
            error = e;
            while (waitpid(pid, 0, 0) < 0 && errno == EINTR) {
            }
        }
    }
    if (report[0] >= 0) {
        close(report[0]);
    }
    for (i = 0; i < 3; i++) {
        if (owned[i]) {
            close(from[i]);
        }
        if (error && ours[i] >= 0) {
            close(ours[i]);
        }
        streams[i] = error ? -1 : ours[i];
    }
    free(file);
    free(script);
    return error ? -(long)error : (long)pid;
}
long os_wait(long pid, int block, int64_t *status)
{
    int s;
    pid_t r = waitpid((pid_t)pid, &s, block ? 0 : WNOHANG);

    if (r <= 0) {
        return r == 0 || errno == EINTR ? 0 : fail();
    }
    *status = WIFSIGNALED(s) ? 256 + WTERMSIG(s) : WEXITSTATUS(s);
    return 1;
}

long os_kill(long pid, int sig)
{
    return kill((pid_t)pid, sig) == 0 ? 0 : fail();
}

/* Sockets. */

long os_socket(int ipv6, int datagram)
{
    int type = datagram ? SOCK_DGRAM : SOCK_STREAM;
    int fd;

#ifdef SOCK_CLOEXEC
    type |= SOCK_CLOEXEC;
#endif
    fd = socket(ipv6 ? AF_INET6 : AF_INET, type, 0);

    if (fd < 0) {
        return fail();
    }
    close_on_exec(fd);
    return fd;
}

long os_bind(long fd, const struct os_address *a)
{
    union address u;
    socklen_t n = to_sockaddr(a, &u);

    return bind((int)fd, &u.sa, n) == 0 ? 0 : fail();
}

long os_listen(long fd, int backlog)
{
    return listen((int)fd, backlog) == 0 ? 0 : fail();
}

long os_connect(long fd, const struct os_address *a)
{
    union address u;
    socklen_t n = to_sockaddr(a, &u);

    return connect((int)fd, &u.sa, n) == 0 ? 0 : fail();
}

long os_accept(long fd)
{
    int s = accept((int)fd, 0, 0);

    if (s < 0) {
        return fail();
    }
    close_on_exec(s);
    return s;
}

long os_socket_address(long fd, int peer, struct os_address *a)
{
    union address u;
    socklen_t n = sizeof u;

    if ((peer ? getpeername((int)fd, &u.sa, &n) : getsockname((int)fd, &u.sa, &n)) != 0) {
        return fail();
    }
    from_sockaddr(&u, a);
    return 0;
}

long os_send_to(long fd, const void *buf, size_t bytes, const struct os_address *to)
{
    union address u;
    socklen_t n = to_sockaddr(to, &u);
    ssize_t sent;

    do {
        sent = sendto((int)fd, buf, bytes, 0, &u.sa, n);
    } while (sent < 0 && errno == EINTR);
    return sent < 0 ? fail() : (long)sent;
}

long os_receive_from(long fd, void *buf, size_t bytes, struct os_address *from)
{
    union address u;
    socklen_t n = sizeof u;
    ssize_t got = recvfrom((int)fd, buf, bytes, 0, &u.sa, &n);

    if (got < 0) {
        return fail();
    }
    from_sockaddr(&u, from);
    return (long)got;
}

long os_lookup(const char *host, struct os_address **list, size_t *count)
{
    struct addrinfo hints, *found;
    long status = 0;
    int e;

    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    *list = 0;
    *count = 0;
    e = getaddrinfo(host, 0, &hints, &found);
#ifdef EAI_NODATA
    e = e == EAI_NODATA ? EAI_NONAME : e;
#endif
    if (e) {
        /* The resolver's own codes are not error numbers. */
        return e == EAI_NONAME ? 0 : e == EAI_SYSTEM ? fail() : e == EAI_MEMORY ? -ENOMEM
               : e == EAI_AGAIN ? -EAGAIN : -EINVAL;
    }
    if (collect_addresses(found, list, count) != 0) {
        status = -ENOMEM;
    }
    freeaddrinfo(found);
    return status;
}

long os_poll(const long *fds, size_t n, int64_t microseconds, unsigned char *ready)
{
    struct pollfd *p = malloc(n * sizeof *p + 1);
    int timeout = microseconds < 0 ? -1
                  : microseconds / 1000 >= INT_MAX ? INT_MAX : (int)((microseconds + 999) / 1000);
    long count;
    size_t i;

    if (!p) {
        return -ENOMEM;
    }
    for (i = 0; i < n; i++) {
        p[i].fd = (int)fds[i];
        p[i].events = POLLIN;
        p[i].revents = 0;
    }
    count = poll(p, (nfds_t)n, timeout);
    if (count < 0) {
        count = fail();
    }
    for (i = 0; i < n; i++) {
        ready[i] = count > 0 && (p[i].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL));
    }
    free(p);
    return count;
}

long os_socket_option(long fd, int option, int on)
{
    int level = option == MISER_SOCKET_NODELAY ? IPPROTO_TCP : SOL_SOCKET;
    int name = option == MISER_SOCKET_REUSE_ADDRESS ? SO_REUSEADDR
               : option == MISER_SOCKET_NODELAY ? TCP_NODELAY
               : option == MISER_SOCKET_KEEPALIVE ? SO_KEEPALIVE : SO_BROADCAST;

    return setsockopt((int)fd, level, name, &on, sizeof on) == 0 ? 0 : fail();
}

long os_shutdown(long fd, int how)
{
    return shutdown((int)fd, how == 0 ? SHUT_RD : how == 1 ? SHUT_WR : SHUT_RDWR) == 0 ? 0
                                                                                   : fail();
}

/* Threads. */

struct start {
    void (*run)(void *);
    void *arg;
};

static void *start_thread(void *p)
{
    struct start s = *(struct start *)p;

    free(p);
    s.run(s.arg);
    return 0;
}

long os_thread_start(void (*run)(void *), void *arg, void **thread)
{
    struct start *s = malloc(sizeof *s);
    pthread_t *t = malloc(sizeof *t);
    sigset_t block, old;
    int e = ENOMEM;

    if (s && t) {
        s->run = run;
        s->arg = arg;
        /* The new thread inherits a mask without SIGINT, so that Ctrl-C
         * reaches the main thread and interrupts its waits. */
        sigemptyset(&block);
        sigaddset(&block, SIGINT);
        pthread_sigmask(SIG_BLOCK, &block, &old);
        e = pthread_create(t, 0, start_thread, s);
        pthread_sigmask(SIG_SETMASK, &old, 0);
    }
    if (e) {
        free(s);
        free(t);
        return -(long)e;
    }
    *thread = t;
    return 0;
}

void os_thread_join(void *thread)
{
    pthread_join(*(pthread_t *)thread, 0);
    free(thread);
}

void os_thread_yield(void)
{
    sched_yield();
}

void *os_mutex_new(void)
{
    pthread_mutex_t *m = malloc(sizeof *m);

    if (m && pthread_mutex_init(m, 0) != 0) {
        free(m);
        m = 0;
    }
    return m;
}

void os_mutex_free(void *mutex)
{
    if (mutex) {
        pthread_mutex_destroy(mutex);
        free(mutex);
    }
}

void os_mutex_lock(void *mutex)
{
    pthread_mutex_lock(mutex);
}

void os_mutex_unlock(void *mutex)
{
    pthread_mutex_unlock(mutex);
}

/* Timed waits measure time by a clock that the system's time of day does
 * not move: CLOCK_MONOTONIC where a condition variable can use it, and
 * otherwise, on macOS, a relative timeout. */
void *os_cond_new(void)
{
    pthread_cond_t *c = malloc(sizeof *c);
    int ok = c != 0;
#ifdef __APPLE__
    ok = ok && pthread_cond_init(c, 0) == 0;
#else
    pthread_condattr_t a;

    if (ok && pthread_condattr_init(&a) == 0) {
        ok = pthread_condattr_setclock(&a, CLOCK_MONOTONIC) == 0 && pthread_cond_init(c, &a) == 0;
        pthread_condattr_destroy(&a);
    } else {
        ok = 0;
    }
#endif
    if (!ok) {
        free(c);
        c = 0;
    }
    return c;
}

void os_cond_free(void *cond)
{
    if (cond) {
        pthread_cond_destroy(cond);
        free(cond);
    }
}

int os_cond_wait(void *cond, void *mutex, int64_t microseconds)
{
    struct timespec t;

    if (microseconds < 0) {
        pthread_cond_wait(cond, mutex);
        return 0;
    }
#ifdef __APPLE__
    t.tv_sec = (time_t)(microseconds / 1000000);
    t.tv_nsec = (long)(microseconds % 1000000) * 1000;
    return pthread_cond_timedwait_relative_np(cond, mutex, &t) == ETIMEDOUT;
#else
    clock_gettime(CLOCK_MONOTONIC, &t);
    t.tv_sec += (time_t)(microseconds / 1000000);
    t.tv_nsec += (long)(microseconds % 1000000) * 1000;
    if (t.tv_nsec >= 1000000000) {
        t.tv_sec++;
        t.tv_nsec -= 1000000000;
    }
    return pthread_cond_timedwait(cond, mutex, &t) == ETIMEDOUT;
#endif
}

void os_cond_broadcast(void *cond)
{
    pthread_cond_broadcast(cond);
}

/* The process. */

char **os_arguments(int *argc, char **argv)
{
    static char **args;
    static int count;

    if (argv) {
        args = argv;
        count = *argc;
    }
    *argc = count;
    return args;
}

#if !defined(__linux__) && !defined(__APPLE__)
/* The absolute name of the file argv0 runs: itself if it has a slash,
 * else the first executable file of that name in PATH. */
static long program_in_path(const char *argv0, char **path)
{
    char *name = 0;
    long code;

    pthread_mutex_lock(&process_lock);
    code = find_program(argv0, &name);
    pthread_mutex_unlock(&process_lock);
    if (code == 0) {
        *path = realpath(name, 0);
        code = *path ? 0 : fail();
    }
    free(name);
    return code;
}
#endif
long os_executable_path(char **path)
{
#if defined(__linux__)
    size_t size;

    for (size = 256;; size *= 2) {
        char *buf = malloc(size);
        ssize_t n;

        if (!buf) {
            return -ENOMEM;
        }
        n = readlink("/proc/self/exe", buf, size);
        if (n < 0) {
            long code = fail();

            free(buf);
            return code;
        }
        /* The name is cut short when it fills the buffer. */
        if ((size_t)n < size) {
            buf[n] = 0;
            *path = buf;
            return 0;
        }
        free(buf);
    }
#elif defined(__APPLE__)
    uint32_t size = 0;
    char *raw;
    long code;

    _NSGetExecutablePath(0, &size);
    raw = malloc(size + 1);
    if (!raw || _NSGetExecutablePath(raw, &size) != 0) {
        free(raw);
        return -ENOMEM;
    }
    *path = realpath(raw, 0);
    code = *path ? 0 : fail();
    free(raw);
    return code;
#else
    int argc;
    char **argv = os_arguments(&argc, 0);

    return argv && argc ? program_in_path(argv[0], path) : -ENOENT;
#endif
}

char *os_getenv(const char *name)
{
    const char *v;
    char *copy;

    pthread_mutex_lock(&process_lock);
    v = getenv(name);
    copy = v ? strdup(v) : 0;
    pthread_mutex_unlock(&process_lock);
    return copy;
}

long os_setenv(const char *name, const char *value)
{
    long code;

    pthread_mutex_lock(&process_lock);
    code = (value ? setenv(name, value, 1) : unsetenv(name)) == 0 ? 0 : fail();
    pthread_mutex_unlock(&process_lock);
    return code;
}

long os_process_id(void)
{
    return (long)getpid();
}

void *os_library_open(const char *path, char **why)
{
    void *library = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
    const char *message = library ? 0 : dlerror();

    *why = library ? 0 : strdup(message ? message : "cannot open the library");
    return library;
}

void *os_library_symbol(void *library, const char *name)
{
    return dlsym(library, name);
}

int os_library_close(void *library)
{
    return dlclose(library) == 0 ? 0 : -1;
}

int os_library_supported(void)
{
    static atomic_int state;
    int s = atomic_load(&state);

    if (!s) {
        void *library = dlopen(0, RTLD_LAZY);

        s = library ? 2 : 1;
        if (library) {
            dlclose(library);
        }
        atomic_store(&state, s);
    }
    return s == 2;
}

int64_t os_last_error(void)
{
    return (int64_t)errno;
}

void os_set_last_error(int64_t code)
{
    errno = (int)code;
}

void os_machine(char *os, char *arch, char *host, size_t size)
{
    struct utsname u;
    size_t i;

    if (uname(&u) != 0) {
        memset(&u, 0, sizeof u);
    }
    for (i = 0; i + 1 < size && u.sysname[i]; i++) {
        os[i] = (char)tolower((unsigned char)u.sysname[i]);
    }
    os[i] = 0;
    snprintf(arch, size, "%s",
             strcmp(u.machine, "x86_64") == 0 || strcmp(u.machine, "amd64") == 0 ? "x86-64"
             : strcmp(u.machine, "aarch64") == 0 ? "arm64" : u.machine);
    snprintf(host, size, "%s", u.nodename);
}

/* A signal handler may only read static objects that are lock-free
 * atomics (C11 7.14.1.1). */
static void (*_Atomic interrupt_handler)(void);

static void on_interrupt(int sig)
{
    void (*handler)(void) = atomic_load(&interrupt_handler);

    (void)sig;
    if (handler) {
        handler();
    }
}

void os_catch_interrupts(void (*handler)(void))
{
    struct sigaction action;

    atomic_store(&interrupt_handler, handler);
    memset(&action, 0, sizeof action);
    action.sa_handler = on_interrupt;
    sigemptyset(&action.sa_mask);
    /* Without SA_RESTART, a read waiting on a terminal returns EINTR. */
    action.sa_flags = 0;
    sigaction(SIGINT, &action, 0);
}

void os_init(void)
{
    int fd;

    for (fd = 0; fd <= 2; fd++) {
        if (fcntl(fd, F_GETFD) < 0 && errno == EBADF) {
            make_null(fd);
        }
    }
    /* A write to a closed pipe or socket returns EPIPE instead. */
    signal(SIGPIPE, SIG_IGN);
}

#else

typedef int os_posix_placeholder;

#endif
