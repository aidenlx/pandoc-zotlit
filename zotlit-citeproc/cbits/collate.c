#include <string.h>

volatile int citeproc_warming;
__attribute__((import_module("host"), import_name("collate")))
int host_collate(const char *, int, const char *, int, const char *, int);

int host_compare(const char *a, int n, const char *b, int m,
                 const char *lang, int len) {
  if (!citeproc_warming) return host_collate(a, n, b, m, lang, len);
  int order = memcmp(a, b, n < m ? n : m);
  return order ? order : n - m;
}
