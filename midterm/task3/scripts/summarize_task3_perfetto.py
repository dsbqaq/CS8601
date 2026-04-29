#!/usr/bin/env python3
import argparse
import csv
import math
import re
import shutil
import statistics
import subprocess
from pathlib import Path


QUERY = """
WITH k AS (
  SELECT COALESCE(SUM(s.dur), 0) AS k_dur_ns
  FROM sched s
  JOIN thread t USING(utid)
  WHERE t.name GLOB 'kcompactd*'
),
all_sched AS (
  SELECT COALESCE(SUM(dur), 0) AS total_sched_ns
  FROM sched
),
trace_span AS (
  SELECT COALESCE(MAX(ts) - MIN(ts), 0) AS span_ns
  FROM sched
)
SELECT
  k.k_dur_ns,
  all_sched.total_sched_ns,
  trace_span.span_ns,
  CASE WHEN all_sched.total_sched_ns > 0
       THEN 100.0 * k.k_dur_ns / all_sched.total_sched_ns ELSE 0 END AS k_sched_pct,
  CASE WHEN trace_span.span_ns > 0
       THEN 100.0 * k.k_dur_ns / trace_span.span_ns ELSE 0 END AS k_wall_pct
FROM k, all_sched, trace_span;
""".strip()


NAME_RE = re.compile(
    r"(?P<ts>\d{8}_\d{6})_run(?P<run>\d+)_(?P<state>mem_sufficient|mem_high|mem_insufficient)_(?P<app>[A-Za-z0-9_]+)\.(?P<ext>[^.]+)$"
)


def percentile(values, p):
    vals = sorted(values)
    if not vals:
        return 0.0
    idx = max(0, min(len(vals) - 1, math.ceil(len(vals) * p) - 1))
    return float(vals[idx])


def summarize(values):
    vals = sorted(values)
    if not vals:
        return {
            "count": 0,
            "avg": 0.0,
            "std": 0.0,
            "p50": 0.0,
            "p95": 0.0,
            "max": 0.0,
        }
    return {
        "count": len(vals),
        "avg": float(sum(vals)) / len(vals),
        "std": float(statistics.pstdev(vals)) if len(vals) > 1 else 0.0,
        "p50": percentile(vals, 0.50),
        "p95": percentile(vals, 0.95),
        "max": float(vals[-1]),
    }


def run_trace_query(tp_bin: str, trace_path: Path):
    attempts = [
        [tp_bin, str(trace_path), "-Q", QUERY],
        [tp_bin, str(trace_path), "--query-string", QUERY],
    ]
    last_err = None
    for cmd in attempts:
        try:
            proc = subprocess.run(cmd, check=True, capture_output=True, text=True)
            out = proc.stdout
            if not out:
                continue
            lines = [line.strip() for line in out.splitlines() if line.strip()]
            header_idx = None
            for i, line in enumerate(lines):
                if line.startswith('"k_dur_ns"'):
                    header_idx = i
                    break
            if header_idx is None or header_idx + 1 >= len(lines):
                continue
            csv_lines = [lines[header_idx], lines[header_idx + 1]]
            reader = csv.DictReader(csv_lines)
            row = next(reader, None)
            if row is None:
                continue
            return {
                "k_dur_ns": float(row.get("k_dur_ns", 0) or 0),
                "total_sched_ns": float(row.get("total_sched_ns", 0) or 0),
                "span_ns": float(row.get("span_ns", 0) or 0),
                "k_sched_pct": float(row.get("k_sched_pct", 0) or 0),
                "k_wall_pct": float(row.get("k_wall_pct", 0) or 0),
            }
        except Exception as e:
            last_err = e
    raise RuntimeError(f"Failed trace query for {trace_path}: {last_err}")


def run_trace_query_python(trace_path: Path):
    from perfetto.trace_processor import TraceProcessor

    tp = TraceProcessor(file_path=str(trace_path))
    try:
        for row in tp.query(QUERY):
            return {
                "k_dur_ns": float(getattr(row, "k_dur_ns", 0) or 0),
                "total_sched_ns": float(getattr(row, "total_sched_ns", 0) or 0),
                "span_ns": float(getattr(row, "span_ns", 0) or 0),
                "k_sched_pct": float(getattr(row, "k_sched_pct", 0) or 0),
                "k_wall_pct": float(getattr(row, "k_wall_pct", 0) or 0),
            }
    finally:
        try:
            tp.close()
        except Exception:
            pass

    return {
        "k_dur_ns": 0.0,
        "total_sched_ns": 0.0,
        "span_ns": 0.0,
        "k_sched_pct": 0.0,
        "k_wall_pct": 0.0,
    }


def parse_meta(path: Path):
    m = NAME_RE.match(path.name)
    if not m:
        return {
            "timestamp": "",
            "run": 0,
            "state": path.parent.name,
            "app": path.stem,
        }
    app = m.group("app").replace("_", ".")
    return {
        "timestamp": m.group("ts"),
        "run": int(m.group("run")),
        "state": m.group("state"),
        "app": app,
    }


def gather_traces(raw_dir: Path):
    traces = []
    preferred_states = [s for s in ("mem_sufficient", "mem_high") if (raw_dir / s).exists()]
    if not preferred_states:
        preferred_states = [s for s in ("mem_sufficient", "mem_insufficient") if (raw_dir / s).exists()]
    for state in preferred_states:
        sdir = raw_dir / state
        if not sdir.exists():
            continue
        for pattern in ("*.pftrace", "*.perfetto-trace", "*.trace"):
            traces.extend(sorted(sdir.rglob(pattern)))
    return traces


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--task3-dir", default=str(Path(__file__).resolve().parent.parent))
    parser.add_argument("--trace-processor", default="")
    args = parser.parse_args()

    task3_dir = Path(args.task3_dir).resolve()
    raw_dir = task3_dir / "raw_memhog"
    if not raw_dir.exists():
        raw_dir = task3_dir / "raw"
    csv_dir = task3_dir / "csv"
    fig_dir = task3_dir / "fig"
    csv_dir.mkdir(parents=True, exist_ok=True)
    fig_dir.mkdir(parents=True, exist_ok=True)

    tp_bin = args.trace_processor or shutil.which("trace_processor_shell") or ""
    use_python_tp = False
    if not tp_bin:
        try:
            import perfetto.trace_processor  # noqa: F401

            use_python_tp = True
            print("trace_processor_shell not found, using python perfetto.trace_processor fallback.")
        except Exception:
            raise SystemExit(
                "trace_processor_shell not found. Either:\n"
                "1) pass --trace-processor /path/to/trace_processor_shell, or\n"
                "2) install python package: python3 -m pip install --user perfetto"
            )

    traces = gather_traces(raw_dir)
    if not traces:
        raise SystemExit(f"No trace files found under: {raw_dir}")

    per_trace_rows = []
    for t in traces:
        meta = parse_meta(t)
        if use_python_tp:
            m = run_trace_query_python(t)
        else:
            m = run_trace_query(tp_bin, t)
        per_trace_rows.append(
            {
                "state": meta["state"],
                "app": meta["app"],
                "run": meta["run"],
                "timestamp": meta["timestamp"],
                "trace_file": str(t),
                "kcompactd_cpu_ms": m["k_dur_ns"] / 1e6,
                "kcompactd_sched_pct": m["k_sched_pct"],
                "kcompactd_wall_pct": m["k_wall_pct"],
                "total_sched_ms": m["total_sched_ns"] / 1e6,
                "trace_span_ms": m["span_ns"] / 1e6,
            }
        )

    trace_csv = csv_dir / "task3_trace_stats.csv"
    with trace_csv.open("w", newline="") as f:
        w = csv.DictWriter(
            f,
            fieldnames=[
                "state",
                "app",
                "run",
                "timestamp",
                "trace_file",
                "kcompactd_cpu_ms",
                "kcompactd_sched_pct",
                "kcompactd_wall_pct",
                "total_sched_ms",
                "trace_span_ms",
            ],
        )
        w.writeheader()
        for r in per_trace_rows:
            w.writerow(r)

    # Aggregate by (state, app)
    groups = {}
    for r in per_trace_rows:
        key = (r["state"], r["app"])
        groups.setdefault(key, []).append(r)

    app_state_rows = []
    for (state, app), rows in sorted(groups.items()):
        cpu_vals = [x["kcompactd_cpu_ms"] for x in rows]
        sched_vals = [x["kcompactd_sched_pct"] for x in rows]
        wall_vals = [x["kcompactd_wall_pct"] for x in rows]

        cpu_s = summarize(cpu_vals)
        sched_s = summarize(sched_vals)
        wall_s = summarize(wall_vals)

        app_state_rows.append(
            {
                "state": state,
                "app": app,
                "num_traces": cpu_s["count"],
                "cpu_ms_avg": cpu_s["avg"],
                "cpu_ms_std": cpu_s["std"],
                "cpu_ms_p50": cpu_s["p50"],
                "cpu_ms_p95": cpu_s["p95"],
                "cpu_ms_max": cpu_s["max"],
                "sched_pct_avg": sched_s["avg"],
                "sched_pct_p95": sched_s["p95"],
                "wall_pct_avg": wall_s["avg"],
                "wall_pct_p95": wall_s["p95"],
            }
        )

    app_state_csv = csv_dir / "task3_app_state_stats.csv"
    with app_state_csv.open("w", newline="") as f:
        w = csv.DictWriter(
            f,
            fieldnames=[
                "state",
                "app",
                "num_traces",
                "cpu_ms_avg",
                "cpu_ms_std",
                "cpu_ms_p50",
                "cpu_ms_p95",
                "cpu_ms_max",
                "sched_pct_avg",
                "sched_pct_p95",
                "wall_pct_avg",
                "wall_pct_p95",
            ],
        )
        w.writeheader()
        for r in app_state_rows:
            w.writerow(r)

    # Aggregate by state
    state_groups = {}
    for r in per_trace_rows:
        state_groups.setdefault(r["state"], []).append(r)

    state_rows = []
    for state, rows in sorted(state_groups.items()):
        cpu_vals = [x["kcompactd_cpu_ms"] for x in rows]
        sched_vals = [x["kcompactd_sched_pct"] for x in rows]
        wall_vals = [x["kcompactd_wall_pct"] for x in rows]
        cpu_s = summarize(cpu_vals)
        sched_s = summarize(sched_vals)
        wall_s = summarize(wall_vals)
        state_rows.append(
            {
                "state": state,
                "num_traces": cpu_s["count"],
                "cpu_ms_avg": cpu_s["avg"],
                "cpu_ms_p95": cpu_s["p95"],
                "sched_pct_avg": sched_s["avg"],
                "sched_pct_p95": sched_s["p95"],
                "wall_pct_avg": wall_s["avg"],
                "wall_pct_p95": wall_s["p95"],
            }
        )

    state_csv = csv_dir / "task3_state_stats.csv"
    with state_csv.open("w", newline="") as f:
        w = csv.DictWriter(
            f,
            fieldnames=[
                "state",
                "num_traces",
                "cpu_ms_avg",
                "cpu_ms_p95",
                "sched_pct_avg",
                "sched_pct_p95",
                "wall_pct_avg",
                "wall_pct_p95",
            ],
        )
        w.writeheader()
        for r in state_rows:
            w.writerow(r)

    # Optional figures
    try:
        import matplotlib.pyplot as plt

        apps = sorted(set(r["app"] for r in app_state_rows))
        baseline_label = "mem_sufficient"
        high_label = "mem_high" if any(r["state"] == "mem_high" for r in app_state_rows) else "mem_insufficient"

        suf_map = {r["app"]: r for r in app_state_rows if r["state"] == baseline_label}
        ins_map = {r["app"]: r for r in app_state_rows if r["state"] == high_label}

        x = list(range(len(apps)))
        width = 0.38

        # Figure 1: kcompactd cpu ms (avg) by app
        suf_cpu = [suf_map.get(a, {}).get("cpu_ms_avg", 0.0) for a in apps]
        ins_cpu = [ins_map.get(a, {}).get("cpu_ms_avg", 0.0) for a in apps]
        plt.figure(figsize=(12, 4.8))
        plt.bar([i - width / 2 for i in x], suf_cpu, width=width, label=baseline_label)
        plt.bar([i + width / 2 for i in x], ins_cpu, width=width, label=high_label)
        plt.xticks(x, apps, rotation=25, ha="right")
        plt.ylabel("kcompactd CPU Time (ms, avg)")
        plt.title("Task3: kcompactd CPU Time by App")
        plt.legend()
        plt.tight_layout()
        plt.savefig(fig_dir / "task3_kcompactd_cpu_ms_by_app.png", dpi=220)
        plt.close()

        # Figure 2: kcompactd sched pct (avg) by app
        suf_pct = [suf_map.get(a, {}).get("sched_pct_avg", 0.0) for a in apps]
        ins_pct = [ins_map.get(a, {}).get("sched_pct_avg", 0.0) for a in apps]
        plt.figure(figsize=(12, 4.8))
        plt.bar([i - width / 2 for i in x], suf_pct, width=width, label=baseline_label)
        plt.bar([i + width / 2 for i in x], ins_pct, width=width, label=high_label)
        plt.xticks(x, apps, rotation=25, ha="right")
        plt.ylabel("kcompactd CPU / total sched (%) (avg)")
        plt.title("Task3: kcompactd Scheduling Share by App")
        plt.legend()
        plt.tight_layout()
        plt.savefig(fig_dir / "task3_kcompactd_sched_pct_by_app.png", dpi=220)
        plt.close()
    except Exception:
        pass

    print(f"Done. Wrote: {trace_csv}")
    print(f"Done. Wrote: {app_state_csv}")
    print(f"Done. Wrote: {state_csv}")
    print(f"Optional figures under: {fig_dir}")


if __name__ == "__main__":
    main()
