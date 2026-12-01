#!/usr/bin/env python3
"""Retrieval-quality and speed evaluation of one built index arm against exact ground truth.

usage: evaluate.py <dataset> <arm A|B|C|D> <port> <outdir> --mode quick|full [--tag build1]

Per search setting (1,000 held-out queries, cosine, top-10 unless stated) it records:
  recall@1      the true nearest neighbour is the first result
  recall@10     |returned top-10 ∩ true top-10| / 10
  recall@100    |returned top-100 ∩ true top-100| / 100 (separate LIMIT 100 pass; needs ef_search/probes to allow 100 candidates)
  ndcg@10       binary relevance (id is in the true top-10), position-discounted, normalised by the ideal ordering
  mrr           1 / rank of the true nearest neighbour inside the returned top-10 (0 if absent)
  dist_ratio    mean over queries of mean_k( exact_distance(returned_k) / exact_distance(true_k) ), k=1..10 (1.0 is perfect)
  r10_p5, r10_p50, frac_below_0.8   spread of per-query recall@10 (the mean hides bad queries)
  latency p50/p95/p99 and QPS with ONE client (sequential, after a warm-up pass)
full mode also runs 1, 8 and 32 concurrent clients at the cheapest setting that reaches recall@10 >= 0.90 and >= 0.95.
All distances for dist_ratio are recomputed exactly from the vectors, not taken from the index."""
import argparse
import csv
import json
import os
import statistics
import sys
import threading
import time

import numpy as np
import psycopg

ap = argparse.ArgumentParser()
ap.add_argument("dataset"); ap.add_argument("arm"); ap.add_argument("port", type=int); ap.add_argument("outdir")
ap.add_argument("--mode", default="full"); ap.add_argument("--tag", default="")
ap.add_argument("--conc-seconds", type=int, default=20)
ap.add_argument("--label", default="", help="name for the output files and the arm column (tuning variants); default = the arm letter")
ap.add_argument("--sweep", default="", help="search settings to try, '|'-separated, each used verbatim (for example '8,20|8,40' for a two-level index)")
ap.add_argument("--no-conc", action="store_true", help="skip the concurrency runs")
ap.add_argument("--clients", default="1,8,32", help="client counts for the concurrency runs")
ap.add_argument("--procs", action="store_true", help="clients are separate processes (no Python GIL) instead of threads")
a = ap.parse_args()
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
D = os.path.join(ROOT, "data", a.dataset)
meta = json.load(open(os.path.join(D, "meta.json")))
n, dim, Q, gt_k = meta["rows"], meta["dim"], meta["queries"], meta["gt_k"]
train = np.memmap(os.path.join(D, "train.f32"), dtype=np.float32, mode="r").reshape(n, dim)
test = np.fromfile(os.path.join(D, "test.f32"), dtype=np.float32).reshape(Q, dim)
gt = np.fromfile(os.path.join(D, "gt.i32"), dtype=np.int32).reshape(Q, gt_k)
os.makedirs(a.outdir, exist_ok=True)

SWEEP = {  # GUC, values (lowest to highest cost)
    "A": ("hnsw.ef_search", [10, 20, 40, 80, 160, 320, 640]),
    "B": ("ivfflat.probes", [1, 5, 10, 20, 50, 100, 200]),
    "C": ("vchordrq.probes", [1, 5, 10, 20, 40, 80, 160, 320]),
    "D": ("vchordrq.probes", [1, 5, 10, 20, 40, 80, 160, 320]),
}
QUICK = {"A": 80, "B": 20, "C": 20, "D": 20}
guc, values = SWEEP[a.arm]
if a.sweep:
    values = a.sweep.split("|")
NAME = a.label or a.arm
qtext = ["[" + ",".join(f"{x:.8g}" for x in row) + "]" for row in test]


def connect():
    c = psycopg.connect(host="127.0.0.1", port=a.port, user="postgres", password=os.environ["PGPASSWORD"], dbname="bench", autocommit=True)
    c.execute("SET max_parallel_workers_per_gather = 0")
    return c


def unit(x):
    return x / np.linalg.norm(x, axis=-1, keepdims=True)


def cos_dist(q, ids):
    """exact cosine distance of each query q[i] to train[ids[i]] (ids: (Q, k))"""
    qq = unit(test[q])
    out = np.empty(ids.shape, dtype=np.float64)
    for i, row in enumerate(ids):
        out[i] = 1.0 - unit(np.asarray(train[row]).astype(np.float64)) @ qq[i].astype(np.float64)
    return out


def run_queries(conn, limit, timed):
    ids, lat = [], []
    sql = f"SELECT id FROM vecs ORDER BY embedding <=> %s::vector LIMIT {limit}"
    for i in range(Q):
        t = time.perf_counter()
        r = conn.execute(sql, (qtext[i],)).fetchall()
        lat.append((time.perf_counter() - t) * 1000)
        ids.append([x[0] for x in r] + [-1] * (limit - len(r)))
    return np.array(ids), np.array(lat)


def metrics(ids10, ids100):
    r1 = np.mean(ids10[:, 0] == gt[:, 0])
    per = np.array([len(set(ids10[i]) & set(gt[i, :10])) / 10 for i in range(Q)])
    disc = 1.0 / np.log2(np.arange(10) + 2)
    ideal = disc.sum()
    ndcg = np.mean([sum(disc[j] for j in range(10) if ids10[i, j] in set(gt[i, :10])) / ideal for i in range(Q)])
    mrr = np.mean([1.0 / (list(ids10[i]).index(gt[i, 0]) + 1) if gt[i, 0] in ids10[i] else 0.0 for i in range(Q)])
    valid = np.where(ids10 >= 0, ids10, 0)
    dret = np.sort(cos_dist(np.arange(Q), valid), axis=1)
    dgt = cos_dist(np.arange(Q), gt[:, :10])
    ratio = np.mean(np.mean((dret + 1e-12) / (dgt + 1e-12), axis=1))
    out = {"recall1": r1, "recall10": per.mean(), "ndcg10": ndcg, "mrr": mrr, "dist_ratio": ratio,
           "r10_p5": np.percentile(per, 5), "r10_p50": np.percentile(per, 50), "frac_below_0.8": np.mean(per < 0.8)}
    if ids100 is not None:
        out["recall100"] = np.mean([len(set(ids100[i]) & set(gt[i, :100])) / 100 for i in range(Q)]) if gt_k >= 100 else float("nan")
    return out


def lat_stats(lat):
    s = np.sort(lat)
    return {"p50_ms": np.percentile(s, 50), "p95_ms": np.percentile(s, 95), "p99_ms": np.percentile(s, 99), "qps_1c": 1000.0 / lat.mean()}


def sweep_point(conn, v, quick):
    conn.execute(f"SET {guc} = '{v}'")
    if not quick:
        run_queries(conn, 10, False)                      # warm-up pass, not measured
    ids10, lat = run_queries(conn, 10, True)
    ids100 = None if quick else run_queries(conn, 100, False)[0]
    m = metrics(ids10, ids100)
    if not quick:
        m.update(lat_stats(lat))
    return m


def write_csv(path, rows, mode="w"):
    if not rows:
        return
    keys = list(rows[0])
    new = not os.path.exists(path) or mode == "w"
    with open(path, mode, newline="") as f:
        w = csv.DictWriter(f, fieldnames=keys)
        if new:
            w.writeheader()
        for r in rows:
            w.writerow({k: (f"{x:.5f}" if isinstance(x, (float, np.floating)) else x) for k, x in r.items()})


conn = connect()
conn.execute(f"SET {guc} = '{values[0]}'")   # vchordrq has no default probes
plan = "\n".join(r[0] for r in conn.execute("EXPLAIN SELECT id FROM vecs ORDER BY embedding <=> %s::vector LIMIT 10", (qtext[0],)).fetchall())
if "idx_vecs" not in plan:
    print("FAIL: the planner does not use idx_vecs for the query:\n" + plan)
    sys.exit(3)
idx_size = conn.execute("SELECT pg_relation_size('idx_vecs')").fetchone()[0]

if a.mode == "quick":
    m = sweep_point(conn, QUICK[a.arm], True)
    row = {"dataset": a.dataset, "arm": NAME, "tag": a.tag, "setting": guc, "value": QUICK[a.arm], "index_bytes": idx_size, **m}
    write_csv(os.path.join(a.outdir, f"arm-{NAME}.quick.csv"), [row], "a")
    print(f"quick {a.arm} {a.tag}: {guc}={QUICK[a.arm]} recall@10={m['recall10']:.4f} recall@1={m['recall1']:.4f}")
    sys.exit(0)

rows = []
for v in values:
    m = sweep_point(conn, v, False)
    rows.append({"dataset": a.dataset, "arm": NAME, "setting": guc, "value": v, "index_bytes": idx_size, **m})
    print(f"{NAME} {guc}={v}: recall@1={m['recall1']:.4f} recall@10={m['recall10']:.4f} ndcg@10={m['ndcg10']:.4f} "
          f"p50={m['p50_ms']:.2f}ms qps={m['qps_1c']:.1f}", flush=True)
    if m["recall10"] >= 0.999 and m["recall1"] >= 0.999:
        break                                           # saturated: more effort adds nothing
write_csv(os.path.join(a.outdir, f"arm-{NAME}.sweep.csv"), rows)
if a.no_conc:
    sys.exit(0)

# concurrency at the equal-recall operating points
points = {}
for target in (0.90, 0.95):
    ok = [r for r in rows if r["recall10"] >= target]
    if ok:
        points[target] = ok[0]["value"]
conc = []
for target, v in sorted(points.items()):
    for clients in [int(x) for x in a.clients.split(",")]:
        lats, hits, stop = [], [], time.time() + a.conc_seconds
        lock = threading.Lock()

        def worker(seed):
            c = connect(); c.execute(f"SET {guc} = '{v}'")
            rng = np.random.default_rng(seed); l, h = [], []
            sql = "SELECT id FROM vecs ORDER BY embedding <=> %s::vector LIMIT 10"
            while time.time() < stop:
                qi = int(rng.integers(Q)); t = time.perf_counter()
                r = c.execute(sql, (qtext[qi],)).fetchall()
                l.append((time.perf_counter() - t) * 1000)
                h.append(len(set(x[0] for x in r) & set(gt[qi, :10])) / 10)
            c.close()
            with lock:
                lats.extend(l); hits.extend(h)
        if a.procs:
            import multiprocessing as mp
            ctx = mp.get_context("fork"); q = ctx.Queue()
            def pworker(seed, stop_at=stop, val=v):
                c = connect(); c.execute(f"SET {guc} = '{val}'")
                rng = np.random.default_rng(seed); l, h = [], []
                sql = "SELECT id FROM vecs ORDER BY embedding <=> %s::vector LIMIT 10"
                while time.time() < stop_at:
                    qi = int(rng.integers(Q)); t = time.perf_counter()
                    r_ = c.execute(sql, (qtext[qi],)).fetchall()
                    l.append((time.perf_counter() - t) * 1000)
                    h.append(len(set(x[0] for x in r_) & set(gt[qi, :10])) / 10)
                c.close(); q.put((l, h))
            ps = [ctx.Process(target=pworker, args=(s_,)) for s_ in range(clients)]
            t0 = time.time(); [p_.start() for p_ in ps]
            for _ in ps:
                l_, h_ = q.get(); lats.extend(l_); hits.extend(h_)
            [p_.join() for p_ in ps]; el = time.time() - t0
        else:
            ts = [threading.Thread(target=worker, args=(s,)) for s in range(clients)]
            t0 = time.time(); [t.start() for t in ts]; [t.join() for t in ts]; el = time.time() - t0
        s = np.sort(np.array(lats))
        row = {"dataset": a.dataset, "arm": NAME, "target_recall": target, "setting": guc, "value": v, "clients": clients,
               "qps": len(lats) / el, "p50_ms": np.percentile(s, 50), "p95_ms": np.percentile(s, 95), "p99_ms": np.percentile(s, 99),
               "recall10": float(np.mean(hits)), "queries": len(lats)}
        conc.append(row)
        print(f"{NAME} target {target} {guc}={v} clients={clients}: qps={row['qps']:.1f} p95={row['p95_ms']:.1f}ms recall@10={row['recall10']:.3f}", flush=True)
write_csv(os.path.join(a.outdir, f"arm-{NAME}.conc.csv"), conc)
if not points:
    print("NOTE: no setting reached recall@10 >= 0.90; no equal-recall comparison for this arm")
