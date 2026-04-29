#!/usr/bin/env python3
import csv
import glob
import math
import random
import re
import statistics
from pathlib import Path


PATTERN = re.compile(
    r"CS703.*?order\s*=?\s*(\d+).*?allocation_latency\s*=?\s*(\d+)",
    re.IGNORECASE,
)


def percentile(sorted_vals, p):
    if not sorted_vals:
        return 0
    idx = max(0, min(len(sorted_vals) - 1, math.ceil(len(sorted_vals) * p) - 1))
    return sorted_vals[idx]


def summarize(values):
    vals = sorted(values)
    n = len(vals)
    if n == 0:
        return {
            "count": 0,
            "avg_ns": 0,
            "min_ns": 0,
            "p50_ns": 0,
            "p95_ns": 0,
            "max_ns": 0,
            "std_ns": 0,
        }
    return {
        "count": n,
        "avg_ns": int(sum(vals) / n),
        "min_ns": vals[0],
        "p50_ns": percentile(vals, 0.50),
        "p95_ns": percentile(vals, 0.95),
        "max_ns": vals[-1],
        "std_ns": int(statistics.pstdev(vals)) if n > 1 else 0,
    }


def parse_logs(raw_root, level):
    by_order = {}
    logs = sorted(glob.glob(str(Path(raw_root) / level / "*.log")))
    for log in logs:
        for line in Path(log).read_text(errors="ignore").splitlines():
            m = PATTERN.search(line)
            if not m:
                continue
            order = int(m.group(1))
            latency_ns = int(m.group(2))
            by_order.setdefault(order, []).append(latency_ns)
    return by_order, len(logs)


def sample_to_n(values, n, seed):
    if len(values) <= n:
        return list(values)
    rng = random.Random(seed)
    return rng.sample(values, n)


def main():
    script_dir = Path(__file__).resolve().parent
    task2_dir = script_dir.parent
    raw_root = task2_dir / "raw_fixed100"
    csv_dir = task2_dir / "csv"
    fig_dir = task2_dir / "fig"
    csv_dir.mkdir(parents=True, exist_ok=True)
    fig_dir.mkdir(parents=True, exist_ok=True)

    low_by_order, low_logs = parse_logs(raw_root, "low_frag")
    high_by_order, high_logs = parse_logs(raw_root, "high_frag")

    shared_orders = sorted(set(low_by_order.keys()) & set(high_by_order.keys()))
    if not shared_orders:
        print("No shared page orders found between low_frag and high_frag logs.")
        return

    out_csv = csv_dir / "task2_fixed100_order_stats_balanced.csv"
    rows = []
    pooled_low = []
    pooled_high = []

    for order in shared_orders:
        low_vals = low_by_order.get(order, [])
        high_vals = high_by_order.get(order, [])
        n = min(len(low_vals), len(high_vals))
        if n == 0:
            continue

        # Deterministic sampling seed by order.
        low_balanced = sample_to_n(low_vals, n, seed=703000 + order)
        high_balanced = sample_to_n(high_vals, n, seed=704000 + order)
        pooled_low.extend(low_balanced)
        pooled_high.extend(high_balanced)

        low_stats = summarize(low_balanced)
        high_stats = summarize(high_balanced)
        rows.append(
            [
                order,
                len(low_vals),
                len(high_vals),
                n,
                low_stats["avg_ns"],
                low_stats["p50_ns"],
                low_stats["p95_ns"],
                low_stats["max_ns"],
                high_stats["avg_ns"],
                high_stats["p50_ns"],
                high_stats["p95_ns"],
                high_stats["max_ns"],
            ]
        )

    with out_csv.open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(
            [
                "order",
                "low_raw_count",
                "high_raw_count",
                "balanced_count_per_group",
                "low_avg_ns_balanced",
                "low_p50_ns_balanced",
                "low_p95_ns_balanced",
                "low_max_ns_balanced",
                "high_avg_ns_balanced",
                "high_p50_ns_balanced",
                "high_p95_ns_balanced",
                "high_max_ns_balanced",
            ]
        )
        w.writerows(rows)

    overall_csv = csv_dir / "task2_fixed100_overall_stats_balanced.csv"
    low_overall = summarize(pooled_low)
    high_overall = summarize(pooled_high)
    with overall_csv.open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(
            [
                "frag_level",
                "num_log_files",
                "total_balanced_samples",
                "avg_ns",
                "std_ns",
                "min_ns",
                "p50_ns",
                "p95_ns",
                "max_ns",
            ]
        )
        w.writerow(
            [
                "low_frag",
                low_logs,
                low_overall["count"],
                low_overall["avg_ns"],
                low_overall["std_ns"],
                low_overall["min_ns"],
                low_overall["p50_ns"],
                low_overall["p95_ns"],
                low_overall["max_ns"],
            ]
        )
        w.writerow(
            [
                "high_frag",
                high_logs,
                high_overall["count"],
                high_overall["avg_ns"],
                high_overall["std_ns"],
                high_overall["min_ns"],
                high_overall["p50_ns"],
                high_overall["p95_ns"],
                high_overall["max_ns"],
            ]
        )

    # Figure: balanced p95 comparison by order
    try:
        import matplotlib.pyplot as plt

        orders = [r[0] for r in rows]
        low_p95 = [r[6] for r in rows]
        high_p95 = [r[10] for r in rows]

        x = range(len(orders))
        width = 0.38
        plt.figure(figsize=(10, 4.5))
        plt.bar([i - width / 2 for i in x], low_p95, width=width, label="low_frag_balanced")
        plt.bar([i + width / 2 for i in x], high_p95, width=width, label="high_frag_balanced")
        plt.xticks(list(x), [str(o) for o in orders])
        plt.xlabel("Page Order")
        plt.ylabel("P95 Allocation Latency (ns)")
        plt.title("Task2 Fixed-100s (Balanced): P95 Allocation Latency by Page Order")
        plt.legend()
        plt.tight_layout()
        fig_path = fig_dir / "task2_fixed100_p95_order_compare_balanced.png"
        plt.savefig(fig_path, dpi=220)
        plt.close()
    except Exception:
        fig_path = fig_dir / "task2_fixed100_p95_order_compare_balanced.png"

    print(f"Done. Wrote: {out_csv}")
    print(f"Done. Wrote: {overall_csv}")
    print(f"Optional figure path: {fig_path}")


if __name__ == "__main__":
    main()
