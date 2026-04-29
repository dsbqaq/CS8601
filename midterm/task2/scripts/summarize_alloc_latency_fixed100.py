#!/usr/bin/env python3
import csv
import glob
import math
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


def parse_log(path):
    by_order = {}
    for line in Path(path).read_text(errors="ignore").splitlines():
        m = PATTERN.search(line)
        if not m:
            continue
        order = int(m.group(1))
        latency_ns = int(m.group(2))
        by_order.setdefault(order, []).append(latency_ns)
    return by_order


def main():
    script_dir = Path(__file__).resolve().parent
    task2_dir = script_dir.parent
    raw_dir = task2_dir / "raw_fixed100"
    csv_dir = task2_dir / "csv"
    fig_dir = task2_dir / "fig"
    csv_dir.mkdir(parents=True, exist_ok=True)
    fig_dir.mkdir(parents=True, exist_ok=True)

    frag_levels = ["low_frag", "high_frag"]
    per_order_rows = []
    overall_rows = []
    p95_map = {"low_frag": {}, "high_frag": {}}

    for level in frag_levels:
        logs = sorted(glob.glob(str(raw_dir / level / "*.log")))
        merged_by_order = {}
        merged_all = []

        for log in logs:
            by_order = parse_log(log)
            for order, vals in by_order.items():
                merged_by_order.setdefault(order, []).extend(vals)
                merged_all.extend(vals)

        for order in sorted(merged_by_order.keys()):
            stats = summarize(merged_by_order[order])
            p95_map[level][order] = stats["p95_ns"]
            per_order_rows.append(
                [
                    level,
                    order,
                    stats["count"],
                    stats["avg_ns"],
                    stats["std_ns"],
                    stats["min_ns"],
                    stats["p50_ns"],
                    stats["p95_ns"],
                    stats["max_ns"],
                ]
            )

        overall = summarize(merged_all)
        overall_rows.append(
            [
                level,
                len(logs),
                overall["count"],
                overall["avg_ns"],
                overall["std_ns"],
                overall["min_ns"],
                overall["p50_ns"],
                overall["p95_ns"],
                overall["max_ns"],
            ]
        )

    per_order_csv = csv_dir / "task2_fixed100_order_stats.csv"
    with per_order_csv.open("w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(
            [
                "frag_level",
                "order",
                "count",
                "avg_ns",
                "std_ns",
                "min_ns",
                "p50_ns",
                "p95_ns",
                "max_ns",
            ]
        )
        writer.writerows(per_order_rows)

    overall_csv = csv_dir / "task2_fixed100_overall_stats.csv"
    with overall_csv.open("w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(
            [
                "frag_level",
                "num_log_files",
                "total_samples",
                "avg_ns",
                "std_ns",
                "min_ns",
                "p50_ns",
                "p95_ns",
                "max_ns",
            ]
        )
        writer.writerows(overall_rows)

    # Optional figure
    try:
        import matplotlib.pyplot as plt

        # Use shared orders only so both bars are comparable per order.
        all_orders = sorted(set(p95_map["low_frag"].keys()) & set(p95_map["high_frag"].keys()))
        low_vals = [p95_map["low_frag"].get(o, 0) for o in all_orders]
        high_vals = [p95_map["high_frag"].get(o, 0) for o in all_orders]

        x = range(len(all_orders))
        width = 0.38
        plt.figure(figsize=(10, 4.5))
        plt.bar([i - width / 2 for i in x], low_vals, width=width, label="low_frag")
        plt.bar([i + width / 2 for i in x], high_vals, width=width, label="high_frag")
        plt.xticks(list(x), [str(o) for o in all_orders])
        plt.xlabel("Page Order")
        plt.ylabel("P95 Allocation Latency (ns)")
        plt.title("Task2 Fixed-100s: P95 Allocation Latency by Page Order")
        plt.legend()
        plt.tight_layout()
        plt.savefig(fig_dir / "task2_fixed100_p95_order_compare.png", dpi=220)
        plt.close()
    except Exception:
        pass

    print(f"Done. Wrote: {per_order_csv}")
    print(f"Done. Wrote: {overall_csv}")
    print(f"Optional figure path: {fig_dir / 'task2_fixed100_p95_order_compare.png'}")


if __name__ == "__main__":
    main()
