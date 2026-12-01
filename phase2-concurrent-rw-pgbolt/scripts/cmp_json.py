#!/usr/bin/env python3
"""Compare two JSON result sets (lists of row objects): same rows, numbers equal within 1e-9 relative.
usage: cmp_json.py a.json b.json"""
import json
import math
import sys


def load(path):
    text = open(path).read().strip()
    return json.loads(text) if text and text != "null" else []


def sort_key(row):
    return row.get("service_id", row.get("region_id", 0))


a, b = load(sys.argv[1]), load(sys.argv[2])
if len(a) != len(b):
    print(f"row count differs: {len(a)} vs {len(b)}")
    sys.exit(1)
a.sort(key=sort_key)
b.sort(key=sort_key)
for ra, rb in zip(a, b):
    if set(ra) != set(rb):
        print(f"columns differ: {sorted(ra)} vs {sorted(rb)}")
        sys.exit(1)
    for k in ra:
        x, y = ra[k], rb[k]
        if isinstance(x, (int, float)) and isinstance(y, (int, float)):
            if not math.isclose(float(x), float(y), rel_tol=1e-9, abs_tol=1e-9):
                print(f"value differs in {k}: {x} vs {y}")
                sys.exit(1)
        elif x != y:
            print(f"value differs in {k}: {x} vs {y}")
            sys.exit(1)
print("identical")
