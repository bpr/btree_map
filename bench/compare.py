"""Tabulates the output of the Mojo and Rust benchmarks.

Usage: python3 bench/compare.py build/mojo.txt build/rust.txt
"""

import collections
import sys

rows = collections.defaultdict(dict)
maps = []
for path in sys.argv[1:]:
    for line in open(path):
        name, workload, n, ns = line.split()
        rows[(workload, int(n))][name] = float(ns)
        if name not in maps:
            maps.append(name)

order = [
    "insert_random", "insert_seq", "get_hit", "get_miss", "iter", "range100",
    "remove_random", "pop_first", "clone", "str_insert", "str_get_hit",
]
print("ns per operation (range100: per query of 100 pairs); ratio = mojo / rust\n")
header = "| workload | n | " + " | ".join(maps) + " | ratio |"
print(header)
print("|" + "---|" * (len(maps) + 3))
for workload in order:
    for (w, n), r in sorted(rows.items(), key=lambda x: x[0][1]):
        if w != workload:
            continue
        cells = " | ".join(f"{r[m]:.2f}" if m in r else "" for m in maps)
        ratio = f"{r['mojo'] / r['rust']:.2f}" if "mojo" in r and "rust" in r else ""
        print(f"| {w} | {n:,} | {cells} | {ratio} |")
