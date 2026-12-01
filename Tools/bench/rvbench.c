// rvbench.c - CPU benchmark for the SwiftLinux emulator (runs inside the guest).
// Each test prints its wall time; "total" is the figure of merit (lower is better).
// Build: riscv64-linux-gnu-gcc -O2 -static -march=rv64gc -o rvbench rvbench.c
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

static volatile uint64_t sink;

static uint64_t fib(int n) { return n < 2 ? (uint64_t)n : fib(n - 1) + fib(n - 2); }

static uint64_t intmix(uint64_t n) {
    uint64_t a = 88172645463325252ull, b = 1, c = 0;
    for (uint64_t i = 0; i < n; i++) {
        a ^= a << 13; a ^= a >> 7; a ^= a << 17;
        b = b * 6364136223846793005ull + 1442695040888963407ull;
        c += (a % 1000003) ^ (b >> 33);
        if ((a & 7) == 3) c -= i; else c += i >> 3;
    }
    return c;
}

static int cmp(const void *x, const void *y) {
    uint32_t a = *(const uint32_t *)x, b = *(const uint32_t *)y;
    return a < b ? -1 : a > b;
}

static uint64_t sorting(int n) {
    uint32_t *v = malloc(n * sizeof(uint32_t));
    uint32_t s = 12345;
    for (int i = 0; i < n; i++) { s = s * 1103515245u + 12345u; v[i] = s >> 3; }
    qsort(v, n, sizeof(uint32_t), cmp);
    uint64_t r = 0;
    for (int i = 1; i < n; i++) r += v[i] >= v[i - 1];
    free(v);
    return r;
}

static uint64_t memtest(int rounds) {
    size_t sz = 4 << 20;
    char *a = malloc(sz), *b = malloc(sz);
    memset(a, 1, sz);
    uint64_t r = 0;
    for (int i = 0; i < rounds; i++) {
        memcpy(b, a, sz);
        memset(a, i, sz / 2);
        r += b[i * 4099 % sz];
    }
    free(a); free(b);
    return r;
}

static uint32_t crctab[256];
static uint64_t crc(int mb) {
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) c = c & 1 ? 0xEDB88320u ^ (c >> 1) : c >> 1;
        crctab[i] = c;
    }
    size_t sz = 1 << 20;
    unsigned char *buf = malloc(sz);
    for (size_t i = 0; i < sz; i++) buf[i] = (unsigned char)(i * 7 + (i >> 9));
    uint32_t c = 0xFFFFFFFFu;
    for (int m = 0; m < mb; m++)
        for (size_t i = 0; i < sz; i++) c = crctab[(c ^ buf[i]) & 0xFF] ^ (c >> 8);
    free(buf);
    return c;
}

static double matmul(int n) {
    double *a = malloc(n * n * sizeof(double)), *b = malloc(n * n * sizeof(double)), *c = calloc(n * n, sizeof(double));
    for (int i = 0; i < n * n; i++) { a[i] = (i % 17) * 0.25; b[i] = (i % 13) * 0.5; }
    for (int i = 0; i < n; i++)
        for (int k = 0; k < n; k++) {
            double x = a[i * n + k];
            for (int j = 0; j < n; j++) c[i * n + j] += x * b[k * n + j];
        }
    double s = 0;
    for (int i = 0; i < n * n; i++) s += c[i];
    free(a); free(b); free(c);
    return s;
}

static uint64_t strings(int rounds) {
    char buf[256];
    uint64_t r = 0;
    for (int i = 0; i < rounds; i++) {
        snprintf(buf, sizeof buf, "item-%d-%x-the quick brown fox jumps over the lazy dog", i, i * 2654435761u);
        r += strlen(buf);
        r += strstr(buf, "lazy") - buf;
        r += strcmp(buf, "item-5") > 0;
    }
    return r;
}

int main(int argc, char **argv) {
    int scale = argc > 1 ? atoi(argv[1]) : 1;
    double t0 = now(), t, total = 0;
    uint64_t check = 0;
#define RUN(name, expr) do { t = now(); sink = (uint64_t)(expr); t = now() - t; total += t; check = check * 31 + sink; \
    printf("  %-8s %7.3f s  [%016llx]\n", name, t, (unsigned long long)sink); } while (0)
    RUN("fib", fib(26 + scale));
    RUN("intmix", intmix(3000000ull * scale));
    RUN("sort", sorting(150000 * scale));
    RUN("memory", memtest(4 * scale));
    RUN("crc32", crc(4 * scale));
    RUN("matmul", matmul(64 + 32 * scale) * 1000.0);
    RUN("strings", strings(40000 * scale));
    printf("  total    %7.3f s (wall %.3f s) check %016llx\n", total, now() - t0, (unsigned long long)check);
    return 0;
}
