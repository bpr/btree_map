"""Checks that `BTreeMap` frees its nodes.

It builds and destroys maps in a loop and fails if the resident set keeps
growing. (`mojo build --sanitize address` has no LeakSanitizer here.)
"""

from std.random import random_ui64, seed

from btree_map import BTreeMap


def rss_kib() raises -> Int:
    var status = open("/proc/self/status", "r").read()
    for line in status.splitlines():
        if line.startswith("VmRSS:"):
            return Int(
                line.removeprefix("VmRSS:").strip().removesuffix("kB").strip()
            )
    raise Error("no VmRSS")


def churn(n: Int) raises:
    var m = BTreeMap[Int, String, 5]()
    for i in range(n):
        m[Int(random_ui64(0, UInt64(n)))] = String(i)
    for _ in range(n // 2):
        _ = m.remove(Int(random_ui64(0, UInt64(n))))
    var c = m.copy()
    while c:
        _ = c.pop_first()
    for _ in range(n // 4):
        _ = m.pop_last()
    m.clear()
    for i in range(n // 4):
        m[i] = String(i)
    # `m` is destroyed here with pairs in it.


def main() raises:
    seed(3)
    churn(100_000)
    var base = rss_kib()
    for _ in range(30):
        churn(100_000)
    var grown = rss_kib() - base
    print("RSS growth over 30 rounds:", grown, "KiB")
    if grown > 4096:
        raise Error("memory grew by ", grown, " KiB: leak?")
