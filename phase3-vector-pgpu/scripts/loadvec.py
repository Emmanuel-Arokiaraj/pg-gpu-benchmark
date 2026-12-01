#!/usr/bin/env python3
"""Load a prepared dataset into one instance with binary COPY and print a data fingerprint.
usage: loadvec.py <dataset> <port>     (password from $PGPASSWORD; host 127.0.0.1)
Table: vecs(id bigint primary key, embedding vector(dim)); id = 0-based row index in train.f32 (= ground-truth ids)."""
import json
import os
import struct
import sys
import time

import numpy as np
import psycopg

NAME, PORT = sys.argv[1], int(sys.argv[2])
D = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "data", NAME)
meta = json.load(open(os.path.join(D, "meta.json")))
n, dim = meta["rows"], meta["dim"]
n = min(n, int(os.environ.get("ROWS_LIMIT", n)))   # the gate loads a small subset
train = np.memmap(os.path.join(D, "train.f32"), dtype=np.float32, mode="r", shape=(n, dim))

row = np.dtype([("nf", ">i2"), ("l1", ">i4"), ("id", ">i8"), ("l2", ">i4"), ("d", ">i2"), ("u", ">i2"), ("v", ">f4", (dim,))])
conn = psycopg.connect(host="127.0.0.1", port=PORT, user="postgres", password=os.environ["PGPASSWORD"], dbname="postgres", autocommit=True)
conn.execute("DROP DATABASE IF EXISTS bench")
conn.execute("CREATE DATABASE bench")
conn.close()
conn = psycopg.connect(host="127.0.0.1", port=PORT, user="postgres", password=os.environ["PGPASSWORD"], dbname="bench", autocommit=True)
conn.execute("CREATE EXTENSION vector")
conn.execute("CREATE EXTENSION vchord CASCADE")
conn.execute("CREATE EXTENSION IF NOT EXISTS pgpu")   # same image on both instances; only arm D calls it
conn.execute(f"CREATE TABLE vecs (id bigint NOT NULL, embedding vector({dim}) NOT NULL)")
t0 = time.time()
BATCH = 50000
with conn.cursor() as cur, cur.copy("COPY vecs (id, embedding) FROM STDIN (FORMAT binary)") as cp:
    cp.write(b"PGCOPY\n\xff\r\n\x00" + struct.pack(">ii", 0, 0))
    for s in range(0, n, BATCH):
        blk = np.asarray(train[s:s + BATCH])
        buf = np.empty(blk.shape[0], dtype=row)
        buf["nf"], buf["l1"], buf["l2"], buf["d"], buf["u"] = 2, 8, 4 + 4 * dim, dim, 0
        buf["id"] = np.arange(s, s + blk.shape[0])
        buf["v"] = blk
        cp.write(buf.tobytes())
        if (s // BATCH) % 20 == 0:
            print(f"  {s + blk.shape[0]}/{n} rows, {time.time() - t0:.0f}s", flush=True)
    cp.write(struct.pack(">h", -1))
print(f"copy done in {time.time() - t0:.0f}s")
conn.execute("ALTER TABLE vecs ADD PRIMARY KEY (id)")
conn.execute("VACUUM (FREEZE, ANALYZE) vecs")
conn.execute("CHECKPOINT")
fp = conn.execute("SELECT count(*), round(sum(vector_norm(embedding))::numeric, 2), "
                  "md5(string_agg(embedding::text, '' ORDER BY id)) FROM vecs WHERE id % 1000 = 0").fetchone()
size = conn.execute("SELECT pg_size_pretty(pg_total_relation_size('vecs'))").fetchone()[0]
print(f"rows={n} dim={dim} table_size={size} fingerprint(count,sum_norm,md5_of_every_1000th)={fp[0]},{fp[1]},{fp[2]}")
print(f"total load seconds: {time.time() - t0:.0f}")
