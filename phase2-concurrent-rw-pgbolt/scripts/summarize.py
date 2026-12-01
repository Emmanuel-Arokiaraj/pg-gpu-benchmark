#!/usr/bin/env python3
"""Phase 2 extras next to analyze.py's speed tables: write integrity, snapshot staleness, refresh cost, GPU faults.
usage: summarize.py <results_dir>   -> <results_dir>/phase2-extra.md"""
import glob
import os
import statistics
import sys

RES = os.path.abspath(sys.argv[1])
CONC = os.path.join(RES, "concurrent")
out = ["# Phase 2: integrity, staleness, refresh cost, faults", ""]

out += ["## Write integrity (every run must PASS)", "", "| arm | runs | pass | fail |", "|---|---|---|---|"]
for arm in sorted(os.listdir(CONC)) if os.path.isdir(CONC) else []:
    f = os.path.join(CONC, arm, "integrity.all.txt")
    if os.path.exists(f):
        lines = open(f).read().splitlines()
        p = sum(1 for line in lines if " PASS " in line)
        fl = [line for line in lines if " FAIL " in line]
        out.append(f"| {arm} | {len(lines)} | {p} | {len(fl)} |")
        for line in fl:
            out.append(f"|  | `{line[:150]}` | | |")
out.append("")

out += ["## pg_bolt snapshot staleness (rows in PostgreSQL minus rows the snapshot returns, sampled at 1 Hz)", "",
        "| arm | level | rep | samples | mean rows behind | max rows behind | % samples stale |", "|---|---|---|---|---|---|---|"]
for arm in ("bolt", "bolt_sync"):
    for f in sorted(glob.glob(os.path.join(CONC, arm, "staleness.*.csv"))):
        tag = os.path.basename(f)[len("staleness."):-4]
        rows = []
        for line in open(f):
            p = line.strip().split(",")
            if len(p) == 3 and all(x.lstrip("-").isdigit() for x in p):
                rows.append(int(p[1]) - int(p[2]))
        if rows:
            stale = 100.0 * sum(1 for r in rows if r != 0) / len(rows)
            out.append(f"| {arm} | {tag} | | {len(rows)} | {statistics.mean(rows):.0f} | {max(rows)} | {stale:.0f}% |")
out.append("")

out += ["## pg_bolt refresh (bolt.sync_table) cost", "", "| arm | file | refreshes | median s | max s |", "|---|---|---|---|---|"]
for f in sorted(glob.glob(os.path.join(CONC, "bolt_sync", "sync.*.csv"))):
    secs = []
    for line in open(f):
        p = line.strip().split(",")
        if len(p) == 2:
            try:
                secs.append(float(p[1]))
            except ValueError:
                pass
    if secs:
        out.append(f"| bolt_sync | {os.path.basename(f)} | {len(secs)} | {statistics.median(secs):.2f} | {max(secs):.2f} |")
out.append("")

out += ["## Snapshot vs PostgreSQL right after the writers stop (pg_bolt) / extension on vs off (PG-Strom)", ""]
for arm in ("bolt", "bolt_sync", "strom"):
    f = os.path.join(CONC, arm, "agreement.all.txt")
    if os.path.exists(f):
        out += [f"### {arm}", "", "```"] + open(f).read().splitlines()[:40] + ["```", ""]

out += ["## GPU fault markers per run (new markers in the server log)", "", "| arm | runs with new faults | total new markers | runs |", "|---|---|---|---|"]
for arm in ("bolt", "bolt_sync", "strom"):
    f = os.path.join(CONC, arm, "faults.all.txt")
    if os.path.exists(f):
        vals = [int(line.rsplit("=", 1)[1]) for line in open(f) if "=" in line]
        out.append(f"| {arm} | {sum(1 for v in vals if v > 0)} | {sum(vals)} | {len(vals)} |")
open(os.path.join(RES, "phase2-extra.md"), "w").write("\n".join(out) + "\n")
print("wrote", os.path.join(RES, "phase2-extra.md"))
