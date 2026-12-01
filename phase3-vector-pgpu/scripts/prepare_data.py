#!/usr/bin/env python3
"""Bring a dataset into one raw layout and prove its shipped ground truth is right.

usage: prepare_data.py cohere1m|deep10m
Layout written to data/<name>/: train.f32 (N x D), test.f32 (1000 x D), gt.i32 (1000 x K, 0-based ids, best first), meta.json.
cohere1m: raw files from Hugging Face (cosine ground truth, top-1000, vectors L2-normalised).
deep10m : ann-benchmarks deep-image-96-angular.hdf5 (cosine ground truth, top-100); the first 1000 test queries are used.
Validation: for 25 queries the exact top-10 is recomputed by brute force (cosine) and compared with the shipped ground truth.
"""
import hashlib
import json
import os
import sys

import numpy as np

NAME = sys.argv[1]
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "data", NAME)
Q = 1000


def sha(path, limit=None):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(1 << 24)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def p(n):
    return os.path.join(ROOT, n)


if NAME == "cohere1m":
    dim = 768
    for old, new in (("cohere_train.f32", "train.f32"), ("cohere_test.f32", "test.f32"), ("cohere_groundtruth.i32", "gt.i32")):
        if os.path.exists(p(old)) and not os.path.exists(p(new)):
            os.rename(p(old), p(new))
    gt_k = 1000
    source = "huggingface.co/datasets/YoKONCy/Cohere-1M-wikipedia-768d (Apache-2.0)"
elif NAME == "deep10m":
    import h5py
    dim = 96
    if not os.path.exists(p("train.f32")):
        with h5py.File(p("deep-image-96-angular.hdf5"), "r") as h:
            tr, te, nb = h["train"], h["test"], h["neighbors"]
            print("hdf5:", tr.shape, te.shape, nb.shape, h.attrs.get("distance"))
            with open(p("train.f32"), "wb") as out:
                for i in range(0, tr.shape[0], 500000):
                    out.write(np.ascontiguousarray(tr[i:i + 500000], dtype=np.float32).tobytes())
            np.ascontiguousarray(te[:Q], dtype=np.float32).tofile(p("test.f32"))
            np.ascontiguousarray(nb[:Q], dtype=np.int32).tofile(p("gt.i32"))
    gt_k = 100
    source = "ann-benchmarks.com deep-image-96-angular.hdf5"
else:
    sys.exit("dataset must be cohere1m or deep10m")

train = np.memmap(p("train.f32"), dtype=np.float32, mode="r").reshape(-1, dim)
test = np.fromfile(p("test.f32"), dtype=np.float32).reshape(-1, dim)
gt = np.fromfile(p("gt.i32"), dtype=np.int32).reshape(Q, gt_k)
n = train.shape[0]
assert test.shape[0] == Q, test.shape
assert gt.min() >= 0 and gt.max() < n, "ground-truth ids are not 0-based indices into train"

norms = np.linalg.norm(np.asarray(train[:50000]), axis=1)
print(f"{NAME}: {n} x {dim}, queries {Q}, gt top-{gt_k}; norm of first 50k train vectors: min {norms.min():.4f} max {norms.max():.4f}")

# exact cosine top-10 by brute force for 25 queries, compared with the shipped ground truth
sel = np.linspace(0, Q - 1, 25, dtype=int)
qn = test[sel] / np.linalg.norm(test[sel], axis=1, keepdims=True)
best = np.full((25, 10), -2.0, dtype=np.float32)
bid = np.zeros((25, 10), dtype=np.int64)
for s in range(0, n, 200000):
    blk = np.asarray(train[s:s + 200000])
    blk = blk / np.linalg.norm(blk, axis=1, keepdims=True)
    sim = qn @ blk.T
    k = min(10, sim.shape[1])
    idx = np.argpartition(-sim, k - 1, axis=1)[:, :k]
    cs = np.take_along_axis(sim, idx, 1)
    allv = np.concatenate([best, cs], 1)
    alli = np.concatenate([bid, idx + s], 1)
    o = np.argsort(-allv, axis=1)[:, :10]
    best, bid = np.take_along_axis(allv, o, 1), np.take_along_axis(alli, o, 1)
match = [len(set(bid[i]) & set(gt[sel[i], :10])) / 10 for i in range(25)]
print(f"shipped ground truth vs brute-force cosine top-10 on 25 queries: mean overlap {np.mean(match):.4f}, min {np.min(match):.2f}")
ok = np.mean(match) >= 0.99
meta = {"name": NAME, "rows": int(n), "dim": dim, "queries": Q, "gt_k": gt_k, "metric": "cosine", "source": source,
        "norm_min": float(norms.min()), "norm_max": float(norms.max()), "gt_check_mean_overlap": float(np.mean(match)),
        "sha256_train": sha(p("train.f32")), "sha256_test": sha(p("test.f32")), "sha256_gt": sha(p("gt.i32"))}
json.dump(meta, open(p("meta.json"), "w"), indent=1)
print("meta.json written; sha256(train) =", meta["sha256_train"][:16])
sys.exit(0 if ok else 1)
