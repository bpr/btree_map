"""Benchmarks `BTreeMap`, with the same workloads as `bench/rust/src/main.rs`.

Prints one line per measurement, `<map> <workload> <n> <ns per op>`, taking
the fastest of several repetitions. `bench/compare.py` puts them in a table.

Usage: `mojo run -I . bench/bench_btree.mojo [quick|full|sweep]`.
"""

from std.benchmark import keep
from std.bit import byte_swap
from std.sys import argv
from std.time import perf_counter_ns

from btree_map import BTreeMap, default_node_capacity


# ===-----------------------------------------------------------------------===#
# Workload data (identical to the Rust side)
# ===-----------------------------------------------------------------------===#


struct SplitMix64(Movable):
    var state: UInt64

    def __init__(out self, seed: UInt64):
        self.state = seed

    def next(mut self) -> UInt64:
        self.state += 0x9E3779B97F4A7C15
        var z = self.state
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) * 0x94D049BB133111EB
        return z ^ (z >> 31)


def random_keys(n: Int, seed: UInt64) -> List[Int]:
    """`n` distinct-in-practice random even keys."""
    var rng = SplitMix64(seed)
    var keys = List[Int](capacity=n)
    for _ in range(n):
        keys.append(Int(rng.next() >> 1) & ~1)
    return keys^


def permutation(n: Int, seed: UInt64) -> List[Int]:
    var rng = SplitMix64(seed)
    var p = List[Int](capacity=n)
    for i in range(n):
        p.append(i)
    for i in range(n - 1, 0, -1):
        var j = Int(rng.next() % UInt64(i + 1))
        p.swap_elements(i, j)
    return p^


def reps_for(n: Int) -> Int:
    return max(3, min(50, 2_000_000 // n))


def report(map_name: String, workload: String, n: Int, best_ns: Int, ops: Int):
    print(map_name, workload, n, Float64(best_ns) / Float64(ops))


# ===-----------------------------------------------------------------------===#
# Int workloads
# ===-----------------------------------------------------------------------===#


def bench_int[node_capacity: Int](name: String, n: Int):
    comptime Map = BTreeMap[Int, Int, node_capacity]
    var keys = random_keys(n, 42)
    var order = permutation(n, 7)
    var reps = reps_for(n)

    var best = Int.max
    for _ in range(reps):
        var t0 = perf_counter_ns()
        var m = Map()
        for i in range(n):
            m[keys[i]] = i
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(m)
    report(name, "insert_random", n, best, n)

    best = Int.max
    for _ in range(reps):
        var t0 = perf_counter_ns()
        var m = Map()
        for i in range(n):
            m[i] = i
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(m)
    report(name, "insert_seq", n, best, n)

    var m = Map()
    for i in range(n):
        m[keys[i]] = i

    best = Int.max
    for _ in range(reps):
        var sum = 0
        var t0 = perf_counter_ns()
        for i in range(n):
            if case .some(p) = m.get_ptr(keys[order[i]]):
                sum += p[]
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(sum)
    report(name, "get_hit", n, best, n)

    best = Int.max
    for _ in range(reps):
        var found = 0
        var t0 = perf_counter_ns()
        for i in range(n):
            if keys[order[i]] + 1 in m:
                found += 1
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(found)
    report(name, "get_miss", n, best, n)

    best = Int.max
    for _ in range(reps):
        var sum = 0
        var t0 = perf_counter_ns()
        for item in m.items():
            sum += item.value()
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(sum)
    report(name, "iter", n, best, n)

    # 1000 range queries starting at random keys, reading up to 100 pairs.
    best = Int.max
    for _ in range(reps):
        var sum = 0
        var t0 = perf_counter_ns()
        for q in range(1000):
            var count = 0
            for item in m.range_from(keys[order[q % n]]):
                sum += item.value()
                count += 1
                if count == 100:
                    break
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(sum)
    report(name, "range100", n, best, 1000)

    best = Int.max
    for _ in range(reps):
        var c = m.copy()
        var t0 = perf_counter_ns()
        for i in range(n):
            _ = c.remove(keys[order[i]])
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(c)
    report(name, "remove_random", n, best, n)

    best = Int.max
    for _ in range(reps):
        var c = m.copy()
        var t0 = perf_counter_ns()
        while c:
            _ = c.pop_first()
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(c)
    report(name, "pop_first", n, best, n)

    best = Int.max
    for _ in range(reps):
        var t0 = perf_counter_ns()
        var c = m.copy()
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(c)
    report(name, "clone", n, best, n)


# ===-----------------------------------------------------------------------===#
# String workloads
# ===-----------------------------------------------------------------------===#


struct FastStr(Comparable, Copyable, Movable):
    """A `String` key compared 8 bytes at a time.

    `String.__lt__` (via `unsafe_memcmp`) compares strings shorter than a
    SIMD vector one byte at a time, which makes it about twice as slow as
    Rust's `str` comparison. This shows how much of the gap with Rust on
    string keys comes from that, rather than from the tree.
    """

    var s: String

    def __init__(out self, var s: String):
        self.s = s^

    def __eq__(self, rhs: Self) -> Bool:
        return self.s == rhs.s

    @inline(.always)
    def __lt__(self, rhs: Self) -> Bool:
        var la = self.s.byte_length()
        var lb = rhs.s.byte_length()
        var n = min(la, lb)
        var pa = self.s.unsafe_ptr()
        var pb = rhs.s.unsafe_ptr()
        var i = 0
        while i + 8 <= n:
            var x = byte_swap(
                pa.unsafe_offset(i)
                .unsafe_bitcast[UInt64]()
                .unsafe_load[alignment=1]()
            )
            var y = byte_swap(
                pb.unsafe_offset(i)
                .unsafe_bitcast[UInt64]()
                .unsafe_load[alignment=1]()
            )
            if x != y:
                return x < y
            i += 8
        while i < n:
            var x = pa[unsafe_offset=i]
            var y = pb[unsafe_offset=i]
            if x != y:
                return x < y
            i += 1
        return la < lb


def bench_faststr[node_capacity: Int](name: String, n: Int):
    comptime Map = BTreeMap[FastStr, Int, node_capacity]
    var ints = random_keys(n, 43)
    var keys = List[FastStr](capacity=n)
    for k in ints:
        keys.append(FastStr(String("key-", k)))
    var order = permutation(n, 8)
    var reps = reps_for(n)

    var best = Int.max
    for _ in range(reps):
        var copies = keys.copy()
        var t0 = perf_counter_ns()
        var m = Map()
        var i = 0
        for k in copies^:
            m[k^] = i
            i += 1
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(m)
    report(name, "str_insert", n, best, n)

    var m = Map()
    for i in range(n):
        m[keys[i].copy()] = i
    best = Int.max
    for _ in range(reps):
        var sum = 0
        var t0 = perf_counter_ns()
        for i in range(n):
            if case .some(p) = m.get_ptr(keys[order[i]]):
                sum += p[]
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(sum)
    report(name, "str_get_hit", n, best, n)


def bench_string[node_capacity: Int](name: String, n: Int):
    comptime Map = BTreeMap[String, Int, node_capacity]
    var ints = random_keys(n, 43)
    var keys = List[String](capacity=n)
    for k in ints:
        keys.append(String("key-", k))
    var order = permutation(n, 8)
    var reps = reps_for(n)

    var best = Int.max
    for _ in range(reps):
        var copies = keys.copy()
        var t0 = perf_counter_ns()
        var m = Map()
        var i = 0
        for k in copies^:
            m[k^] = i
            i += 1
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(m)
    report(name, "str_insert", n, best, n)

    var m = Map()
    for i in range(n):
        m[keys[i].copy()] = i
    best = Int.max
    for _ in range(reps):
        var sum = 0
        var t0 = perf_counter_ns()
        for i in range(n):
            if case .some(p) = m.get_ptr(keys[order[i]]):
                sum += p[]
        var t1 = perf_counter_ns()
        best = min(best, t1 - t0)
        keep(sum)
    report(name, "str_get_hit", n, best, n)


def main() raises:
    var mode = String(argv()[1]) if len(argv()) > 1 else "full"
    var sizes: List[Int]
    if mode == "quick":
        sizes = [1_000, 100_000]
    else:
        sizes = [100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000]
    if mode == "sweep":
        sizes = [1_000, 100_000, 1_000_000]
        for n in sizes:
            bench_int[7]("mojo_c7", n)
            bench_int[11]("mojo_c11", n)
            bench_int[15]("mojo_c15", n)
            bench_int[23]("mojo_c23", n)
            bench_int[31]("mojo_c31", n)
            bench_int[63]("mojo_c63", n)
            bench_string[11]("mojo_c11", n)
            bench_string[23]("mojo_c23", n)
        return
    comptime int_cap = default_node_capacity[Int, Int]()
    comptime str_cap = default_node_capacity[String, Int]()
    for n in sizes:
        bench_int[int_cap]("mojo", n)
        bench_int[11]("mojo_c11", n)
        if n <= 1_000_000:
            bench_string[str_cap]("mojo", n)
            bench_faststr[str_cap]("mojo_faststr", n)
