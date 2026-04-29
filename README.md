# Repository Organization

This repository contains two main artifact directories for the memory-fragmentation study: `midterm/` and `project_task_set1/`.  The `midterm/` directory contains the baseline characterization experiments, while `project_task_set1/` contains the cross-layer launch study and the MovFrag fragmentation-control tool.

## `midterm/`

The `midterm/` directory contains three measurement tasks that characterize Android/Linux memory fragmentation from different layers of the system.

### `midterm/task1/`

`task1` profiles buddy-level memory fragmentation under different usage scenarios.  It collects `/proc/buddyinfo` and `/proc/meminfo` snapshots from the phone and analyzes how the distribution of free buddy blocks changes after reboot, after opening apps, and after app-switch stress.

Important contents:

- `collect_task1.sh`: collection script for repeated buddyinfo/meminfo snapshots.
- `analyze_task1.py`: analysis script that computes fragmentation score and low/mid/high order-bucket ratios.
- `raw/`: original snapshots grouped by scenario.
- `csv/`: processed summary statistics.
- `fig/`: figures showing fragmentation score and free-page order-bucket distribution.

### `midterm/task2/`

`task2` studies how fragmentation affects low-level page-allocation latency.  It uses kernel allocation-latency logs to compare low-fragmentation and high-fragmentation states, then reports aggregate latency statistics and per-order p95 latency.

Important contents:

- `scripts/collect_alloc_logs.sh`: collection script for allocation-latency logs.
- `scripts/run_task2_fixed100.sh`: fixed-window rerun script used to reduce sampling bias.
- `scripts/summarize_alloc_latency*.py`: parsers and summarizers for allocation-latency logs.
- `raw/`: initial low-fragmentation and high-fragmentation logs.
- `raw_fixed100/`: fixed 100-second capture-window logs.
- `csv/`: processed latency statistics.
- `fig/`: figures comparing p95 allocation latency across memory states and allocation orders.
- `img/`: Android boot images used for the instrumented-kernel experiment.

### `midterm/task3/`

`task3` measures CPU time consumed by background memory compaction under insufficient-memory workloads.  It uses Perfetto traces and VM counters to attribute runtime to `kcompactd0` and to compare compaction stalls, successes, and failures across app workloads.

Important contents:

- `scripts/run_task3_stressng_mem_insufficient.sh`: stress-ng based insufficient-memory experiment driver.
- `scripts/run_task3_manual_window.sh`: manual interaction-window driver for app-specific operations.
- `scripts/summarize_task3_perfetto.py`: Perfetto trace summarizer for scheduler runtime and VM counter deltas.
- `scripts/task3_perfetto_60s.cfg` and `scripts/task3_perfetto_100s.cfg`: Perfetto trace configurations.
- `bin/stress-ng`: Android-side memory stressor binary.
- `raw_manual/` and `raw_backup_20260421/`: Perfetto traces and raw experiment logs.
- `csv/`: processed compaction statistics.
- `fig/`: figures showing `kcompactd0` runtime and scheduling share.
- `img/`: Android boot images used for the compaction experiment.

## `project_task_set1/`

The `project_task_set1/` directory contains the extended project experiments.  It has two roles: first, connecting low-level allocation behavior to app cold-start latency; second, implementing and validating MovFrag, a tool for producing controlled fragmentation levels.

### Cold-Launch Study

The cold-launch study measures app startup latency under L1/L2/L3 memory-pressure states and aligns it with app-specific low-level allocation-latency records.  L1 is a reboot-and-idle baseline, while L2 and L3 keep progressively stronger memory stressors active during launch.

Important contents:

- `scripts/run_set1_cold_launch_l123.sh`: runs one app under the three memory-pressure states.
- `scripts/run_set1_three_apps_reps3.sh`: batch driver for the three selected apps.
- `raw/`: per-run launch logs, `am start -W` output, logcat `Displayed` records, meminfo/vmstat snapshots, and app-filtered `CS703` allocation logs.
- `task_set1_latency_table.tex`: final LaTeX table summarizing cold-launch latency and low-level allocation latency.

### MovFrag Tool

MovFrag controls fragmentation by targeting a buddyinfo-derived fragmentation score.  The user-space controller samples `/proc/buddyinfo` and drives the system toward a requested score, while the kernel helper provides a direct actuator for splitting high-order movable blocks and keeping marker pages.

Important contents:

- `tools/movable_frag_ctl.c`: user-space controller for measuring and controlling fragmentation.
- `kernel/movfrag_debugfs.c`: kernel debugfs helper that allocates, splits, and releases high-order movable pages.
- `scripts/build_movable_frag_ctl_android.sh`: build script for the Android/aarch64 user-space controller.
- `scripts/run_kernel_movfrag_l123.sh`: final L1/L2/L3 MovFrag validation script.
- `bin/movable_frag_ctl`: compiled Android controller binary.
- `raw_movable_frag_ctl/`: raw and processed outputs from reboot-baseline and kernel-assisted MovFrag validation runs.
- `img/` and `img2/`: Android boot images generated during kernel deployment and testing.

The final MovFrag validation uses three target states: L1, L2, and L3.  These correspond to increasing fragmentation targets and are used to demonstrate that the tool can create distinct, stable, and reversible buddy-level fragmentation levels.
