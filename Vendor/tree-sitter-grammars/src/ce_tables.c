// Restores the parse tables that scripts/vendor-grammars.sh moved out of large grammars. With a cache directory
// (set by the app: its container's Caches), the tables are decompressed once into a file there and mapped
// read-only, so they are clean, reclaimable pages that do not count toward the footprint, as they would be in the
// binary. Without one (tests), or if the file cannot be written, they are decompressed into memory.
#include "ce_tables.h"
#include "../include/ce_grammars.h"
#include <compression.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static char cacheDirectory[1024];

void ce_grammar_set_cache_directory(const char *path) {
  pthread_mutex_lock(&lock);
  strlcpy(cacheDirectory, path ? path : "", sizeof cacheDirectory);
  pthread_mutex_unlock(&lock);
}

static uint32_t fnv1a(const unsigned char *p, size_t n) {
  uint32_t h = 2166136261u;
  for (size_t i = 0; i < n; i++) h = (h ^ p[i]) * 16777619u;
  return h;
}

static void *decode(const unsigned char *packed, size_t packedLength, size_t total) {
  void *raw = malloc(total);
  if (raw && compression_decode_buffer(raw, total, packed, packedLength, NULL, COMPRESSION_LZFSE) != total) {
    free(raw);
    raw = NULL;
  }
  return raw;
}

static void *map_file(const char *path, size_t total) {
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return NULL;
  struct stat st;
  void *p = NULL;
  if (fstat(fd, &st) == 0 && (size_t)st.st_size == total) {
    p = mmap(NULL, total, PROT_READ, MAP_SHARED, fd, 0);
    if (p == MAP_FAILED) p = NULL;
  }
  close(fd);
  return p;
}

/// Maps the cached file for this blob, writing it first if missing. The name holds the size and a hash of the
/// blob, so a changed grammar gets a new file. Written to a temporary name and renamed, so a file with the final
/// name is always complete.
static void *map_cached(const char *name, const unsigned char *packed, size_t packedLength, size_t total) {
  if (!cacheDirectory[0]) return NULL;
  char path[1200], tmp[1300];
  snprintf(path, sizeof path, "%s/%s-%zu-%08x.tables", cacheDirectory, name, total, fnv1a(packed, packedLength));
  void *p = map_file(path, total);
  if (p) return p;
  void *raw = decode(packed, packedLength, total);
  if (!raw) return NULL;
  snprintf(tmp, sizeof tmp, "%s.%d.tmp", path, (int)getpid());
  int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
  int ok = fd >= 0;
  for (size_t done = 0; ok && done < total;) {
    ssize_t n = write(fd, (char *)raw + done, total - done);
    if (n <= 0) ok = 0; else done += (size_t)n;
  }
  if (fd >= 0 && close(fd) != 0) ok = 0;
  if (ok && rename(tmp, path) == 0) {
    p = map_file(path, total);
  } else {
    unlink(tmp);
  }
  if (p) {
    free(raw);
    return p;
  }
  return raw;  // could not cache: keep the decompressed copy
}

void ce_load_tables(const char *name, const unsigned char *packed, size_t packedLength, size_t denseBytes,
                    size_t smallBytes, const uint16_t **dense, const uint16_t **small) {
  pthread_mutex_lock(&lock);
  if (!*dense) {
    size_t total = denseBytes + smallBytes;
    unsigned char *p = map_cached(name, packed, packedLength, total);
    if (!p) p = decode(packed, packedLength, total);
    if (!p) abort();  // out of memory: the language cannot work at all
    *small = (const uint16_t *)(p + denseBytes);
    *dense = (const uint16_t *)p;
  }
  pthread_mutex_unlock(&lock);
}
