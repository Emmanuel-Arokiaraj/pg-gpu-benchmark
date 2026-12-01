#!/usr/bin/env python3
"""Summarise <results>/runs/** into summary.csv and summary.md.

usage: analyze.py [results_dir]      (default: ./results)

Per (variant, table, query, clients, kind): median across repetitions of throughput,
p50/p95/p99 latency, failures/aborts, and whether the GPU was actually used
(average GPU utilisation > 1%).  Speedup = baseline p50 / GPU p50 (README definition).
Throughput comes from pgbench's own summary, percentiles from its per-transaction log
(which may be sampled for very fast queries).  Standard library only.
"""
import csv, glob, os, re, statistics, sys
from collections import defaultdict

RES = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "results")
RUNS = os.path.join(RES, "runs")


def pct(v, p):
    if not v:
        return float("nan")
    k = (len(v) - 1) * p / 100.0
    lo, hi = int(k), min(int(k) + 1, len(v) - 1)
    return v[lo] + (v[hi] - v[lo]) * (k - lo)


def meta_of(path):
    m = {}
    for line in open(path):
        if "=" in line:
            k, v = line.rstrip("\n").split("=", 1)
            m[k] = v
    return m


def read_run(meta_path):
    base = meta_path[:-5]
    m = meta_of(meta_path)
    lat, fails = [], 0
    for lf in glob.glob(base + ".log*"):
        for line in open(lf):
            f = line.split()
            if len(f) < 6:
                continue
            try:
                lat.append(float(f[2]) / 1000.0)
            except ValueError:          # "failed", "deadlock", ...
                fails += 1
    txt = open(base + ".txt").read() if os.path.exists(base + ".txt") else ""
    mf = re.search(r"number of failed transactions: (\d+)", txt)
    if mf:
        fails = max(fails, int(mf.group(1)))
    aborted = len(re.findall(r"(?i)client \d+ (?:script \d+ )?aborted|Run was aborted", txt))
    mt = re.search(r"number of transactions actually processed: (\d+)", txt)
    dur = float(m.get("duration", 0))
    tps = int(mt.group(1)) / dur if (mt and dur) else float("nan")
    gu, gm = [], []
    gp = base + ".gpu.csv"
    if os.path.exists(gp):
        for line in open(gp):
            try:
                u, mem = [float(x) for x in line.strip().split(",")]
                gu.append(u); gm.append(mem)
            except ValueError:
                pass
    cpu = []
    vp = base + ".vmstat.txt"
    if os.path.exists(vp):
        for line in open(vp):
            f = line.split()
            if len(f) >= 15 and f[0].isdigit():
                cpu.append(100 - float(f[14]))
    lat.sort()
    return dict(m, tps=tps, p50=pct(lat, 50), p95=pct(lat, 95), p99=pct(lat, 99), failed=fails, aborted=aborted,
                gpu_util_avg=statistics.mean(gu) if gu else float("nan"), gpu_util_max=max(gu) if gu else float("nan"),
                gpu_mem_max=max(gm) if gm else float("nan"), cpu_busy_avg=statistics.mean(cpu) if cpu else float("nan"))


def med(xs):
    xs = [x for x in xs if x == x]
    return statistics.median(xs) if xs else float("nan")


def main():
    runs = [read_run(p) for p in glob.glob(os.path.join(RUNS, "*", "*.meta"))]
    runs = [r for r in runs if r.get("kind") in ("warm", "cold")]
    groups = defaultdict(list)
    for r in runs:
        groups[(r["variant"], r["table"], r["query"], int(r["clients"]), r["kind"])].append(r)
    rows = []
    for key, rs in sorted(groups.items()):
        rows.append(dict(zip(["variant", "table", "query", "clients", "kind"], key), reps=len(rs),
                         tps=med([x["tps"] for x in rs]), p50_ms=med([x["p50"] for x in rs]),
                         p95_ms=med([x["p95"] for x in rs]), p99_ms=med([x["p99"] for x in rs]),
                         failed=sum(x["failed"] for x in rs), aborted=sum(x["aborted"] for x in rs),
                         gpu_util_avg=med([x["gpu_util_avg"] for x in rs]), gpu_util_max=max(x["gpu_util_max"] for x in rs),
                         gpu_mem_max_mib=max(x["gpu_mem_max"] for x in rs), cpu_busy_avg=med([x["cpu_busy_avg"] for x in rs])))
    if not rows:
        sys.exit("no runs found")
    with open(os.path.join(RES, "summary.csv"), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0])); w.writeheader(); w.writerows(rows)

    idx = {(r["variant"], r["table"], r["query"], r["clients"], r["kind"]): r for r in rows}
    md = ["# Summary (median of repetitions)", "",
          "Speedup = baseline p50 latency / GPU p50 latency; TPS ratio = GPU qps / baseline qps.",
          "`GPU used` = average GPU utilisation above 1% during the run. Where it is `no`, the GPU instance ran the query on the CPU.", ""]
    pairs = [("cpu", "gpu", "CPU vs GPU, identical settings"),
             ("cpu", "gpu_pwbest", "CPU vs GPU at the GPU's own best worker count (disclosed extra row)"),
             ("cpu", "gpu_off", "Control: CPU vs GPU instance with the extension disabled"),
             ("cpu", "bolt", "Phase 2: CPU vs pg_bolt (GPU snapshot, never refreshed), concurrent writes"),
             ("cpu", "bolt_sync", "Phase 2: CPU vs pg_bolt refreshed every 10 s, concurrent writes"),
             ("cpu", "strom", "Phase 2: CPU vs PG-Strom (live heap), concurrent writes")]
    for base, gpu, title in pairs:
        sel = [(k, g) for k, g in sorted(idx.items()) if k[0] == gpu]
        if not sel:
            continue
        md += [f"## {title}: `{base}` vs `{gpu}`", "",
               "| table | query | clients | base qps | GPU qps | qps ratio | base p50 ms | GPU p50 ms | speedup | base p99 | GPU p99 | GPU used | GPU util avg/max % | GPU mem MiB | GPU fail+abort | base fail+abort |",
               "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"]
        for (var, tb, q, c, kd), g in sel:
            b = idx.get((base, tb, q, c, kd))
            if not b:
                continue
            sp = b["p50_ms"] / g["p50_ms"] if g["p50_ms"] else float("nan")
            tr = g["tps"] / b["tps"] if b["tps"] else float("nan")
            used = "yes" if g["gpu_util_avg"] > 1 else "no"
            md.append(f"| {tb} | {q} | {c}{' (cold)' if kd == 'cold' else ''} | {b['tps']:.2f} | {g['tps']:.2f} | {tr:.2f}x | "
                      f"{b['p50_ms']:.1f} | {g['p50_ms']:.1f} | {sp:.2f}x | {b['p99_ms']:.1f} | {g['p99_ms']:.1f} | {used} | "
                      f"{g['gpu_util_avg']:.0f}/{g['gpu_util_max']:.0f} | {g['gpu_mem_max_mib']:.0f} | "
                      f"{g['failed'] + g['aborted']} | {b['failed'] + b['aborted']} |")
        md.append("")
    open(os.path.join(RES, "summary.md"), "w").write("\n".join(md) + "\n")
    print(f"wrote {RES}/summary.csv and summary.md ({len(rows)} groups, {len(runs)} runs)")


if __name__ == "__main__":
    main()
