#!/usr/bin/env python3
import os, re, glob, csv, statistics
from collections import defaultdict
import matplotlib.pyplot as plt

TARGET_ORDER = 9  # 对应2MB(4KB基页): 2^9 pages

def parse_one_file(path):
    zone_data = []  # [(node, zone, [counts...])]
    with open(path) as f:
        for line in f:
            m = re.match(r"Node\s+(\d+),\s+zone\s+(\S+)\s+(.*)", line.strip())
            if not m:
                continue
            node = int(m.group(1))
            zone = m.group(2)
            counts = [int(x) for x in re.findall(r"\d+", m.group(3))]
            zone_data.append((node, zone, counts))
    return zone_data

def zone_score(counts, target_order=TARGET_ORDER):
    total_pages = sum(c * (1 << i) for i, c in enumerate(counts))
    high_pages  = sum(c * (1 << i) for i, c in enumerate(counts) if i >= target_order)
    if total_pages == 0:
        return 0.0, 0, 0
    score = 100.0 * (1.0 - high_pages / total_pages)  # 越高越碎
    return score, total_pages, high_pages

def scenario_metrics(sdir):
    files = sorted(glob.glob(os.path.join(sdir, "buddyinfo_*.txt")))
    snap_scores = []
    order_buckets = []  # [low(0-3), mid(4-8), high(9+)] 占比
    for fp in files:
        parsed = parse_one_file(fp)
        node_total = defaultdict(float)
        node_weight = defaultdict(float)
        low = mid = high = total = 0
        for node, zone, counts in parsed:
            zscore, zpages, zhigh = zone_score(counts)
            node_total[node] += zpages
            node_weight[node] += zscore * zpages
            for i, c in enumerate(counts):
                pages = c * (1 << i)
                total += pages
                if i <= 3: low += pages
                elif i <= 8: mid += pages
                else: high += pages
        # 单机一般node0
        all_pages = sum(node_total.values()) or 1
        weighted_score = sum(node_weight.values()) / all_pages
        snap_scores.append(weighted_score)
        order_buckets.append((low/total if total else 0, mid/total if total else 0, high/total if total else 0))

    mean_score = statistics.mean(snap_scores) if snap_scores else 0
    std_score = statistics.pstdev(snap_scores) if len(snap_scores) > 1 else 0
    mean_low  = statistics.mean(x[0] for x in order_buckets) if order_buckets else 0
    mean_mid  = statistics.mean(x[1] for x in order_buckets) if order_buckets else 0
    mean_high = statistics.mean(x[2] for x in order_buckets) if order_buckets else 0
    return mean_score, std_score, mean_low, mean_mid, mean_high, len(files)

root = "midterm/task1/raw"
scenarios = [d for d in sorted(os.listdir(root)) if os.path.isdir(os.path.join(root, d))]
rows = []
for sc in scenarios:
    m = scenario_metrics(os.path.join(root, sc))
    rows.append((sc, *m))

os.makedirs("midterm/task1/csv", exist_ok=True)
with open("midterm/task1/csv/task1_summary.csv", "w", newline="") as f:
    w = csv.writer(f)
    w.writerow(["scenario","frag_score_mean","frag_score_std","low_order_ratio","mid_order_ratio","high_order_ratio","snapshots"])
    w.writerows(rows)

# 图1: 碎片分数
os.makedirs("midterm/task1/fig", exist_ok=True)
x = [r[0] for r in rows]
y = [r[1] for r in rows]
e = [r[2] for r in rows]
plt.figure(figsize=(8,4))
plt.bar(x, y, yerr=e, capsize=4)
plt.ylabel("Fragmentation Score (0-100, higher=worse)")
plt.title("Task1: Fragmentation Score Across Scenarios")
plt.tight_layout()
plt.savefig("midterm/task1/fig/task1_frag_score_bar.png", dpi=200)

# 图2: order桶分布
low = [r[3] for r in rows]
mid = [r[4] for r in rows]
high = [r[5] for r in rows]
plt.figure(figsize=(8,4))
plt.bar(x, low, label="order 0-3")
plt.bar(x, mid, bottom=low, label="order 4-8")
btm = [low[i]+mid[i] for i in range(len(low))]
plt.bar(x, high, bottom=btm, label="order >=9")
plt.ylabel("Ratio of Free Pages")
plt.title("Task1: Free-Page Distribution by Order Buckets")
plt.legend()
plt.tight_layout()
plt.savefig("midterm/task1/fig/task1_order_bucket_stacked.png", dpi=200)

print("Done. CSV and figures are under midterm/task1/")