// rvsmp.c - multi-core correctness test for the SwiftLinux emulator.
// Threads hammer atomics (AMO and LR/SC), a mutex-protected counter and a
// condition-variable ping-pong; the results must match exactly.
// Build: riscv64-linux-gnu-gcc -O2 -static -pthread -o rvsmp rvsmp.c
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>

#define THREADS 4
#define ITERS 400000

static atomic_long amo_counter;
static atomic_int cas_counter;
static long mutex_counter;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static volatile uint64_t plain[THREADS * 8];

static pthread_mutex_t pm = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t pc = PTHREAD_COND_INITIALIZER;
static int turn = 0;
#define ROUNDS 20000

static void *worker(void *arg) {
    long id = (long)arg;
    for (int i = 0; i < ITERS; i++) {
        atomic_fetch_add_explicit(&amo_counter, 1, memory_order_relaxed);
        int v = atomic_load_explicit(&cas_counter, memory_order_relaxed);
        while (!atomic_compare_exchange_weak(&cas_counter, &v, v + 1)) {}
        if ((i & 15) == 0) {
            pthread_mutex_lock(&mu);
            mutex_counter++;
            pthread_mutex_unlock(&mu);
        }
        plain[id * 8] += 1;
    }
    return NULL;
}

static void *pingpong(void *arg) {
    int me = (int)(long)arg;
    for (int r = 0; r < ROUNDS; r++) {
        pthread_mutex_lock(&pm);
        while (turn != me) pthread_cond_wait(&pc, &pm);
        turn = 1 - me;
        pthread_cond_broadcast(&pc);
        pthread_mutex_unlock(&pm);
    }
    return NULL;
}

int main(void) {
    pthread_t t[THREADS];
    for (long i = 0; i < THREADS; i++) pthread_create(&t[i], NULL, worker, (void *)i);
    for (int i = 0; i < THREADS; i++) pthread_join(t[i], NULL);
    long want = (long)THREADS * ITERS;
    long wantMutex = (long)THREADS * ((ITERS + 15) / 16);
    int ok = amo_counter == want && cas_counter == want && mutex_counter == wantMutex;
    for (int i = 0; i < THREADS; i++) ok = ok && plain[i * 8] == ITERS;
    pthread_t a, b;
    pthread_create(&a, NULL, pingpong, (void *)0);
    pthread_create(&b, NULL, pingpong, (void *)1);
    pthread_join(a, NULL);
    pthread_join(b, NULL);
    printf("smp: amo=%ld cas=%d mutex=%ld (want %ld/%ld) pingpong=%d -> %s\n",
           (long)amo_counter, (int)cas_counter, mutex_counter, want, wantMutex, ROUNDS, ok ? "OK" : "FAIL");
    return ok ? 0 : 1;
}
