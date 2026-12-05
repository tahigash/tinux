#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <sys/utsname.h>

extern int tinux_dyn_mix(int a, int b);
extern const char *tinux_dyn_tag(void);

static void *dyn_worker(void *arg) {
    int *val = (int *)arg;
    *val = tinux_dyn_mix(*val, 23);
    return NULL;
}

int main(void) {
    int sum = tinux_dyn_mix(19, 23);
    const char *tag = tinux_dyn_tag();
    if (sum != 42 || strcmp(tag, "tinux-alpine-musl-dso-v1") != 0) {
        fprintf(stderr, "DSO call mismatch: sum=%d tag=%s\n", sum, tag ? tag : "null");
        return 1;
    }

    struct utsname ut;
    if (uname(&ut) != 0 || strcmp(ut.sysname, "Linux") != 0) {
        fprintf(stderr, "uname failed\n");
        return 1;
    }

    uint8_t rng[16];
    if (getrandom(rng, sizeof(rng), 0) != (ssize_t)sizeof(rng)) {
        fprintf(stderr, "getrandom failed\n");
        return 1;
    }

    int th_val = 19;
    pthread_t th;
    if (pthread_create(&th, NULL, dyn_worker, &th_val) != 0) {
        fprintf(stderr, "pthread_create failed\n");
        return 1;
    }
    if (pthread_join(th, NULL) != 0 || th_val != 42) {
        fprintf(stderr, "pthread_join failed: th_val=%d\n", th_val);
        return 1;
    }

    char *heap_buf = malloc(128);
    if (!heap_buf) return 1;
    snprintf(heap_buf, 128, "dyn_sum=%d tag=%s rel=%s", sum, tag, ut.release);
    printf("[ALPINE_DYN] %s\n", heap_buf);
    free(heap_buf);
    printf("[TINUX_ALPINE_DYN] ALL_TESTS_PASS\n");
    fflush(stdout);
    return 0;
}
