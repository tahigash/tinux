#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/random.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/sysinfo.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef TIOCGPTN
#define TIOCGPTN 0x80045430U
#endif
#ifndef TIOCSPTLCK
#define TIOCSPTLCK 0x40045431U
#endif

#define CHECK(cond, msg)                                                     \
    do {                                                                     \
        if (!(cond)) {                                                       \
            fprintf(stderr, "[MUSL_CLI_FAIL] %s (errno=%d)\n", (msg), errno); \
            return 1;                                                        \
        }                                                                    \
    } while (0)

static volatile sig_atomic_t usr1_hits = 0;

static void on_sigusr1(int sig) {
    if (sig == SIGUSR1) {
        usr1_hits++;
    }
}

struct worker_ctx {
    pthread_mutex_t *mtx;
    pthread_cond_t *cv;
    int *ready;
    int *waiting;
    int *counter;
    int iters;
};

static void *pthread_worker(void *arg) {
    struct worker_ctx *ctx = (struct worker_ctx *)arg;
    pthread_mutex_lock(ctx->mtx);
    (*ctx->waiting)++;
    while (!(*ctx->ready)) {
        pthread_cond_wait(ctx->cv, ctx->mtx);
    }
    pthread_mutex_unlock(ctx->mtx);

    for (int i = 0; i < ctx->iters; i++) {
        pthread_mutex_lock(ctx->mtx);
        (*ctx->counter)++;
        pthread_mutex_unlock(ctx->mtx);
        if ((i & 15) == 15) {
            sched_yield();
        }
    }
    return NULL;
}

static int test_stdio_mem_sys(void) {
    char msg[64];
    int n = snprintf(msg, sizeof(msg), "musl-%d-ok", 38);
    CHECK(n == 10 && strcmp(msg, "musl-38-ok") == 0, "snprintf");

    void *small_p = calloc(32, 64);
    CHECK(small_p != NULL, "calloc");
    for (int i = 0; i < 32 * 64; i++) {
        CHECK(((unsigned char *)small_p)[i] == 0, "calloc zeroed");
    }
    small_p = realloc(small_p, 8192);
    CHECK(small_p != NULL, "realloc");
    memset(small_p, 0x5A, 8192);
    free(small_p);

    size_t big_len = 256 * 1024;
    void *big_p = malloc(big_len);
    CHECK(big_p != NULL, "malloc 256k");
    memset(big_p, 0xA5, big_len);
    free(big_p);

    unsigned char *m_p = mmap(NULL, 8192, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(m_p != MAP_FAILED, "mmap 8k for madvise");
    m_p[0] = 0x5A;
    m_p[4096] = 0xA5;
    CHECK(madvise(m_p, 8192, MADV_NORMAL) == 0, "madvise normal");
    CHECK(m_p[0] == 0x5A && m_p[4096] == 0xA5, "madvise normal preserves data");
    CHECK(madvise(m_p, 4096, MADV_DONTNEED) == 0, "madvise dontneed");
    CHECK(m_p[0] == 0x00 && m_p[4096] == 0xA5, "madvise dontneed zeroes discarded page");
    CHECK(munmap(m_p, 8192) == 0, "munmap 8k");

    struct timespec ts;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ts) == 0, "clock_gettime");

    struct utsname ut;
    CHECK(uname(&ut) == 0, "uname");
    CHECK(strcmp(ut.sysname, "Linux") == 0, "uname sysname");
    CHECK(strstr(ut.release, "tinux") != NULL, "uname release");

    struct sysinfo si;
    memset(&si, 0, sizeof(si));
    CHECK(sysinfo(&si) == 0, "sysinfo");
    CHECK(si.totalram > 0 && si.procs >= 1, "sysinfo fields");

    struct rlimit rl;
    CHECK(getrlimit(RLIMIT_NOFILE, &rl) == 0, "getrlimit nofile");
    CHECK(rl.rlim_cur >= 64, "rlim nofile");
    CHECK(getrlimit(RLIMIT_STACK, &rl) == 0, "getrlimit stack");
    CHECK(rl.rlim_cur >= 512 * 1024, "rlim stack");

    printf("[MUSL_CLI_S1] musl stdio, mallocng/madvise, sysinfo & prlimit64 OK\n");
    return 0;
}

static int test_fs_metadata(void) {
    mode_t old_um = umask(0027);
    CHECK(old_um == 0022, "initial umask 0022");
    CHECK(umask(0022) == 0027, "restore umask");

    CHECK(mkdir("/tmp/musl_work", 0755) == 0, "mkdir /tmp/musl_work");
    int fd = open("/tmp/musl_work/data.bin", O_CREAT | O_RDWR | O_TRUNC, 0644);
    CHECK(fd >= 0, "open data.bin");
    const char payload[] = "MUSL_FS_V1_HEAD";
    CHECK(write(fd, payload, sizeof(payload) - 1) == (ssize_t)(sizeof(payload) - 1), "write");
    const char tail[] = "_TAIL";
    CHECK(pwrite(fd, tail, sizeof(tail) - 1, sizeof(payload) - 1) == (ssize_t)(sizeof(tail) - 1), "pwrite");
    CHECK(lseek(fd, 0, SEEK_END) == (off_t)(sizeof(payload) + sizeof(tail) - 2), "lseek end");

    char pread_buf[32];
    memset(pread_buf, 0, sizeof(pread_buf));
    CHECK(pread(fd, pread_buf, 20, 0) == 20, "pread");
    CHECK(strcmp(pread_buf, "MUSL_FS_V1_HEAD_TAIL") == 0, "pread match");

    struct stat st;
    CHECK(fstat(fd, &st) == 0, "fstat");
    CHECK(st.st_size == 20, "fstat size");
    close(fd);

    struct statx sx;
    memset(&sx, 0, sizeof(sx));
    CHECK(statx(AT_FDCWD, "/tmp/musl_work/data.bin", 0, STATX_BASIC_STATS, &sx) == 0, "statx");
    CHECK(sx.stx_size == 20, "statx size");

    struct statfs sfs;
    memset(&sfs, 0, sizeof(sfs));
    CHECK(statfs("/tmp", &sfs) == 0, "statfs");
    CHECK(sfs.f_bsize == 4096 && sfs.f_blocks > 0, "statfs blocks");

    CHECK(chmod("/tmp/musl_work/data.bin", 0640) == 0, "chmod");
    CHECK(stat("/tmp/musl_work/data.bin", &st) == 0, "stat after chmod");
    CHECK((st.st_mode & 0777) == 0640, "chmod mode persisted");

    CHECK(symlink("data.bin", "/tmp/musl_work/link.bin") == 0, "symlink");
    char lnk_buf[64];
    ssize_t lnk_len = readlink("/tmp/musl_work/link.bin", lnk_buf, sizeof(lnk_buf) - 1);
    CHECK(lnk_len == 8, "readlink len");
    lnk_buf[lnk_len] = '\0';
    CHECK(strcmp(lnk_buf, "data.bin") == 0, "readlink target");

    CHECK(stat("/tmp/musl_work/link.bin", &st) == 0 && st.st_size == 20, "stat follows symlink");
    CHECK(lstat("/tmp/musl_work/link.bin", &st) == 0 && S_ISLNK(st.st_mode), "lstat sees symlink");

    int dfd = open("/tmp/musl_work", O_RDONLY | O_DIRECTORY);
    CHECK(dfd >= 0, "open dir");
    CHECK(fchdir(dfd) == 0, "fchdir");
    close(dfd);

    char cwd_buf[128];
    CHECK(getcwd(cwd_buf, sizeof(cwd_buf)) != NULL, "getcwd");
    CHECK(strcmp(cwd_buf, "/tmp/musl_work") == 0, "cwd matches");

    DIR *dirp = opendir(".");
    CHECK(dirp != NULL, "opendir");
    int seen_data = 0;
    int seen_link = 0;
    struct dirent *de;
    while ((de = readdir(dirp)) != NULL) {
        if (strcmp(de->d_name, "data.bin") == 0) seen_data = 1;
        if (strcmp(de->d_name, "link.bin") == 0) seen_link = 1;
    }
    closedir(dirp);
    CHECK(seen_data && seen_link, "readdir entries");

    CHECK(rename("link.bin", "link2.bin") == 0, "rename");
    CHECK(unlink("link2.bin") == 0, "unlink link2");
    CHECK(unlink("data.bin") == 0, "unlink data");
    CHECK(chdir("/") == 0, "chdir root");
    CHECK(rmdir("/tmp/musl_work") == 0, "rmdir");

    printf("[MUSL_CLI_S2] umask, statx, statfs, chmod, symlink, fchdir & readdir OK\n");
    return 0;
}

static int test_proc_signals_select(void) {
    stack_t oss;
    memset(&oss, 0, sizeof(oss));
    CHECK(sigaltstack(NULL, &oss) == 0, "sigaltstack query");
    CHECK((oss.ss_flags & SS_DISABLE) != 0, "sigaltstack disabled default");

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sigusr1;
    CHECK(sigaction(SIGUSR1, &sa, NULL) == 0, "sigaction SIGUSR1");
    CHECK(raise(SIGUSR1) == 0, "raise SIGUSR1 (tgkill)");
    CHECK(usr1_hits == 1, "SIGUSR1 handler invoked");

    int pfd[2];
    CHECK(pipe(pfd) == 0, "pipe");
    pid_t pid = fork();
    CHECK(pid >= 0, "fork");
    if (pid == 0) {
        close(pfd[0]);
        dup2(pfd[1], STDOUT_FILENO);
        close(pfd[1]);
        const char msg[] = "PIPE_FORK_OK\n";
        (void)write(STDOUT_FILENO, msg, sizeof(msg) - 1);
        _exit(42);
    }
    close(pfd[1]);

    fd_set rfds;
    FD_ZERO(&rfds);
    FD_SET(pfd[0], &rfds);
    struct timeval tv = { .tv_sec = 2, .tv_usec = 0 };
    int sret = select(pfd[0] + 1, &rfds, NULL, NULL, &tv);
    CHECK(sret == 1 && FD_ISSET(pfd[0], &rfds), "select pipe read ready");

    char pbuf[32];
    memset(pbuf, 0, sizeof(pbuf));
    ssize_t pr = read(pfd[0], pbuf, sizeof(pbuf) - 1);
    CHECK(pr == 13 && strcmp(pbuf, "PIPE_FORK_OK\n") == 0, "pipe child output");
    close(pfd[0]);

    int status = 0;
    CHECK(waitpid(pid, &status, 0) == pid, "waitpid");
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 42, "child exit status 42");

    printf("[MUSL_CLI_S3] fork, pipe/dup2, select, sigaction & tgkill OK\n");
    return 0;
}

static int test_musl_pthreads(void) {
    pthread_mutex_t mtx = PTHREAD_MUTEX_INITIALIZER;
    pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
    int ready = 0;
    int waiting = 0;
    int counter = 0;
    struct worker_ctx ctx = {
        .mtx = &mtx,
        .cv = &cv,
        .ready = &ready,
        .waiting = &waiting,
        .counter = &counter,
        .iters = 5000,
    };

    pthread_t th[2];
    CHECK(pthread_create(&th[0], NULL, pthread_worker, &ctx) == 0, "pthread_create 0");
    CHECK(pthread_create(&th[1], NULL, pthread_worker, &ctx) == 0, "pthread_create 1");

    for (;;) {
        pthread_mutex_lock(&mtx);
        int w = waiting;
        if (w >= 2) {
            ready = 1;
            pthread_cond_broadcast(&cv);
            pthread_mutex_unlock(&mtx);
            break;
        }
        pthread_mutex_unlock(&mtx);
        sched_yield();
    }

    CHECK(pthread_join(th[0], NULL) == 0, "pthread_join 0");
    CHECK(pthread_join(th[1], NULL) == 0, "pthread_join 1");
    CHECK(counter == 10000, "pthread mutex/cond counter == 10000");

    printf("[MUSL_CLI_S4] musl pthreads mutex/cond synchronization (counter=%d) OK\n", counter);
    return 0;
}

static int test_pty_entropy_sys(void) {
    int ptmx = open("/dev/ptmx", O_RDWR);
    CHECK(ptmx >= 0, "open /dev/ptmx");
    unsigned int ptn = 999;
    int unlock = 0;
    CHECK(ioctl(ptmx, TIOCGPTN, &ptn) == 0, "TIOCGPTN");
    CHECK(ioctl(ptmx, TIOCSPTLCK, &unlock) == 0, "TIOCSPTLCK");

    char pts_path[32];
    snprintf(pts_path, sizeof(pts_path), "/dev/pts/%u", ptn);
    int pts = open(pts_path, O_RDWR | O_NOCTTY);
    CHECK(pts >= 0, "open /dev/pts/N");
    CHECK(write(ptmx, "hi\n", 3) == 3, "write master");
    char sbuf[16];
    memset(sbuf, 0, sizeof(sbuf));
    CHECK(read(pts, sbuf, sizeof(sbuf) - 1) == 3, "read slave");
    CHECK(strcmp(sbuf, "hi\n") == 0, "pty roundtrip");
    close(pts);
    close(ptmx);

    unsigned char r1[32], r2[32];
    CHECK(getrandom(r1, sizeof(r1), 0) == (ssize_t)sizeof(r1), "getrandom r1");
    CHECK(getrandom(r2, sizeof(r2), 0) == (ssize_t)sizeof(r2), "getrandom r2");
    CHECK(memcmp(r1, r2, sizeof(r1)) != 0, "getrandom distinct");

    int sfd = open("/sys/kernel/osrelease", O_RDONLY);
    CHECK(sfd >= 0, "open /sys/kernel/osrelease");
    char rel[32];
    memset(rel, 0, sizeof(rel));
    ssize_t rn = read(sfd, rel, sizeof(rel) - 1);
    close(sfd);
    CHECK(rn > 0 && strncmp(rel, "6.6.0-tinux", 11) == 0, "/sys/kernel/osrelease");

    printf("[MUSL_CLI_S5] PTY, getrandom & /sys parity OK\n");
    return 0;
}

int main(void) {
    if (test_stdio_mem_sys() != 0) return 1;
    if (test_fs_metadata() != 0) return 1;
    if (test_proc_signals_select() != 0) return 1;
    if (test_musl_pthreads() != 0) return 1;
    if (test_pty_entropy_sys() != 0) return 1;
    printf("[TINUX_MUSL_CLI] ALL_TESTS_PASS\n");
    fflush(stdout);
    return 0;
}
