# BTreeMap for Mojo

An ordered map based on a B-tree, written for
[modular/modular#7993](https://github.com/modular/modular/issues/7993). It is
the counterpart of Rust's `BTreeMap`, Java's `TreeMap` and C++'s `std::map`,
and it follows Rust's design. It targets Mojo 1.4 nightly
(`1.4.0.dev2026121205`).

```mojo
from btree_map import BTreeMap

def main() raises:
    var m: BTreeMap[String, Int] = {"pear": 3, "apple": 1, "fig": 2}
    m["kiwi"] = 4
    for k in m:                          # apple fig kiwi pear
        print(k)
    for item in m.range("b", "l"):       # fig 2, kiwi 4
        print(item.key(), item.value())
    for item in reversed(m.range_to("g")):  # keys below "g", largest first
        item.value() += 10               # values are mutable through items
    print(m)                             # {apple: 11, fig: 12, kiwi: 4, pear: 3}
```

## API

`BTreeMap[K: Comparable & Movable & Deinitable, V: Movable, node_capacity: Int = default_node_capacity[K, V]()]`

| Group | Methods |
|---|---|
| Life cycle | `BTreeMap()`, dict literals, `copy()` (when K and V are `Copyable`), `deinit_with(f)` for values that aren't `Deinitable` |
| Lookup | `m[k]` (raises `BTreeMapKeyError[K]`), `k in m`, `get(k)`, `get(k, default)`, `get_ptr(k)`, `first()`, `last()` |
| Insertion | `m[k] = v`, `insert(k, v) -> Optional[V]` (the old value), `setdefault(k, v) -> ref V`, `update(other)` |
| Removal | `remove(k) -> Optional[V]`, `pop(k)`, `pop(k, default)`, `pop_first()`, `pop_last()`, `clear()` |
| Iteration | `for k in m`, `keys()`, `values()`, `items()`; each is double-ended and works with `reversed()` |
| Ranges | `range(lo, hi, start_inclusive=, end_inclusive=)`, `range_from(lo)` (like `lower_bound`), `range_to(hi)` |
| Traits | `Sized`, `Boolable`, `Equatable`, `Writable` (`{k: v, ...}`, and `BTreeMap({...})` as repr), `Copyable` |

Each trait applies only when K and V support it: for example, `BTreeMap` is
`Copyable` only when both are, and `Deinitable` only when V is.
`items()` yields `BTreeMapItem` views, with `key()` (always read-only) and
`value()` (mutable when the map is). `keys()` and `for k in m` need
`Copyable` keys, and `values()` needs `Copyable` values. `Dict` has the same
limit, because a stdlib iterator can't yet return references to
non-`Copyable` elements (MSTDL-2390). `items()` works for any K and V.

### Node capacity

[owenhilyard asked](https://github.com/modular/modular/issues/7993) for a
configurable number of items per node. It is the compile-time parameter
`node_capacity`, which can be anything from 3 to 65535. The default,
`default_node_capacity[K, V]()`, sizes a node to about 384 bytes of keys and
values, with at least 11 keys (Rust's fixed capacity) and at most 31:

| K, V | Default capacity |
|---|---|
| `Int`, `Int` | 24 |
| `String`, `Int` | 12 |
| `String`, `String` | 11 |
| `Int`, `NoneType` (a set) | 31 |

The capacity sweep below explains the choice.

To size nodes to a cache line, a page or a disk block, use
`node_capacity_for_bytes[K, V, bytes]()`. It returns the largest capacity
whose nodes take at most `bytes` bytes, padding included:

```mojo
from btree_map import BTreeMap, node_capacity_for_bytes

comptime node_capacity = node_capacity_for_bytes[Int, Int, 4096]()  # 169
var m = BTreeMap[Int, Int, node_capacity]()
```

The bound applies to internal nodes, which are the larger kind: a leaf holds a
parent pointer, two 16-bit counts and the keys and values, and an internal node
adds `node_capacity + 1` child pointers. With `Int` keys and values, 169 keys
make an internal node of 4080 bytes, and 170 would make it 4104. The helper
doesn't count the allocator's own overhead. Nodes come from the default
allocator, so they aren't aligned to pages. If `bytes` can't hold a node of 3
keys, the smallest capacity, compilation fails.

A capacity chosen at run time isn't supported. It would need nodes whose
arrays are sized at run time, which means computing every offset at run
time. That would slow down the common case unless it were a separate type.

## Design

The map follows Rust's `alloc::collections::btree`, in two layers:

- **`btree_map/_node.mojo`** is the unsafe layer, like Rust's `node.rs`.
  - A leaf node is one allocation that holds a parent pointer, its index in
    the parent, a length, and inline arrays
    `keys: Array[K, node_capacity]` and `vals: Array[V, node_capacity]` of
    which the first `len` slots are initialized.
  - An internal node is a leaf node followed by
    `edges: Array[ptr, node_capacity + 1]`, so a pointer to either is a
    pointer to a leaf node.
  - Nodes don't store their height. The map stores the root's height, and
    each walk down the tree counts it down.
  - Parent links make iteration stackless: an iterator is just two leaf edges
    (front and back).
- **`btree_map/btree_map.mojo`** is the public, safe API. It handles
  insertion (split upward, with Rust's `splitpoint`), removal (swap with the
  predecessor, then steal from or merge with a sibling up the tree), ranges
  and iterators. It is safe in the sense below: no use of the public API can
  read freed or uninitialized memory.

### Why the nodes are unsafe

The issue's Discord thread warned that "origins interacted pretty poorly with
recursive data structures". I tried safe Mojo first. The `experiments/`
folder records what works and what doesn't:

- **These work:** recursive types through `List[Node]` or `OwnedPointer[Node]`,
  and recursive functions that take a node by `ref` or `mut`
  (`experiments/recursion_works.mojo`).
- **This doesn't compile: returning a reference found by recursion.**
  Its origin is an interior origin as deep as the recursion, and the return
  type can't name it (`experiments/return_ref_recursive.mojo`). So `get` can
  only return a copy, and `m[k] += 1` can't be written.
- **This doesn't compile: walking a pointer down the tree in a loop.**
  Each step yields a pointer with a new origin type, and it can't be
  converted back to the root's origin (`experiments/walk_down_loop.mojo`).
  So there can be no iterator, because an iterator is a pointer into the
  middle of the tree.
- **Indirect origins**, the feature the thread hoped for, aren't
  implemented. The stdlib only has FIXME comments about them, in
  `ArcPointer` and `Span`.

`experiments/safe_btree.mojo` is a complete safe B-tree, with insertion,
lookup and a callback `for_each` but no references or iterators. It is 1.5 to
2.7 times slower than `BTreeMap` with the same capacity:

| Workload | n | Safe (ns/op) | BTreeMap (ns/op) | Ratio |
|---|---|---|---|---|
| insert_random | 1k | 26.0 | 14.4 | 1.81 |
| insert_random | 1M | 138.7 | 87.9 | 1.58 |
| get_hit | 1k | 23.3 | 8.6 | 2.71 |
| get_hit | 1M | 148.8 | 90.6 | 1.64 |

`BTreeMap` therefore does what Rust does: raw pointers inside the node layer,
and a safe API on top whose origins tie every reference and iterator to the
map.

### Safety guarantees, checked by the compiler

Every reference, pointer, item view and iterator that the map returns has
the origin `origin_of(map)._get_owned_interior["nodes"]`. Any `mut` use of
the map, such as inserting, removing, clearing, moving or destroying it,
invalidates them. Each program in `tests/compile_fail/` has to be rejected
by the compiler, and `pixi run test-compile-fail` checks that it is:

| File | Rejected use |
|---|---|
| `ref_after_insert` | Using `ref v = m[k]` after `m[k2] = ...` |
| `ptr_after_remove` | Using `get_ptr(k)` after `remove(k)` |
| `item_after_clear` | Using a `first()` view after `clear()` |
| `iter_after_insert` | Advancing an iterator after an insertion |
| `mutate_while_iterating` | Inserting inside `for k in m` |
| `mutate_while_iterating_items` | Inserting inside `for item in m.items()` |
| `iter_outlives_map` | Using an iterator after the map is moved away |
| `assign_key` | Assigning through `item.key()` |

Within the unsafe layer, the tests check the tree's invariants with
`_validate()`. These include node sizes, key order, subtree bounds, parent
links and the count. Every node operation also states its preconditions
(indices in range, room in the node, counts that fit) with `debug_assert`,
which the unit and sanitizer tests enable with `-D ASSERT=all`; each
`unsafe_` call carries a `# SAFETY:` comment naming the invariant it relies
on.

- **Unit tests** (`tests/test_btree_map.mojo`) cover the API. They also run
  fixed-seed random operations against a `Dict` model at capacities 3, 4,
  5, 11, 12, 24 and 64, and count live values to catch leaks and double
  frees, including values that are `not Deinitable`.
- **Property tests** (`tests/test_btree_map_prop.mojo`) use
  [proptest](../proptest), a Hypothesis-style library with shrinking. The
  main property is model-based. proptest generates programs of up to 400
  operations, runs each on a `BTreeMap` and on a `Dict` model, compares
  every result, and validates the tree after every step. The operations are
  insert, bulk insert, remove, bulk remove, `pop`, `get`/`m[k]`,
  `setdefault(...) +=`, `pop_first`/`pop_last`, all four kinds of range,
  full iteration, and copy-then-clear. The programs run at capacities 3, 4,
  5, 6 and 11, where most steps run on trees of height 2 to 4. Other
  properties check sorted iteration, interleaved double-ended iteration,
  `String` keys, independent copies, and that every key and value is
  destroyed exactly once.
- **Sanitizer and leak checks:** both suites pass under AddressSanitizer.
  `tests/leak_check.mojo` churns maps and checks that the resident set size
  stays flat.
- **Docstrings** pass the stdlib's validator (`mojo doc
  --diagnose-missing-doc-strings -Werror`), and `tests/check_doc_examples.py`
  runs every docstring example and checks its output against the
  `# expected` comments.

To check that the property tests catch bugs, I planted three in copies of
the package. Each was found and shrunk to a short program:

| Planted bug | Shrunk counterexample (capacity 3) |
|---|---|
| Removing from an internal node swaps the key with its predecessor, but not the value | `[insert_many(start=0, count=4, stride=1), remove(2)]`: `remove` returns 1, not 2 |
| `range()` treats the end bound's inclusiveness backwards | `[insert_many(start=0, count=2, stride=1), range(0, 1, start_inclusive=False, end_inclusive=False)]` returns `[1]` |
| `steal_left` fixes the parent links of only the edges it moves | `[insert_many(start=0, count=15, stride=4), insert_many(start=0, count=69, stride=16), remove_many(start=792, count=6, stride=44)]`: "bad parent link" |

The third bug corrupts memory before the next check and crashes the
process. Run with `PROPTEST_FORK=1` so that proptest runs each test case in
a child process and shrinks crashes too.

### A compiler crash, worked around

A parametric struct that is `not Deinitable, not Movable` and holds an
`Optional[Pointer[Self, MutUntrackedOrigin]]` crashes the compiler when it is
used from another module. The crash is a segfault with no diagnostic. The
node's parent link is exactly that kind of field, so it is stored as an
`Optional[Pointer[NoneType, ...]]` and cast by accessor functions instead.
`bugs/recursive_optional_pointer_crash/` has a minimal reproduction, ready
to file.

## Performance compared with Rust

`pixi run bench` builds both benchmarks, runs them and prints this table.
Rust is `std::collections::BTreeMap` (1.x, `-C target-cpu=native`, LTO). The
machine is an AMD Ryzen 7 9800X3D. Keys are random even `Int`s, so a lookup
for key+1 misses, and values are `Int`s. Each figure is the best of several
runs, in ns per operation, and a ratio below 1 means Mojo is faster.
`mojo` uses the default capacity (24 for `Int`/`Int`, 12 for `String`/`Int`).
`mojo_c11` uses Rust's capacity, 11.

| Workload | n | Rust | Mojo | Mojo c11 | Mojo / Rust |
|---|---|---|---|---|---|
| insert_random | 1k | 10.99 | 11.83 | 10.02 | 1.08 |
| insert_random | 100k | 64.79 | 53.86 | 60.64 | 0.83 |
| insert_random | 10M | 184.81 | 145.28 | 160.78 | 0.79 |
| insert_seq | 1k | 14.21 | 20.30 | 12.45 | 1.43 |
| insert_seq | 100k | 32.75 | 42.71 | 32.66 | 1.30 |
| insert_seq | 10M | 41.72 | 47.73 | 37.27 | 1.14 |
| get_hit | 1k | 6.04 | 4.89 | 3.71 | 0.81 |
| get_hit | 100k | 67.62 | 49.00 | 58.99 | 0.72 |
| get_hit | 10M | 276.18 | 190.05 | 207.70 | 0.69 |
| get_miss | 100k | 70.11 | 49.89 | 58.60 | 0.71 |
| iter | 1k | 0.37 | 0.45 | 0.44 | 1.22 |
| iter | 100k | 1.98 | 0.97 | 1.92 | 0.49 |
| iter | 10M | 12.90 | 5.35 | 12.08 | 0.41 |
| range100 | 1k | 51.01 | 60.04 | 56.31 | 1.18 |
| range100 | 100k | 222.04 | 124.52 | 218.33 | 0.56 |
| range100 | 10M | 537.20 | 298.61 | 500.71 | 0.56 |
| remove_random | 1k | 13.83 | 10.85 | 17.18 | 0.78 |
| remove_random | 100k | 82.86 | 64.16 | 73.47 | 0.77 |
| remove_random | 10M | 267.58 | 228.21 | 241.67 | 0.85 |
| pop_first | 100k | 12.03 | 9.31 | 10.58 | 0.77 |
| clone | 100k | 2.90 | 1.32 | 3.14 | 0.46 |
| clone | 10M | 10.58 | 6.15 | 12.02 | 0.58 |

`range100` is the time for one `range_from` query that reads 100 pairs. The
full table, with sizes from 100 to 10M, is printed by `pixi run bench`.

Results:

- **Lookups, random insertions and removals:** Mojo is 15-30% faster at
  100k elements and above. Even at Rust's capacity, 11, it is about 10%
  faster.
- **Iteration, ranges and cloning:** about twice as fast at large sizes,
  because the default capacity of 24 makes nodes bigger.
- **Sequential insertion:** 15-40% slower, mostly because of the larger
  nodes. At capacity 11 it matches Rust. Rust also has a special bulk-build
  path for sorted input, `from_iter` → `bulk_push`, that this map lacks.
- **Small maps (around 1k elements):** within about 20% of Rust either way.

### String keys

| Workload | n | Rust | Mojo | Mojo `FastStr` | Mojo / Rust |
|---|---|---|---|---|---|
| str_insert | 1k | 27.41 | 61.34 | 32.19 | 2.24 |
| str_insert | 1M | 219.56 | 194.94 | 134.54 | 0.89 |
| str_get_hit | 1k | 25.64 | 56.77 | 34.88 | 2.21 |
| str_get_hit | 100k | 151.56 | 130.37 | 98.68 | 0.86 |
| str_get_hit | 1M | 405.00 | 220.53 | 177.04 | 0.54 |

On small maps of `String` keys Mojo is about twice as slow. The cause is
not the tree but `String.__lt__`, which takes about 2.6 ns per comparison
against Rust's 1.4 ns. The stdlib `memcmp` compares strings shorter than a
SIMD vector byte by byte. `FastStr` in `bench/bench_btree.mojo` is a
`String` wrapper that compares 8 bytes at a time, and it brings small maps
close to Rust. Fixing `String` comparison in the stdlib would close the gap
for every sorted container.

### Choosing the default capacity

`./build/bench_btree sweep` measures capacities 7 to 63. Some results for
`Int` keys (ns/op):

| Workload, n | c7 | c11 | c15 | c23 | c31 | c63 |
|---|---|---|---|---|---|---|
| get_hit, 1M | 104 | 104 | 94 | 96 | 93 | 93 |
| insert_random, 1M | 108 | 91 | 86 | 76 | 75 | 72 |
| remove_random, 1M | 136 | 124 | 107 | 101 | 106 | 111 |
| range100, 1M | 523 | 368 | 291 | 224 | 194 | 159 |
| get_hit, 1k | 4.0 | 5.4 | 4.0 | 7.3 | 5.6 | 7.6 |

Large maps favor capacities from 23 to 31, while small maps barely care. For
`String` keys, capacities 11 and 23 are equal at large sizes and 11 is
better at small sizes. Hence the rule of about 384 bytes per node, clamped
to between 11 and 31.

In-node search is a linear scan, as in Rust. I also measured a branchless
count of smaller keys and a binary search. The branchless count is up to 30%
slower than the scan on large maps, because it can't stop early. Binary
search is 30-50% slower for `Int` keys, because each load depends on the
last, and 1.6-1.9× slower for `String` keys.

## Layout and tasks

```text
btree_map/        the package: __init__.mojo, btree_map.mojo (API), _node.mojo (unsafe nodes)
tests/            test_btree_map.mojo, test_btree_map_prop.mojo, leak_check.mojo,
                  check_doc_examples.py, compile_fail/
bench/            bench_btree.mojo, compare.py, rust/ (the Rust benchmark)
experiments/      safe-Mojo attempts (see "Why the nodes are unsafe")
bugs/             a reproduction of the compiler crash
```

| Task | What it does |
|---|---|
| `pixi run test` | Runs the unit tests with `-D ASSERT=all` |
| `pixi run test-asan` | Runs the unit tests under AddressSanitizer |
| `pixi run test-compile-fail` | Checks that every misuse in `tests/compile_fail` is rejected |
| `pixi run test-prop` | Runs the property tests (needs proptest in `../proptest`) |
| `pixi run leak-check` | Checks that memory use stays flat |
| `pixi run doc-check` | Validates the docstrings with `mojo doc` |
| `pixi run test-docs` | Runs every docstring example and checks its output |
| `pixi run test-all` | Runs all seven of the above |
| `pixi run bench` | Runs the Mojo and Rust benchmarks and prints a comparison (needs `cargo`) |
| `pixi run format` | Runs `mojo format` on all the Mojo code |

proptest settings come from the environment: `PROPTEST_MAX_EXAMPLES=2000`
searches harder, `PROPTEST_SEED` makes a run reproducible, and
`PROPTEST_FORK=1` shrinks crashes. Failing examples are saved in
`.proptest/` and replayed first on the next run.

To use the package elsewhere, put this folder on the import path:
`mojo run -I path/to/btree_map main.mojo`.

## Not done yet

- A bulk build from sorted input, like Rust's `bulk_push`, and a merging
  `append(other)`.
- An entry API (`entry(k).or_insert(v)`), split and merge of whole maps, and
  `retain`. `setdefault` and `get_ptr` cover the most common uses of an entry
  API.
- Iterators that return references to non-`Copyable` keys or values; this
  waits on MSTDL-2390.
- `BTreeSet`. For now, use `BTreeMap[K, NoneType]`.
