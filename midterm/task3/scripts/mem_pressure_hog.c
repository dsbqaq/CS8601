#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#ifndef MAP_ANONYMOUS
#define MAP_ANONYMOUS MAP_ANON
#endif

static volatile sig_atomic_t g_stop = 0;

static void on_signal(int signo) {
  (void)signo;
  g_stop = 1;
}

static long long now_sec(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (long long)ts.tv_sec;
}

static long read_mem_available_kb(void) {
  FILE *fp = fopen("/proc/meminfo", "r");
  char line[256];
  long value = -1;
  if (!fp) {
    return -1;
  }
  while (fgets(line, sizeof(line), fp)) {
    if (sscanf(line, "MemAvailable: %ld kB", &value) == 1) {
      fclose(fp);
      return value;
    }
  }
  fclose(fp);
  return -1;
}

static void touch_pages(uint8_t *ptr, size_t bytes, size_t page_size) {
  size_t off = 0;
  while (off < bytes) {
    ptr[off] = (uint8_t)(off / page_size);
    off += page_size;
  }
  if (bytes > 0) {
    ptr[bytes - 1] = 0;
  }
}

int main(int argc, char **argv) {
  long target_kb = 1200000;
  long chunk_mb = 256;
  long hold_sec = 90;
  long status_sec = 5;
  long max_chunks = 48;
  int i;
  size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
  size_t chunk_bytes;
  uint8_t **blocks = NULL;
  long block_count = 0;
  long long hold_start;

  for (i = 1; i < argc; ++i) {
    if (strcmp(argv[i], "--target-kb") == 0 && i + 1 < argc) {
      target_kb = atol(argv[++i]);
    } else if (strcmp(argv[i], "--chunk-mb") == 0 && i + 1 < argc) {
      chunk_mb = atol(argv[++i]);
    } else if (strcmp(argv[i], "--hold-sec") == 0 && i + 1 < argc) {
      hold_sec = atol(argv[++i]);
    } else if (strcmp(argv[i], "--status-sec") == 0 && i + 1 < argc) {
      status_sec = atol(argv[++i]);
    } else if (strcmp(argv[i], "--max-chunks") == 0 && i + 1 < argc) {
      max_chunks = atol(argv[++i]);
    } else {
      fprintf(stderr,
              "Usage: %s [--target-kb N] [--chunk-mb N] [--hold-sec N] "
              "[--status-sec N] [--max-chunks N]\n",
              argv[0]);
      return 2;
    }
  }

  if (chunk_mb <= 0 || hold_sec < 0 || status_sec <= 0 || max_chunks <= 0) {
    fprintf(stderr, "Invalid arguments.\n");
    return 2;
  }

  blocks = (uint8_t **)calloc((size_t)max_chunks, sizeof(uint8_t *));
  if (!blocks) {
    perror("calloc");
    return 1;
  }

  signal(SIGINT, on_signal);
  signal(SIGTERM, on_signal);

  chunk_bytes = (size_t)chunk_mb * 1024u * 1024u;
  fprintf(stdout,
          "[memhog] start target_kb=%ld chunk_mb=%ld hold_sec=%ld max_chunks=%ld\n",
          target_kb, chunk_mb, hold_sec, max_chunks);
  fflush(stdout);

  while (!g_stop && block_count < max_chunks) {
    long avail_kb = read_mem_available_kb();
    uint8_t *ptr;

    if (avail_kb >= 0 && avail_kb <= target_kb) {
      fprintf(stdout, "[memhog] target reached MemAvailable=%ld kB blocks=%ld\n",
              avail_kb, block_count);
      fflush(stdout);
      break;
    }

    ptr = (uint8_t *)mmap(NULL, chunk_bytes, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (ptr == MAP_FAILED) {
      fprintf(stderr, "[memhog] mmap failed after %ld blocks: %s\n", block_count,
              strerror(errno));
      break;
    }

    touch_pages(ptr, chunk_bytes, page_size);
    blocks[block_count++] = ptr;
    avail_kb = read_mem_available_kb();
    fprintf(stdout, "[memhog] allocated block=%ld MemAvailable=%ld kB\n",
            block_count, avail_kb);
    fflush(stdout);
    usleep(150000);
  }

  hold_start = now_sec();
  while (!g_stop && now_sec() - hold_start < hold_sec) {
    long avail_kb = read_mem_available_kb();
    fprintf(stdout, "[memhog] holding blocks=%ld MemAvailable=%ld kB\n",
            block_count, avail_kb);
    fflush(stdout);
    sleep((unsigned int)status_sec);
  }

  for (i = 0; i < block_count; ++i) {
    if (blocks[i]) {
      munmap(blocks[i], chunk_bytes);
    }
  }
  free(blocks);

  fprintf(stdout, "[memhog] exit released_blocks=%ld\n", block_count);
  fflush(stdout);
  return 0;
}
