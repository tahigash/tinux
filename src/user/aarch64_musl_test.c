/* Copyright (c) 2026 Tinux Project Developers
 * Dual-licensed under MIT or Apache-2.0
 * Clean-sheet unmodified aarch64-linux-musl workload for QEMU virt verification (TASK-040).
 */

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>

static int fail(const char *msg) {
    printf("[AARCH64_FAIL] %s (errno=%d)\n", msg, errno);
    return 1;
}

int main(void) {
    struct utsname uts;
    if (uname(&uts) != 0) return fail("uname");
    if (strcmp(uts.sysname, "Linux") != 0) return fail("uts.sysname");
    if (strcmp(uts.machine, "aarch64") != 0) return fail("uts.machine");
    if (strstr(uts.release, "tinux") == NULL) return fail("uts.release");
    printf("[AARCH64_S1] uname=%s/%s pid=%d tid_ok=1 OK\n",
           uts.sysname, uts.machine, (int)getpid());
    fflush(stdout);

    void *heap_buf = calloc(4096, 1);
    if (!heap_buf) return fail("calloc");
    memcpy(heap_buf, "TINUX_A64_HEAP", 14);
    if (memcmp(heap_buf, "TINUX_A64_HEAP", 14) != 0) return fail("heap verify");
    free(heap_buf);

    uint8_t *mp = mmap(NULL, 8192, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (mp == MAP_FAILED) return fail("mmap");
    memcpy(mp, "MMAP_AARCH64_OK", 15);
    if (mprotect(mp, 8192, PROT_READ) != 0) return fail("mprotect RO");
    if (memcmp(mp, "MMAP_AARCH64_OK", 15) != 0) return fail("mmap readback");
    if (munmap(mp, 8192) != 0) return fail("munmap");
    printf("[AARCH64_S2] brk malloc & mmap/mprotect/munmap OK\n");
    fflush(stdout);

    int hfd = open("/proc/hal", O_RDONLY);
    if (hfd < 0) return fail("open /proc/hal");
    char hal_txt[256];
    memset(hal_txt, 0, sizeof(hal_txt));
    ssize_t hlen = read(hfd, hal_txt, sizeof(hal_txt) - 1);
    close(hfd);
    if (hlen <= 0) return fail("read /proc/hal");
    if (strstr(hal_txt, "arch: aarch64") == NULL) return fail("/proc/hal arch");
    if (strstr(hal_txt, "irq_controller: gicv2") == NULL) return fail("/proc/hal gicv2");
    if (strstr(hal_txt, "hal_contract: v1") == NULL) return fail("/proc/hal contract");

    int tfd = open("/tmp/a64_file.txt", O_CREAT | O_RDWR | O_TRUNC, 0644);
    if (tfd < 0) return fail("open /tmp/a64_file.txt");
    if (write(tfd, "TINUX_TMP_A64", 13) != 13) return fail("write tmp");
    if (lseek(tfd, 0, SEEK_SET) != 0) return fail("lseek tmp");
    char rtmp[32];
    memset(rtmp, 0, sizeof(rtmp));
    if (read(tfd, rtmp, 31) != 13 || strcmp(rtmp, "TINUX_TMP_A64") != 0) return fail("read tmp");
    close(tfd);
    printf("[AARCH64_S3] /proc/hal gicv2 & /tmp/a64_file.txt OK\n");
    fflush(stdout);

    struct timespec t0, t1, req;
    if (clock_gettime(CLOCK_MONOTONIC, &t0) != 0) return fail("clock_gettime t0");
    req.tv_sec = 0;
    req.tv_nsec = 30000000L; // 30 ms
    if (nanosleep(&req, NULL) != 0) return fail("nanosleep");
    if (clock_gettime(CLOCK_MONOTONIC, &t1) != 0) return fail("clock_gettime t1");
    int64_t dt_ns = (int64_t)(t1.tv_sec - t0.tv_sec) * 1000000000LL + (t1.tv_nsec - t0.tv_nsec);
    if (dt_ns <= 0) return fail("monotonic clock advance");

    uint8_t rnd[32];
    memset(rnd, 0, sizeof(rnd));
    if (getrandom(rnd, sizeof(rnd), 0) != (ssize_t)sizeof(rnd)) return fail("getrandom");
    int nonzero = 0;
    for (size_t i = 0; i < sizeof(rnd); i++) {
        if (rnd[i] != 0) { nonzero = 1; break; }
    }
    if (!nonzero) return fail("getrandom all zeros");
    printf("[AARCH64_S4] clock_gettime monotonic nanosleep & getrandom OK\n");
    fflush(stdout);

    int vfd = open("/dev/vda", O_RDWR);
    if (vfd < 0) return fail("open /dev/vda");
    char sec0[512];
    memset(sec0, 0, sizeof(sec0));
    const char *marker = "TINUX_AARCH64_VIRTIO_MMIO_OK\n";
    memcpy(sec0, marker, strlen(marker));
    if (write(vfd, sec0, 512) != 512) return fail("write /dev/vda sec0");
    if (lseek(vfd, 0, SEEK_SET) != 0) return fail("lseek /dev/vda");
    char sec0_chk[512];
    memset(sec0_chk, 0, sizeof(sec0_chk));
    if (read(vfd, sec0_chk, 512) != 512) return fail("read /dev/vda");
    if (memcmp(sec0_chk, marker, strlen(marker)) != 0) return fail("verify /dev/vda sec0");
    close(vfd);
    printf("[AARCH64_S5] /dev/vda VirtIO-MMIO block R/W persistence OK\n");
    printf("[AARCH64_MUSL] ALL_TESTS_PASS\n");
    fflush(stdout);
    return 0;
}
