/* Message-passing litmus test for the TSO memory model.
 *
 *   writer: data = 1; flag = 1;          (plain stores, compiler barrier only)
 *   reader: r1 = flag; r2 = data;        (plain loads, compiler barrier only)
 *
 * The outcome r1 == 1 && r2 == 0 is allowed by the Arm memory model and
 * forbidden under TSO. Usage: tso-litmus <iterations> <tso:0|1>. Prints the
 * number of forbidden outcomes. Exit status 2 if the TSO prctl fails.
 *
 * SPDX-License-Identifier: MIT
 */
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/prctl.h>

#ifndef PR_SET_MEM_MODEL
#define PR_SET_MEM_MODEL 0x4d4d444c
#define PR_GET_MEM_MODEL 0x6d4d444c
#define PR_SET_MEM_MODEL_DEFAULT 0
#define PR_SET_MEM_MODEL_TSO 1
#endif

#define SLOTS 1024
struct slot { volatile int data; char pad0[60]; volatile int flag; char pad1[60]; };
static struct slot slots[SLOTS];
static int results[SLOTS][2];
static atomic_int phase;
static atomic_long writer_done; /* rounds the writer has completed */
static long iterations;
static int want_tso;

#define COMPILER_BARRIER() __asm__ __volatile__("" ::: "memory")

static int set_model(void) {
  if (!want_tso) return 0;
  return prctl(PR_SET_MEM_MODEL, PR_SET_MEM_MODEL_TSO, 0, 0, 0);
}

static void wait_phase(int p) { while (atomic_load_explicit(&phase, memory_order_acquire) < p) {} }

static void *writer(void *arg) {
  (void)arg;
  if (set_model()) exit(2);
  for (long round = 0; round < iterations; round++) {
    wait_phase(2 * (int)round + 1);
    for (int i = 0; i < SLOTS; i++) {
      slots[i].data = 1;
      COMPILER_BARRIER();
      slots[i].flag = 1;
    }
    atomic_store_explicit(&writer_done, round + 1, memory_order_seq_cst);
  }
  return NULL;
}

int main(int argc, char **argv) {
  if (argc != 3) { fprintf(stderr, "usage: %s iterations tso(0|1)\n", argv[0]); return 1; }
  iterations = atol(argv[1]);
  want_tso = atoi(argv[2]);
  if (set_model()) { perror("prctl(PR_SET_MEM_MODEL)"); return 2; }
  pthread_t w;
  pthread_create(&w, NULL, writer, NULL);
  long forbidden = 0;
  for (long round = 0; round < iterations; round++) {
    for (int i = 0; i < SLOTS; i++) { slots[i].data = 0; slots[i].flag = 0; }
    atomic_store_explicit(&phase, 2 * (int)round + 1, memory_order_seq_cst);
    for (int i = SLOTS - 1; i >= 0; i--) {   /* read in reverse to race the writer */
      int r1 = slots[i].flag;
      COMPILER_BARRIER();
      int r2 = slots[i].data;
      results[i][0] = r1; results[i][1] = r2;
    }
    for (int i = 0; i < SLOTS; i++) forbidden += results[i][0] == 1 && results[i][1] == 0;
    atomic_store_explicit(&phase, 2 * (int)round + 2, memory_order_seq_cst);
    /* never reset slots while the writer is still in this round */
    while (atomic_load_explicit(&writer_done, memory_order_seq_cst) < round + 1) {}
  }
  pthread_join(w, NULL);
  printf("%ld\n", forbidden);
  return 0;
}
