"""A B-tree written only in safe Mojo, to measure what safety costs.

Nodes own their keys, values and children in `List`s, so the tree is a
plain recursive value: `List[_SafeNode]` inside `_SafeNode` compiles, and so
do recursive functions that take a node by `ref` or `mut`. Insertion and
lookup are implemented; removal would follow the same pattern.

What can't be written safely (see `walk_down_loop.mojo` and
`return_ref_recursive.mojo` next to this file):

- `get` can't return a reference into the tree: a reference found by
  recursion has an interior origin nested as deep as the recursion, which no
  return type can name. So it returns a copy.
- There is no iterator: an iterator would hold pointers to nodes at
  several depths, and a loop that walks a pointer down the tree doesn't
  type-check (each step yields a pointer of a new origin type). `for_each`
  recurses instead.

Run: `mojo run -I . experiments/safe_btree.mojo` (benchmarks against
`BTreeMap` with the same node capacity).
"""

from std.benchmark import keep
from std.time import perf_counter_ns

from btree_map import BTreeMap


struct _SafeNode[
    K: Comparable & Copyable & Deinitable, V: Copyable & Deinitable
](Movable):
    var keys: List[Self.K]
    var vals: List[Self.V]
    var children: List[_SafeNode[Self.K, Self.V]]
    """Empty in a leaf."""

    def __init__(out self, capacity: Int):
        self.keys = List[Self.K](capacity=capacity + 1)
        self.vals = List[Self.V](capacity=capacity + 1)
        self.children = List[_SafeNode[Self.K, Self.V]]()


struct SafeBTreeMap[
    K: Comparable & Copyable & Deinitable,
    V: Copyable & Deinitable,
    node_capacity: Int = 11,
](Movable):
    """An ordered map in safe Mojo: insertion, lookup and in-order visits."""

    comptime Node = _SafeNode[Self.K, Self.V]

    var root: Self.Node
    var len: Int

    def __init__(out self):
        self.root = Self.Node(Self.node_capacity)
        self.len = 0

    @staticmethod
    def _search(ref node: Self.Node, key: Self.K) -> Tuple[Bool, Int]:
        var n = len(node.keys)
        var i = 0
        while i < n and node.keys[i] < key:
            i += 1
        return (i < n and not (key < node.keys[i]), i)

    @staticmethod
    def _get(ref node: Self.Node, key: Self.K) -> Optional[Self.V]:
        var found, i = Self._search(node, key)
        if found:
            return node.vals[i].copy()
        if len(node.children) == 0:
            return None
        return Self._get(node.children[i], key)

    def get(self, key: Self.K) -> Optional[Self.V]:
        return Self._get(self.root, key)

    @staticmethod
    def _split_child(mut node: Self.Node, i: Int):
        """Splits the overfull child `i` of `node` around its middle key."""
        ref child = node.children[i]
        var mid = len(child.keys) // 2
        var right = Self.Node(Self.node_capacity)
        # Move the upper half out, back to front, then restore the order.
        while len(child.keys) > mid + 1:
            right.keys.append(child.keys.pop())
            right.vals.append(child.vals.pop())
        right.keys.reverse()
        right.vals.reverse()
        if len(child.children) > 0:
            while len(child.children) > mid + 1:
                right.children.append(child.children.pop())
            right.children.reverse()
        var k = child.keys.pop()
        var v = child.vals.pop()
        node.keys.insert(i, k^)
        node.vals.insert(i, v^)
        node.children.insert(i + 1, right^)

    @staticmethod
    def _insert(mut node: Self.Node, var key: Self.K, var val: Self.V) -> Bool:
        var found, i = Self._search(node, key)
        if found:
            node.vals[i] = val^
            return False
        if len(node.children) == 0:
            node.keys.insert(i, key^)
            node.vals.insert(i, val^)
            return True
        var added = Self._insert(node.children[i], key^, val^)
        if len(node.children[i].keys) > Self.node_capacity:
            Self._split_child(node, i)
        return added

    def insert(mut self, var key: Self.K, var val: Self.V):
        if Self._insert(self.root, key^, val^):
            self.len += 1
        if len(self.root.keys) > Self.node_capacity:
            var old = self.root^
            self.root = Self.Node(Self.node_capacity)
            self.root.children.append(old^)
            Self._split_child(self.root, 0)

    @staticmethod
    def _for_each(ref node: Self.Node, f: Some[def(Self.K, Self.V)]):
        var leaf = len(node.children) == 0
        for i in range(len(node.keys)):
            if not leaf:
                Self._for_each(node.children[i], f)
            f(node.keys[i], node.vals[i])
        if not leaf:
            Self._for_each(node.children[len(node.keys)], f)

    def for_each(self, f: Some[def(Self.K, Self.V)]):
        """Calls `f` on every pair, in order."""
        Self._for_each(self.root, f)


# ===-----------------------------------------------------------------------===#
# Benchmark
# ===-----------------------------------------------------------------------===#


def random_keys(n: Int) -> List[Int]:
    var state: UInt64 = 42
    var keys = List[Int](capacity=n)
    for _ in range(n):
        state += 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) * 0x94D049BB133111EB
        keys.append(Int((z ^ (z >> 31)) >> 1))
    return keys^


def bench(n: Int) raises:
    var keys = random_keys(n)
    var reps = max(3, min(30, 1_000_000 // n))
    var best_safe_ins = Int.max
    var best_fast_ins = Int.max
    var best_safe_get = Int.max
    var best_fast_get = Int.max
    var best_safe_iter = Int.max
    var best_fast_iter = Int.max
    for _ in range(reps):
        var t0 = perf_counter_ns()
        var s = SafeBTreeMap[Int, Int]()
        for i in range(n):
            s.insert(keys[i], i)
        var t1 = perf_counter_ns()
        var f = BTreeMap[Int, Int, 11]()
        for i in range(n):
            f[keys[i]] = i
        var t2 = perf_counter_ns()
        var sum1 = 0
        for i in range(n):
            sum1 += s.get(keys[(i * 7919) % n]).value()
        var t3 = perf_counter_ns()
        var sum2 = 0
        for i in range(n):
            if case .some(p) = f.get_ptr(keys[(i * 7919) % n]):
                sum2 += p[]
        var t4 = perf_counter_ns()
        var sum3 = 0

        def add(k: Int, v: Int) {mut sum3}:
            sum3 += v

        s.for_each(add)
        var t5 = perf_counter_ns()
        var sum4 = 0
        for item in f.items():
            sum4 += item.value()
        var t6 = perf_counter_ns()
        if sum1 != sum2 or sum3 != sum4 or s.len != len(f):
            raise Error("safe and unsafe maps disagree")
        keep(sum1)
        keep(sum3)
        best_safe_ins = min(best_safe_ins, t1 - t0)
        best_fast_ins = min(best_fast_ins, t2 - t1)
        best_safe_get = min(best_safe_get, t3 - t2)
        best_fast_get = min(best_fast_get, t4 - t3)
        best_safe_iter = min(best_safe_iter, t5 - t4)
        best_fast_iter = min(best_fast_iter, t6 - t5)

    def row(name: String, safe: Int, fast: Int) {n}:
        var a = Float64(safe) / Float64(n)
        var b = Float64(fast) / Float64(n)
        print(
            t"| {name} | {n} | {round(a, 2)} | {round(b, 2)} |"
            t" {round(a / b, 2)} |"
        )

    row("insert_random", best_safe_ins, best_fast_ins)
    row("get_hit", best_safe_get, best_fast_get)
    row("iterate", best_safe_iter, best_fast_iter)


def main() raises:
    print("| workload | n | safe ns/op | BTreeMap ns/op | ratio |")
    print("|---|---|---|---|---|")
    for n in [1_000, 100_000, 1_000_000]:
        bench(n)
