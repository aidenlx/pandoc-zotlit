__attribute__((import_module("zotlit"), import_name("readFile")))
extern char *host_read(const char *, int, const char *, int);
char *zotlit_read(const char *k, int kl, const char *n, int nl) {
  return host_read(k,kl,n,nl);
}

extern char *beginBibliography(char *, int, char *, int, char *, int);
extern char *beginCitations(char *, int, char *, int, char *, int, char *, int);
extern char *finishRender(char *);

char *renderBibliography(char *i, int il, char *s, int sl, char *l, int ll) {
  return finishRender(beginBibliography(i, il, s, sl, l, ll));
}

char *renderCitations(char *b, int bl, char *i, int il, char *s, int sl, char *l, int ll) {
  return finishRender(beginCitations(b, bl, i, il, s, sl, l, ll));
}
