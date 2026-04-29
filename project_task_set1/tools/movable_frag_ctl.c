// SPDX-License-Identifier: MIT
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#define _POSIX_C_SOURCE 200809L

#include <ctype.h>
#include <errno.h>
#include <inttypes.h>
#include <signal.h>
#include <stdarg.h>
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

#ifndef MADV_HUGEPAGE
#define MADV_HUGEPAGE 14
#endif

#ifndef MADV_NOHUGEPAGE
#define MADV_NOHUGEPAGE 15
#endif

#define DEFAULT_ORDER 9
#define MB (1024UL * 1024UL)

static volatile sig_atomic_t g_stop = 0;

struct metrics {
  double score;
  double high_ratio;
  uint64_t total_free_pages;
  uint64_t high_order_pages;
  uint64_t low_order_pages;
  uint64_t mid_order_pages;
  long mem_available_kb;
  int zones_seen;
};

struct span {
  uint8_t *addr;
  size_t bytes;
  size_t resident_pages;
  int active;
};

struct span_list {
  struct span *items;
  size_t count;
  size_t capacity;
  size_t mapped_bytes;
  size_t resident_pages;
};

struct config {
  double target_score;
  double tolerance;
  int order;
  const char *zone_filter;
  long hold_sec;
  long status_sec;
  long settle_ms;
  long max_iters;
  size_t span_mb;
  size_t batch_spans;
  size_t max_mb;
  long min_available_kb;
  long keep_stride_pages;
  int compact_before;
  int compact_on_release;
  int use_thp;
  const char *kernel_control_path;
  long kernel_keep_pages;
  long kernel_batch_blocks;
  const char *csv_path;
  const char *ready_file;
};

static void on_signal(int signo) {
  (void)signo;
  g_stop = 1;
}

static double dabs(double x) {
  return x < 0.0 ? -x : x;
}

static long long now_mono_sec(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (long long)ts.tv_sec;
}

static void sleep_ms(long ms) {
  if (ms <= 0) {
    return;
  }
  usleep((useconds_t)ms * 1000u);
}

static long parse_long(const char *s, const char *name) {
  char *end = NULL;
  long v;
  errno = 0;
  v = strtol(s, &end, 10);
  if (errno || end == s || *end != '\0') {
    fprintf(stderr, "Invalid %s: %s\n", name, s);
    exit(2);
  }
  return v;
}

static double parse_double(const char *s, const char *name) {
  char *end = NULL;
  double v;
  errno = 0;
  v = strtod(s, &end);
  if (errno || end == s || *end != '\0') {
    fprintf(stderr, "Invalid %s: %s\n", name, s);
    exit(2);
  }
  return v;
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

static int read_buddyinfo(struct metrics *out, int target_order,
                          const char *zone_filter) {
  FILE *fp = fopen("/proc/buddyinfo", "r");
  char line[1024];
  uint64_t total = 0;
  uint64_t high = 0;
  uint64_t low = 0;
  uint64_t mid = 0;
  int zones = 0;

  memset(out, 0, sizeof(*out));
  out->mem_available_kb = read_mem_available_kb();

  if (!fp) {
    fprintf(stderr, "Failed to open /proc/buddyinfo: %s\n", strerror(errno));
    return -1;
  }

  while (fgets(line, sizeof(line), fp)) {
    int node = -1;
    int used = 0;
    char zone[64];
    char *p;
    int order = 0;

    if (sscanf(line, "Node %d, zone %63s %n", &node, zone, &used) < 2) {
      continue;
    }
    (void)node;
    if (zone_filter && strcmp(zone_filter, zone) != 0) {
      continue;
    }

    p = line + used;
    zones++;
    while (*p) {
      uint64_t blocks;
      char *end = NULL;
      while (*p && !isdigit((unsigned char)*p)) {
        p++;
      }
      if (!*p) {
        break;
      }
      errno = 0;
      blocks = strtoull(p, &end, 10);
      if (errno || end == p) {
        break;
      }
      if (order < 63) {
        uint64_t pages = blocks << order;
        total += pages;
        if (order >= target_order) {
          high += pages;
        } else if (order <= 3) {
          low += pages;
        } else {
          mid += pages;
        }
      }
      order++;
      p = end;
    }
  }

  fclose(fp);

  out->total_free_pages = total;
  out->high_order_pages = high;
  out->low_order_pages = low;
  out->mid_order_pages = mid;
  out->zones_seen = zones;
  if (total > 0) {
    out->high_ratio = (double)high / (double)total;
    out->score = 100.0 * (1.0 - out->high_ratio);
  }
  return zones > 0 ? 0 : -1;
}

static void write_csv_header(FILE *fp) {
  fprintf(fp,
          "mono_sec,phase,score,high_order_ratio,total_free_kb,"
          "high_order_free_kb,mem_available_kb,zones,spans,mapped_mb,"
          "resident_mb\n");
  fflush(fp);
}

static size_t active_spans(const struct span_list *spans) {
  size_t i;
  size_t n = 0;
  for (i = 0; i < spans->count; ++i) {
    if (spans->items[i].active) {
      n++;
    }
  }
  return n;
}

static double bytes_to_mb(size_t bytes) {
  return (double)bytes / (double)MB;
}

static double resident_to_mb(size_t pages, size_t page_size) {
  return ((double)pages * (double)page_size) / (double)MB;
}

static void emit_metrics(FILE *csv, const char *phase, const struct metrics *m,
                         const struct span_list *spans, size_t page_size) {
  uint64_t total_kb = m->total_free_pages * (uint64_t)page_size / 1024ULL;
  uint64_t high_kb = m->high_order_pages * (uint64_t)page_size / 1024ULL;
  double mapped_mb = bytes_to_mb(spans->mapped_bytes);
  double resident_mb = resident_to_mb(spans->resident_pages, page_size);

  printf("MOVFRAG phase=%s score=%.2f high_order_ratio=%.4f "
         "total_free_kb=%" PRIu64 " high_order_free_kb=%" PRIu64
         " mem_available_kb=%ld zones=%d spans=%zu mapped_mb=%.1f "
         "resident_mb=%.1f\n",
         phase, m->score, m->high_ratio, total_kb, high_kb,
         m->mem_available_kb, m->zones_seen, active_spans(spans), mapped_mb,
         resident_mb);
  fflush(stdout);

  if (csv) {
    fprintf(csv,
            "%lld,%s,%.4f,%.6f,%" PRIu64 ",%" PRIu64 ",%ld,%d,%zu,%.3f,"
            "%.3f\n",
            now_mono_sec(), phase, m->score, m->high_ratio, total_kb, high_kb,
            m->mem_available_kb, m->zones_seen, active_spans(spans), mapped_mb,
            resident_mb);
    fflush(csv);
  }
}

static void write_ready_file(const char *path, const struct metrics *m,
                             const struct span_list *spans,
                             size_t page_size) {
  FILE *fp;
  if (!path) {
    return;
  }

  fp = fopen(path, "w");
  if (!fp) {
    fprintf(stderr, "Failed to write ready file %s: %s\n", path,
            strerror(errno));
    return;
  }
  fprintf(fp, "score=%.4f\n", m->score);
  fprintf(fp, "mem_available_kb=%ld\n", m->mem_available_kb);
  fprintf(fp, "spans=%zu\n", active_spans(spans));
  fprintf(fp, "mapped_mb=%.3f\n", bytes_to_mb(spans->mapped_bytes));
  fprintf(fp, "resident_mb=%.3f\n",
          resident_to_mb(spans->resident_pages, page_size));
  fclose(fp);
}

static int maybe_compact_memory(void) {
  FILE *fp = fopen("/proc/sys/vm/compact_memory", "w");
  if (!fp) {
    fprintf(stderr, "compact_memory unavailable: %s\n", strerror(errno));
    return -1;
  }
  fputs("1\n", fp);
  fclose(fp);
  return 0;
}

static int write_kernel_control(const struct config *cfg, const char *fmt, ...) {
  FILE *fp;
  va_list ap;
  int rc;

  if (!cfg->kernel_control_path) {
    return 0;
  }

  fp = fopen(cfg->kernel_control_path, "w");
  if (!fp) {
    fprintf(stderr, "Failed to open kernel control %s: %s\n",
            cfg->kernel_control_path, strerror(errno));
    return -1;
  }

  va_start(ap, fmt);
  rc = vfprintf(fp, fmt, ap);
  va_end(ap);
  fputc('\n', fp);

  if (fclose(fp) != 0) {
    fprintf(stderr, "Failed to close kernel control %s: %s\n",
            cfg->kernel_control_path, strerror(errno));
    return -1;
  }
  if (rc < 0) {
    fprintf(stderr, "Failed to write kernel control command.\n");
    return -1;
  }
  return 0;
}

static int kernel_alloc_batch(const struct config *cfg) {
  return write_kernel_control(cfg, "alloc %d %ld %ld", cfg->order,
                              cfg->kernel_keep_pages,
                              cfg->kernel_batch_blocks);
}

static int kernel_release_batch(const struct config *cfg) {
  long marker_pages = cfg->kernel_batch_blocks * cfg->kernel_keep_pages;
  if (marker_pages <= 0) {
    marker_pages = 1;
  }
  return write_kernel_control(cfg, "release %ld", marker_pages);
}

static int kernel_reset(const struct config *cfg) {
  return write_kernel_control(cfg, "reset");
}

static void init_spans(struct span_list *spans) {
  memset(spans, 0, sizeof(*spans));
}

static int append_span(struct span_list *spans, const struct span *s) {
  struct span *new_items;
  size_t new_capacity;

  if (spans->count == spans->capacity) {
    new_capacity = spans->capacity ? spans->capacity * 2u : 32u;
    new_items = (struct span *)realloc(spans->items,
                                       new_capacity * sizeof(struct span));
    if (!new_items) {
      fprintf(stderr, "realloc failed\n");
      return -1;
    }
    spans->items = new_items;
    spans->capacity = new_capacity;
  }

  spans->items[spans->count++] = *s;
  spans->mapped_bytes += s->bytes;
  spans->resident_pages += s->resident_pages;
  return 0;
}

static void touch_pages(uint8_t *addr, size_t bytes, size_t page_size) {
  size_t off;
  for (off = 0; off < bytes; off += page_size) {
    addr[off] = (uint8_t)(off / page_size);
  }
  if (bytes > 0) {
    addr[bytes - 1] = 0;
  }
}

static size_t apply_sparse_pattern(uint8_t *addr, size_t bytes,
                                   size_t page_size, long keep_stride_pages) {
  size_t pages = bytes / page_size;
  size_t resident = 0;
  size_t i = 0;

  if (keep_stride_pages <= 1) {
    return pages;
  }

  while (i < pages) {
    int keep = ((long)(i % (size_t)keep_stride_pages) == 0);
    if (keep) {
      resident++;
      i++;
      continue;
    }

    {
      size_t start = i;
      while (i < pages &&
             ((long)(i % (size_t)keep_stride_pages) != 0)) {
        i++;
      }
      if (madvise(addr + start * page_size, (i - start) * page_size,
                  MADV_DONTNEED) != 0) {
        fprintf(stderr, "MADV_DONTNEED failed: %s\n", strerror(errno));
      }
    }
  }

  return resident;
}

static int allocate_one_span(struct span_list *spans, const struct config *cfg,
                             size_t page_size) {
  size_t bytes = cfg->span_mb * MB;
  uint8_t *addr;
  struct span s;
  long avail = read_mem_available_kb();

  if (cfg->min_available_kb > 0 && avail >= 0 &&
      avail <= cfg->min_available_kb) {
    fprintf(stderr,
            "Refusing allocation: MemAvailable=%ld kB <= min_available=%ld "
            "kB\n",
            avail, cfg->min_available_kb);
    return 1;
  }

  if (cfg->max_mb > 0 &&
      bytes_to_mb(spans->mapped_bytes + bytes) > (double)cfg->max_mb) {
    fprintf(stderr, "Refusing allocation: mapped memory would exceed %zu MB\n",
            cfg->max_mb);
    return 1;
  }

  addr = (uint8_t *)mmap(NULL, bytes, PROT_READ | PROT_WRITE,
                         MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (addr == MAP_FAILED) {
    fprintf(stderr, "mmap(%zu MB) failed: %s\n", cfg->span_mb,
            strerror(errno));
    return -1;
  }

  (void)madvise(addr, bytes, cfg->use_thp ? MADV_HUGEPAGE : MADV_NOHUGEPAGE);
  touch_pages(addr, bytes, page_size);

  memset(&s, 0, sizeof(s));
  s.addr = addr;
  s.bytes = bytes;
  s.resident_pages =
      apply_sparse_pattern(addr, bytes, page_size, cfg->keep_stride_pages);
  s.active = 1;

  if (append_span(spans, &s) != 0) {
    munmap(addr, bytes);
    return -1;
  }
  return 0;
}

static int allocate_batch(struct span_list *spans, const struct config *cfg,
                          size_t page_size) {
  size_t i;
  int made_progress = 0;

  for (i = 0; i < cfg->batch_spans && !g_stop; ++i) {
    int rc = allocate_one_span(spans, cfg, page_size);
    if (rc < 0) {
      return rc;
    }
    if (rc > 0) {
      break;
    }
    made_progress = 1;
    sleep_ms(80);
  }

  return made_progress ? 0 : 1;
}

static size_t release_some_spans(struct span_list *spans, size_t count) {
  size_t released = 0;
  size_t i;

  for (i = spans->count; i > 0 && released < count; --i) {
    struct span *s = &spans->items[i - 1];
    if (!s->active) {
      continue;
    }
    if (munmap(s->addr, s->bytes) != 0) {
      fprintf(stderr, "munmap failed: %s\n", strerror(errno));
    }
    s->active = 0;
    spans->mapped_bytes -= s->bytes;
    spans->resident_pages -= s->resident_pages;
    released++;
  }

  return released;
}

static void release_all_spans(struct span_list *spans) {
  while (active_spans(spans) > 0) {
    (void)release_some_spans(spans, active_spans(spans));
  }
  free(spans->items);
  memset(spans, 0, sizeof(*spans));
}

static void apply_level_preset(struct config *cfg, const char *level) {
  if (strcmp(level, "L1") == 0 || strcmp(level, "l1") == 0) {
    cfg->target_score = 5.0;
    cfg->compact_before = 1;
    cfg->keep_stride_pages = 1;
  } else if (strcmp(level, "L2") == 0 || strcmp(level, "l2") == 0) {
    cfg->target_score = 15.0;
    cfg->keep_stride_pages = 16;
  } else if (strcmp(level, "L3") == 0 || strcmp(level, "l3") == 0) {
    cfg->target_score = 30.0;
    cfg->keep_stride_pages = 32;
    if (cfg->batch_spans < 8) {
      cfg->batch_spans = 8;
    }
  } else {
    fprintf(stderr, "Unknown level preset: %s\n", level);
    exit(2);
  }
}

static void usage(const char *prog) {
  fprintf(stderr,
          "Usage: %s (--level L1|L2|L3 | --target-score N) [options]\n"
          "\n"
          "Fragmentation target:\n"
          "  --level L1|L2|L3         Presets: L1=5, L2=15, L3=30\n"
          "  --target-score N         Buddyinfo score target, 0..100\n"
          "  --tolerance N            Accepted score error (default 2)\n"
          "  --order N                Target high order for score (default 9)\n"
          "  --zone NAME              Only score one buddyinfo zone\n"
          "\n"
          "Movable-page pattern:\n"
          "  --span-mb N              Virtual span per allocation (default 16)\n"
          "  --batch-spans N          Spans per feedback step (default 4)\n"
          "  --max-mb N               Maximum mapped MB (default 4096)\n"
          "  --keep-stride-pages N    Keep 1 page every N pages after faulting\n"
          "                           (default 16; larger usually fragments more)\n"
          "  --min-available-kb N     Safety floor for MemAvailable (default 800000)\n"
          "  --thp                    Ask for huge pages instead of disabling THP\n"
          "\n"
          "Kernel actuator mode:\n"
          "  --kernel-control PATH    Use kernel debugfs actuator instead of mmap\n"
          "                           (e.g. /sys/kernel/debug/movfrag/control)\n"
          "  --kernel-keep-pages N    Marker pages kept per high-order block (default 1)\n"
          "  --kernel-batch-blocks N  High-order blocks per feedback step (default 8)\n"
          "\n"
          "Runtime:\n"
          "  --hold-sec N             Hold achieved state for N seconds (default 60)\n"
          "  --status-sec N           Print while holding every N seconds (default 5)\n"
          "  --settle-ms N            Sleep after each adjustment (default 1000)\n"
          "  --max-iters N            Feedback loop cap (default 80)\n"
          "  --compact-before         Write 1 to /proc/sys/vm/compact_memory first\n"
          "  --no-compact-on-release  Do not compact when reducing the score\n"
          "  --csv PATH               Write machine-readable samples\n"
          "  --ready-file PATH        Create this file when entering hold phase\n",
          prog);
}

static void parse_args(int argc, char **argv, struct config *cfg) {
  int i;

  cfg->target_score = -1.0;
  cfg->tolerance = 2.0;
  cfg->order = DEFAULT_ORDER;
  cfg->zone_filter = NULL;
  cfg->hold_sec = 60;
  cfg->status_sec = 5;
  cfg->settle_ms = 1000;
  cfg->max_iters = 80;
  cfg->span_mb = 16;
  cfg->batch_spans = 4;
  cfg->max_mb = 4096;
  cfg->min_available_kb = 800000;
  cfg->keep_stride_pages = 16;
  cfg->compact_before = 0;
  cfg->compact_on_release = 1;
  cfg->use_thp = 0;
  cfg->kernel_control_path = NULL;
  cfg->kernel_keep_pages = 1;
  cfg->kernel_batch_blocks = 8;
  cfg->csv_path = NULL;
  cfg->ready_file = NULL;

  for (i = 1; i < argc; ++i) {
    if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
      usage(argv[0]);
      exit(0);
    } else if (strcmp(argv[i], "--level") == 0 && i + 1 < argc) {
      apply_level_preset(cfg, argv[++i]);
    } else if (strcmp(argv[i], "--target-score") == 0 && i + 1 < argc) {
      cfg->target_score = parse_double(argv[++i], "--target-score");
    } else if (strcmp(argv[i], "--tolerance") == 0 && i + 1 < argc) {
      cfg->tolerance = parse_double(argv[++i], "--tolerance");
    } else if (strcmp(argv[i], "--order") == 0 && i + 1 < argc) {
      cfg->order = (int)parse_long(argv[++i], "--order");
    } else if (strcmp(argv[i], "--zone") == 0 && i + 1 < argc) {
      cfg->zone_filter = argv[++i];
    } else if (strcmp(argv[i], "--span-mb") == 0 && i + 1 < argc) {
      cfg->span_mb = (size_t)parse_long(argv[++i], "--span-mb");
    } else if (strcmp(argv[i], "--batch-spans") == 0 && i + 1 < argc) {
      cfg->batch_spans = (size_t)parse_long(argv[++i], "--batch-spans");
    } else if (strcmp(argv[i], "--max-mb") == 0 && i + 1 < argc) {
      cfg->max_mb = (size_t)parse_long(argv[++i], "--max-mb");
    } else if (strcmp(argv[i], "--keep-stride-pages") == 0 &&
               i + 1 < argc) {
      cfg->keep_stride_pages = parse_long(argv[++i], "--keep-stride-pages");
    } else if (strcmp(argv[i], "--min-available-kb") == 0 && i + 1 < argc) {
      cfg->min_available_kb = parse_long(argv[++i], "--min-available-kb");
    } else if (strcmp(argv[i], "--hold-sec") == 0 && i + 1 < argc) {
      cfg->hold_sec = parse_long(argv[++i], "--hold-sec");
    } else if (strcmp(argv[i], "--status-sec") == 0 && i + 1 < argc) {
      cfg->status_sec = parse_long(argv[++i], "--status-sec");
    } else if (strcmp(argv[i], "--settle-ms") == 0 && i + 1 < argc) {
      cfg->settle_ms = parse_long(argv[++i], "--settle-ms");
    } else if (strcmp(argv[i], "--max-iters") == 0 && i + 1 < argc) {
      cfg->max_iters = parse_long(argv[++i], "--max-iters");
    } else if (strcmp(argv[i], "--compact-before") == 0) {
      cfg->compact_before = 1;
    } else if (strcmp(argv[i], "--no-compact-on-release") == 0) {
      cfg->compact_on_release = 0;
    } else if (strcmp(argv[i], "--thp") == 0) {
      cfg->use_thp = 1;
    } else if (strcmp(argv[i], "--kernel-control") == 0 && i + 1 < argc) {
      cfg->kernel_control_path = argv[++i];
    } else if (strcmp(argv[i], "--kernel-keep-pages") == 0 && i + 1 < argc) {
      cfg->kernel_keep_pages = parse_long(argv[++i], "--kernel-keep-pages");
    } else if (strcmp(argv[i], "--kernel-batch-blocks") == 0 &&
               i + 1 < argc) {
      cfg->kernel_batch_blocks = parse_long(argv[++i],
                                            "--kernel-batch-blocks");
    } else if (strcmp(argv[i], "--csv") == 0 && i + 1 < argc) {
      cfg->csv_path = argv[++i];
    } else if (strcmp(argv[i], "--ready-file") == 0 && i + 1 < argc) {
      cfg->ready_file = argv[++i];
    } else {
      usage(argv[0]);
      exit(2);
    }
  }

  if (cfg->target_score < 0.0 || cfg->target_score > 100.0 ||
      cfg->tolerance < 0.0 || cfg->order < 0 || cfg->order > 30 ||
      cfg->span_mb == 0 || cfg->batch_spans == 0 || cfg->hold_sec < 0 ||
      cfg->status_sec <= 0 || cfg->settle_ms < 0 || cfg->max_iters <= 0 ||
      cfg->keep_stride_pages <= 0 || cfg->kernel_keep_pages <= 0 ||
      cfg->kernel_batch_blocks <= 0) {
    usage(argv[0]);
    exit(2);
  }
}

int main(int argc, char **argv) {
  struct config cfg;
  struct span_list spans;
  struct metrics m;
  FILE *csv = NULL;
  size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
  long iter;
  long long hold_start;

  parse_args(argc, argv, &cfg);
  init_spans(&spans);

  signal(SIGINT, on_signal);
  signal(SIGTERM, on_signal);

  if (cfg.csv_path) {
    csv = fopen(cfg.csv_path, "w");
    if (!csv) {
      fprintf(stderr, "Failed to open CSV %s: %s\n", cfg.csv_path,
              strerror(errno));
      return 1;
    }
    write_csv_header(csv);
  }

  printf("MOVFRAG config target_score=%.2f tolerance=%.2f order=%d "
         "span_mb=%zu batch_spans=%zu max_mb=%zu keep_stride_pages=%ld "
         "min_available_kb=%ld hold_sec=%ld kernel_control=%s "
         "kernel_keep_pages=%ld kernel_batch_blocks=%ld\n",
         cfg.target_score, cfg.tolerance, cfg.order, cfg.span_mb,
         cfg.batch_spans, cfg.max_mb, cfg.keep_stride_pages,
         cfg.min_available_kb, cfg.hold_sec,
         cfg.kernel_control_path ? cfg.kernel_control_path : "none",
         cfg.kernel_keep_pages, cfg.kernel_batch_blocks);
  fflush(stdout);

  if (cfg.kernel_control_path && kernel_reset(&cfg) != 0) {
    release_all_spans(&spans);
    if (csv) {
      fclose(csv);
    }
    return 1;
  }

  if (cfg.compact_before) {
    (void)maybe_compact_memory();
    sleep_ms(cfg.settle_ms);
  }

  if (read_buddyinfo(&m, cfg.order, cfg.zone_filter) != 0) {
    fprintf(stderr, "Could not read a matching zone from /proc/buddyinfo\n");
    release_all_spans(&spans);
    if (csv) {
      fclose(csv);
    }
    return 1;
  }
  emit_metrics(csv, "initial", &m, &spans, page_size);

  for (iter = 0; iter < cfg.max_iters && !g_stop; ++iter) {
    if (dabs(m.score - cfg.target_score) <= cfg.tolerance) {
      break;
    }

    if (m.score < cfg.target_score - cfg.tolerance) {
      int rc;
      if (cfg.kernel_control_path) {
        rc = kernel_alloc_batch(&cfg);
      } else {
        rc = allocate_batch(&spans, &cfg, page_size);
      }
      if (rc != 0) {
        fprintf(stderr, "Allocation stopped before target was reached.\n");
        break;
      }
      sleep_ms(cfg.settle_ms);
      if (read_buddyinfo(&m, cfg.order, cfg.zone_filter) != 0) {
        break;
      }
      emit_metrics(csv, cfg.kernel_control_path ? "raise_kernel" : "raise",
                   &m, &spans, page_size);
    } else {
      size_t released = 0;
      int kernel_rc = 0;
      if (cfg.kernel_control_path) {
        kernel_rc = kernel_release_batch(&cfg);
        released = kernel_rc == 0 ? (size_t)cfg.kernel_batch_blocks : 0;
      } else {
        released = release_some_spans(&spans, cfg.batch_spans);
      }
      if (kernel_rc != 0) {
        break;
      }
      if (cfg.compact_on_release) {
        (void)maybe_compact_memory();
      }
      sleep_ms(cfg.settle_ms);
      if (read_buddyinfo(&m, cfg.order, cfg.zone_filter) != 0) {
        break;
      }
      emit_metrics(csv,
                   released ? (cfg.kernel_control_path ? "lower_kernel"
                                                       : "lower")
                            : "compact",
                   &m, &spans,
                   page_size);
      if (!released && !cfg.compact_on_release) {
        break;
      }
    }
  }

  if (dabs(m.score - cfg.target_score) <= cfg.tolerance) {
    printf("MOVFRAG target_reached score=%.2f target=%.2f tolerance=%.2f\n",
           m.score, cfg.target_score, cfg.tolerance);
  } else {
    printf("MOVFRAG target_not_reached score=%.2f target=%.2f tolerance=%.2f\n",
           m.score, cfg.target_score, cfg.tolerance);
  }
  fflush(stdout);

  write_ready_file(cfg.ready_file, &m, &spans, page_size);

  hold_start = now_mono_sec();
  while (!g_stop && now_mono_sec() - hold_start < cfg.hold_sec) {
    if (read_buddyinfo(&m, cfg.order, cfg.zone_filter) != 0) {
      break;
    }
    emit_metrics(csv, "hold", &m, &spans, page_size);
    sleep((unsigned int)cfg.status_sec);
  }

  if (cfg.kernel_control_path) {
    (void)kernel_reset(&cfg);
  } else {
    release_all_spans(&spans);
  }
  if (cfg.compact_on_release) {
    (void)maybe_compact_memory();
  }
  sleep_ms(cfg.settle_ms);
  if (read_buddyinfo(&m, cfg.order, cfg.zone_filter) == 0) {
    emit_metrics(csv, "released", &m, &spans, page_size);
  }

  if (csv) {
    fclose(csv);
  }

  return 0;
}
