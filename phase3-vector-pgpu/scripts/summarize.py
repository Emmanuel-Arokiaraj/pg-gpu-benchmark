#!/usr/bin/env python3
"""Phase 3 tables from the CSVs. usage: summarize.py <results_dir>  -> <results_dir>/summary.md
Sections per dataset: index build (mean/min/max over repeated builds), build-to-build recall spread, retrieval quality at equal
recall (cheapest setting reaching recall@10 >= 0.90 / 0.95), throughput at that setting for 1/8/32 clients."""
import csv
import glob
import os
import statistics
import sys

RES = os.path.abspath(sys.argv[1])
NAMES = {"A": "A pgvector HNSW (CPU)", "B": "B pgvector IVFFlat (CPU)", "C": "C VectorChord, CPU k-means", "D": "D VectorChord, GPU k-means (PGPU)"}


def rd(p):
    return list(csv.DictReader(open(p))) if os.path.exists(p) else []


def f(x, d=3):
    try:
        return f"{float(x):.{d}f}"
    except (TypeError, ValueError):
        return "-"


out = ["# Phase 3 summary", ""]
for dsdir in sorted(glob.glob(os.path.join(RES, "index", "*"))):
    ds = os.path.basename(dsdir)
    out += [f"## {ds}", "", "### Index build", "",
            "| arm | builds | build s (mean) | min | max | index GiB | peak mem GiB | GPU util max % | GPU mem peak MiB |", "|---|---|---|---|---|---|---|---|---|"]
    b = rd(os.path.join(dsdir, "builds.csv"))
    for arm in "ABCD":
        r = [x for x in b if x["arm"] == arm]
        if not r:
            continue
        s = [float(x["build_seconds"]) for x in r]
        out.append(f"| {NAMES[arm]} | {len(r)} | {statistics.mean(s):.1f} | {min(s):.1f} | {max(s):.1f} | {float(r[-1]['index_bytes'])/2**30:.2f} | "
                   f"{max(float(x['peak_mem_gib']) for x in r):.1f} | {max(int(x['gpu_util_max']) for x in r)} | {max(int(x['gpu_mem_peak_mib']) for x in r)} |")
    out += ["", "### Recall of each build at one fixed setting (k-means is randomised, so builds differ)", "",
            "| arm | setting | recall@10 per build | spread |", "|---|---|---|---|"]
    for arm in "ABCD":
        q = rd(os.path.join(RES, "query", ds, f"arm-{arm}.quick.csv"))
        if q:
            v = [float(x["recall10"]) for x in q]
            out.append(f"| {NAMES[arm]} | {q[0]['setting']}={q[0]['value']} | {', '.join(f'{x:.4f}' for x in v)} | {max(v)-min(v):.4f} |")
    for target in (0.90, 0.95):
        out += ["", f"### Equal recall: cheapest setting with recall@10 >= {target}", "",
                "| arm | setting | recall@1 | recall@10 | recall@100 | nDCG@10 | MRR | dist ratio | recall@10 p5 | queries <0.8 | p50 ms | p95 ms | QPS (1 client) | QPS (8) | QPS (32) | p95 ms (32) |",
                "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"]
        for arm in "ABCD":
            sw = rd(os.path.join(RES, "query", ds, f"arm-{arm}.sweep.csv"))
            ok = [x for x in sw if float(x["recall10"]) >= target]
            if not ok:
                best = max((float(x["recall10"]) for x in sw), default=0)
                out.append(f"| {NAMES[arm]} | not reached (best {best:.3f}) |" + " |" * 14)
                continue
            x = ok[0]
            cc = {int(c["clients"]): c for c in rd(os.path.join(RES, "query", ds, f"arm-{arm}.conc.csv")) if float(c["target_recall"]) == target}
            out.append(f"| {NAMES[arm]} | {x['setting']}={x['value']} | {f(x['recall1'])} | {f(x['recall10'])} | {f(x.get('recall100'))} | {f(x['ndcg10'])} | "
                       f"{f(x['mrr'])} | {f(x['dist_ratio'],4)} | {f(x['r10_p5'],2)} | {float(x['frac_below_0.8'])*100:.1f}% | {f(x['p50_ms'],2)} | {f(x['p95_ms'],2)} | "
                       f"{f(x['qps_1c'],1)} | {f(cc.get(8, {}).get('qps'),1)} | {f(cc.get(32, {}).get('qps'),1)} | {f(cc.get(32, {}).get('p95_ms'),1)} |")
    out.append("")
open(os.path.join(RES, "summary.md"), "w").write("\n".join(out) + "\n")
print("wrote", os.path.join(RES, "summary.md"))
