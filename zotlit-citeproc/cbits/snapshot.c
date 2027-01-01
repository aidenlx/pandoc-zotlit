// The start of the module, run once at build time by wizer, which then stores the memory in the module.
// The recipe is the one of ghc-wasm-meta's README, "Using wizer to pre-initialize a WASI reactor module".
#include <Rts.h>
#include <string.h>

extern void warmUp(void);
extern char __stack_low;
extern char __stack_high;
void rts_clearMemory(void);

// Of dlmalloc in the wasi-libc of ghc-wasm-meta.
void malloc_inspect_all(void (*)(void *, void *, size_t, void *), void *);
static void zero_free(void *start, void *end, size_t used, void *arg) {
  (void)arg;
  if (used == 0) memset(start, 0, (char *)end - (char *)start);
}

#ifndef RTSFLAGS
#define RTSFLAGS "-A2m"
#endif

static void start(void) {
  char *args[] = {"zotlit", "+RTS", RTSFLAGS, "-RTS", NULL};
  char **argv = args;
  int argc = 4;
  hs_init_with_rtsopts(&argc, &argv);
}

static void finish(void) {
  hs_perform_gc();
  hs_perform_gc();
  rts_clearMemory();
  malloc_inspect_all(zero_free, NULL);
  memset(&__stack_low, 0, &__stack_high - &__stack_low);
}

// Only the start of the runtime.
__attribute__((export_name("snapshot.started"))) void snapshot_started(void) { start(); finish(); }

// Wizer cannot call the host. The two warm-up results are discarded.
static volatile int warming;
__attribute__((import_module("host"), import_name("collate")))
int host_collate(const char *, int, const char *, int, const char *, int);

int host_compare(const char *a, int n, const char *b, int m,
                 const char *lang, int len) {
  if (!warming) return host_collate(a, n, b, m, lang, len);
  int order = memcmp(a, b, n < m ? n : m);
  return order ? order : n - m;
}

// The start, and two small calls that evaluate what every call needs.
__attribute__((export_name("snapshot.warm"))) void snapshot_warm(void) {
  warming = 1;
  start();
  warmUp();
  finish();
  warming = 0;
}
