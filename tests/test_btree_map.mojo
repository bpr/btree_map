from std.collections import Dict
from std.random import random_ui64, seed
from std.sys import size_of
from std.testing import (
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
    TestSuite,
)

from btree_map import BTreeMap, BTreeMapKeyError, node_capacity_for_bytes
from btree_map._node import _InternalNode, _LeafNode


# ===-----------------------------------------------------------------------===#
# Test types
# ===-----------------------------------------------------------------------===#


struct Tracked(Comparable, Copyable, Movable, Writable):
    """A key or value that counts its live instances, and has a non-trivial
    move constructor, so that leaks, double destruction and bitwise moves of
    non-trivially-movable values show up."""

    var value: Int
    var live: Pointer[Int, MutUntrackedOrigin]

    def __init__(out self, value: Int, live: Pointer[Int, MutUntrackedOrigin]):
        self.value = value
        self.live = live
        live[] += 1

    def __init__(out self, *, copy: Self):
        self.value = copy.value
        self.live = copy.live
        self.live[] += 1

    def __init__(out self, *, deinit move: Self):
        self.value = move.value
        self.live = move.live

    def __deinit__(deinit self):
        self.live[] -= 1

    def __lt__(self, rhs: Self) -> Bool:
        return self.value < rhs.value

    def __eq__(self, rhs: Self) -> Bool:
        return self.value == rhs.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write("T", self.value)


@fieldwise_init
struct Linear(not Deinitable else "call destroy()", Movable):
    """A value that must be destroyed explicitly."""

    var value: Int

    def destroy(deinit self):
        pass


def _rand(n: Int) -> Int:
    return Int(random_ui64(0, UInt64(n - 1)))


def _sorted_keys(d: Dict[Int, Int]) -> List[Int]:
    var keys = List[Int]()
    for k in d.keys():
        keys.append(k)
    sort(keys)
    return keys^


# ===-----------------------------------------------------------------------===#
# Model-based random tests
# ===-----------------------------------------------------------------------===#


def _check_against_model[
    node_capacity: Int
](m: BTreeMap[Int, Int, node_capacity], d: Dict[Int, Int]) raises:
    m._validate()
    assert_equal(len(m), len(d))
    var keys = _sorted_keys(d)
    var i = 0
    for k in m:
        assert_equal(k, keys[i])
        i += 1
    assert_equal(i, len(keys))
    i = len(keys)
    for item in reversed(m.items()):
        i -= 1
        assert_equal(item.key(), keys[i])
        assert_equal(item.value(), d[keys[i]])
    assert_equal(i, 0)
    if len(keys) > 0:
        assert_equal(m.first().value().key(), keys[0])
        assert_equal(m.last().value().key(), keys[len(keys) - 1])
    else:
        assert_false(m.first())
        assert_false(m.last())


def _random_ops[
    node_capacity: Int
](rounds: Int, key_space: Int, seed_value: Int) raises:
    seed(seed_value)
    var m = BTreeMap[Int, Int, node_capacity]()
    var d = Dict[Int, Int]()
    for r in range(rounds):
        var op = _rand(10)
        var k = _rand(key_space)
        if op < 5:
            var old = m.insert(k, r)
            var had = k in d
            assert_equal(Bool(old), had)
            if had:
                assert_equal(old.value(), d[k])
            d[k] = r
        elif op < 8:
            var got = m.remove(k)
            var had = k in d
            assert_equal(Bool(got), had)
            if had:
                assert_equal(got.value(), d.pop(k))
        elif op == 8:
            var got = m.pop_first()
            if len(d) == 0:
                assert_false(got)
            else:
                var first = _sorted_keys(d)[0]
                assert_equal(got.value()[0], first)
                assert_equal(got.value()[1], d.pop(first))
        else:
            var got = m.pop_last()
            if len(d) == 0:
                assert_false(got)
            else:
                var keys = _sorted_keys(d)
                var last = keys[len(keys) - 1]
                assert_equal(got.value()[0], last)
                assert_equal(got.value()[1], d.pop(last))
        assert_equal(len(m), len(d))
        if r % 97 == 0:
            _check_against_model(m, d)
    _check_against_model(m, d)
    # Drain to empty, checking as we go.
    var keys = _sorted_keys(d)
    for i in range(len(keys)):
        var k = keys[(i * 7919) % len(keys)]
        if k in d:
            assert_equal(m.pop(k), d.pop(k))
        if i % 31 == 0:
            _check_against_model(m, d)
    for k in _sorted_keys(d):
        assert_equal(m.pop(k), d.pop(k))
    _check_against_model(m, d)


def test_random_ops_capacity_3() raises:
    _random_ops[3](20000, 300, 1)


def test_random_ops_capacity_4() raises:
    _random_ops[4](20000, 300, 2)


def test_random_ops_capacity_5() raises:
    _random_ops[5](20000, 1000, 3)


def test_random_ops_capacity_11() raises:
    _random_ops[11](30000, 3000, 4)


def test_random_ops_capacity_12() raises:
    _random_ops[12](30000, 3000, 5)


def test_random_ops_capacity_64() raises:
    _random_ops[64](30000, 5000, 6)


def test_random_ops_default_capacity() raises:
    comptime capacity = BTreeMap[Int, Int].node_capacity
    _random_ops[capacity](30000, 3000, 9)


def test_grow_and_shrink_sequential() raises:
    # Sequential insertions and removals hit the extreme split points.
    var m = BTreeMap[Int, Int, 5]()
    for i in range(5000):
        m[i] = -i
    m._validate()
    for i in range(5000):
        assert_equal(m[i], -i)
    for i in range(4999, -1, -2):
        assert_equal(m.pop(i), -i)
    m._validate()
    for i in range(0, 5000, 2):
        assert_equal(m.pop(i), -i)
    m._validate()
    assert_equal(len(m), 0)
    for i in range(5000, 0, -1):
        m[i] = i
    m._validate()
    assert_equal(len(m), 5000)


def test_ranges_against_model() raises:
    seed(7)
    var m = BTreeMap[Int, Int, 4]()
    var keys = List[Int]()
    for i in range(400):
        var k = _rand(1000)
        if k not in m:
            keys.append(k)
        m[k] = i
    sort(keys)
    for _ in range(300):
        var a = _rand(1100) - 50
        var b = _rand(1100) - 50
        for flags in range(4):
            var si = flags & 1 == 1
            var ei = flags & 2 == 2
            var expected = List[Int]()
            for k in keys:
                var above = a < k or (si and a == k)
                var below = k < b or (ei and k == b)
                if above and below:
                    expected.append(k)
            var got = List[Int]()
            for item in m.range(a, b, start_inclusive=si, end_inclusive=ei):
                got.append(item.key())
            assert_equal(got, expected)
            # Backwards.
            var back = List[Int]()
            for item in reversed(
                m.range(a, b, start_inclusive=si, end_inclusive=ei)
            ):
                back.append(item.key())
            back.reverse()
            assert_equal(back, expected)
        var from_a = List[Int]()
        for item in m.range_from(a):
            from_a.append(item.key())
        var to_b = List[Int]()
        for item in m.range_to(b, inclusive=True):
            to_b.append(item.key())
        var exp_from = List[Int]()
        var exp_to = List[Int]()
        for k in keys:
            if k >= a:
                exp_from.append(k)
            if k <= b:
                exp_to.append(k)
        assert_equal(from_a, exp_from)
        assert_equal(to_b, exp_to)


def test_double_ended_iteration_meets_in_the_middle() raises:
    var m = BTreeMap[Int, Int, 3]()
    for i in range(101):
        m[i] = i
    var it = m.items()
    var seen = List[Int]()
    var front = True
    while True:
        try:
            if front:
                seen.append(it.__next__().key())
            else:
                var r = reversed(it)
                seen.append(r.__next__().key())
                it = reversed(r)
        except StopIteration:
            break
        front = not front
    assert_equal(len(seen), 101)
    sort(seen)
    for i in range(101):
        assert_equal(seen[i], i)


# ===-----------------------------------------------------------------------===#
# API
# ===-----------------------------------------------------------------------===#


def test_empty() raises:
    var m = BTreeMap[Int, String]()
    assert_equal(len(m), 0)
    assert_false(m)
    assert_false(1 in m)
    assert_false(m.get(1))
    assert_false(m.first())
    assert_false(m.pop_first())
    assert_false(m.pop_last())
    assert_false(m.remove(1))
    for _ in m:
        assert_true(False)
    for _ in m.range(0, 10):
        assert_true(False)
    with assert_raises[BTreeMapKeyError[Int]]():
        _ = m[1]
    with assert_raises[BTreeMapKeyError[Int]]():
        _ = m.pop(1)
    m._validate()
    assert_equal(String(m), "{}")


def test_getitem_setitem_and_errors() raises:
    var m = BTreeMap[String, Int]()
    m["b"] = 2
    m["a"] = 1
    m["c"] = 3
    assert_equal(m["a"], 1)
    m["a"] += 10
    assert_equal(m["a"], 11)
    m["a"] = 5
    assert_equal(m["a"], 5)
    assert_equal(len(m), 3)
    try:
        _ = m["zz"]
        assert_true(False)
    except e:
        assert_equal(String(e), "BTreeMapKeyError[String]()")
    assert_equal(String(m), "{a: 5, b: 2, c: 3}")
    assert_equal(repr(m), "BTreeMap({'a': Int(5), 'b': Int(2), 'c': Int(3)})")


def test_get_and_get_ptr() raises:
    var m: BTreeMap[Int, String] = {1: "one", 2: "two"}
    assert_equal(m.get(1).value(), "one")
    assert_false(m.get(3))
    assert_equal(m.get(3, "none"), "none")
    if case .some(p) = m.get_ptr(2):
        p[] += "!"
    assert_equal(m[2], "two!")
    assert_false(m.get_ptr(5))


def test_dict_literal_keeps_last_duplicate() raises:
    var m: BTreeMap[Int, Int] = {3: 30, 1: 10, 3: 31, 2: 20}
    assert_equal(len(m), 3)
    assert_equal(m[3], 31)
    assert_equal(String(m), "{1: 10, 2: 20, 3: 31}")


def test_insert_returns_old_value() raises:
    var m = BTreeMap[Int, String]()
    assert_false(m.insert(1, "a"))
    assert_equal(m.insert(1, "b").value(), "a")
    assert_equal(m[1], "b")


def test_setdefault() raises:
    var m = BTreeMap[Int, List[Int], 3]()
    for i in range(50):
        m.setdefault(i % 7, List[Int]()).append(i)
    assert_equal(len(m), 7)
    assert_equal(m[3], [3, 10, 17, 24, 31, 38, 45])
    # The reference survives the splits that the insertion causes.
    var m2 = BTreeMap[Int, Int, 3]()
    for i in range(100):
        ref v = m2.setdefault(i, 0)
        v = i * 2
    for i in range(100):
        assert_equal(m2[i], i * 2)
    m2._validate()


def test_drained_map_is_empty() raises:
    # Removing every pair leaves an empty root leaf, which the accessors of
    # the first and last pairs must not read.
    var m = BTreeMap[Int, String, 3]()
    for i in range(50):
        m[i] = String(i)
    for i in range(50):
        _ = m.remove(i)
    m._validate()
    assert_false(m.first())
    assert_false(m.last())
    assert_false(m.pop_first())
    assert_false(m.pop_last())
    for _ in m.items():
        assert_true(False)
    m[7] = "seven"
    assert_equal(m.first().value().key(), 7)
    m._validate()


def test_pop_variants() raises:
    var m: BTreeMap[Int, String] = {1: "a", 2: "b", 3: "c", 4: "d"}
    assert_equal(m.pop(2), "b")
    assert_equal(m.pop(2, "x"), "x")
    assert_equal(m.remove(3).value(), "c")
    var first = m.pop_first().value()
    assert_equal(first[0], 1)
    assert_equal(first[1], "a")
    var last = m.pop_last().value()
    assert_equal(last[0], 4)
    assert_equal(last[1], "d")
    assert_equal(len(m), 0)
    with assert_raises[BTreeMapKeyError[Int]]():
        _ = m.pop(1)


def test_values_are_mutable_through_iterators() raises:
    var m = BTreeMap[Int, Int, 4]()
    for i in range(100):
        m[i] = i
    for ref v in m.values():
        v *= 2
    for item in m.items():
        item.value() += 1
    for i in range(100):
        assert_equal(m[i], 2 * i + 1)
    var total = 0
    for v in reversed(m.values()):
        total += v
    assert_equal(total, 100 * 99 + 100)


def test_keys_and_reversed() raises:
    var m = BTreeMap[Int, Int, 3]()
    for i in [5, 3, 9, 1, 7]:
        m[i] = 0
    var ks = List[Int]()
    for k in m.keys():
        ks.append(k)
    assert_equal(ks, [1, 3, 5, 7, 9])
    ks.clear()
    for k in reversed(m.keys()):
        ks.append(k)
    assert_equal(ks, [9, 7, 5, 3, 1])
    assert_equal(m.items().bounds()[0], 5)


def test_copy_and_eq() raises:
    var m = BTreeMap[Int, String, 3]()
    for i in range(200):
        m[i] = String(i)
    var c = m.copy()
    c._validate()
    assert_true(c == m)
    c[5] = "five"
    assert_false(c == m)
    assert_equal(m[5], "5")
    _ = c.pop(5)
    assert_false(c == m)
    c[5] = "5"
    assert_true(c == m)


def test_update_and_clear() raises:
    var a: BTreeMap[Int, Int] = {1: 1, 2: 2}
    var b: BTreeMap[Int, Int] = {2: 20, 3: 30}
    a.update(b)
    assert_equal(String(a), "{1: 1, 2: 20, 3: 30}")
    a.clear()
    assert_equal(len(a), 0)
    a._validate()
    a[4] = 4
    assert_equal(String(a), "{4: 4}")


def _destroy_linear(var v: Linear):
    v^.destroy()


def test_items_iterate_non_copyable_values() raises:
    var m = BTreeMap[Int, Linear, 3]()
    for i in range(20):
        m.insert(i, Linear(i)).deinit_assert_empty()
    var total = 0
    for item in m.items():
        total += item.value().value
    var replaced_opt = m.insert(3, Linear(33))
    var replaced = replaced_opt.take()
    replaced_opt^.deinit_assert_empty()
    var removed_opt = m.remove(4)
    var removed = removed_opt.take()
    removed_opt^.deinit_assert_empty()
    var missing_opt = m.remove(100)
    var missing = Bool(missing_opt)
    missing_opt^.deinit_assert_empty()
    var replaced_value = replaced.value
    var removed_value = removed.value
    replaced^.destroy()
    removed^.destroy()
    var seen = 0

    def destroy(var k: Int, var v: Linear) {mut seen}:
        seen += 1
        v^.destroy()

    m^.deinit_with(destroy)
    assert_equal(total, 190)
    assert_equal(replaced_value, 3)
    assert_equal(removed_value, 4)
    assert_false(missing)
    assert_equal(seen, 19)


def test_no_leaks_or_double_frees() raises:
    var live = 0
    var lp = Pointer(to=live).unsafe_origin_cast[MutUntrackedOrigin]()
    seed(11)
    for cap_round in range(2):
        var m = BTreeMap[Tracked, Tracked, 4]()
        for i in range(3000):
            var k = _rand(800)
            var op = _rand(4)
            if op < 2:
                _ = m.insert(Tracked(k, lp), Tracked(i, lp))
            elif op == 2:
                _ = m.remove(Tracked(k, lp))
            else:
                m[Tracked(k, lp)] = Tracked(-i, lp)
        m._validate()
        assert_equal(live, 2 * len(m))
        var c = m.copy()
        assert_equal(live, 4 * len(m))
        assert_true(c == m)
        _ = c^
        assert_equal(live, 2 * len(m))
        var n = len(m)
        for _ in range(n // 2):
            _ = m.pop_first()
        assert_equal(live, 2 * len(m))
        if cap_round == 0:
            m.clear()
            assert_equal(live, 0)
        else:
            _ = m^
            assert_equal(live, 0)


def test_large_node_capacity() raises:
    var m = BTreeMap[Int, Int, node_capacity=255]()
    for i in range(20000):
        m[(i * 7919) % 20000] = i
    m._validate()
    for i in range(0, 20000, 3):
        _ = m.pop((i * 7919) % 20000)
    m._validate()
    assert_equal(len(m), 20000 - 6667)


def _check_capacity_for_bytes[K: AnyType, V: AnyType, bytes: Int]() raises:
    """The capacity is the largest whose nodes fit in `bytes`."""
    comptime c = node_capacity_for_bytes[K, V, bytes]()
    assert_true(3 <= c <= 65535)
    assert_true(size_of[_LeafNode[K, V, c]]() <= bytes)
    assert_true(size_of[_InternalNode[K, V, c]]() <= bytes)
    comptime if c < 65535:
        assert_true(size_of[_InternalNode[K, V, c + 1]]() > bytes)


def test_node_capacity_for_bytes() raises:
    assert_equal(node_capacity_for_bytes[Int, Int, 4096](), 169)
    assert_equal(size_of[_InternalNode[Int, Int, 169]](), 4080)
    # The smallest node: three keys, for 96 bytes.
    assert_equal(node_capacity_for_bytes[Int, Int, 96](), 3)
    comptime for b in range(96, 1200, 37):
        _check_capacity_for_bytes[Int, Int, b]()
        _check_capacity_for_bytes[Int32, Int8, b]()
        _check_capacity_for_bytes[Int8, NoneType, b]()
    _check_capacity_for_bytes[String, String, 4096]()
    _check_capacity_for_bytes[UInt16, Float32, 1000]()
    _check_capacity_for_bytes[Int, Int, 65536]()
    _check_capacity_for_bytes[SIMD[DType.uint8, 32], Int, 4096]()
    assert_equal(node_capacity_for_bytes[Int8, NoneType, 1 << 30](), 65535)
    # A map with nodes of at most 256 bytes.
    var m = BTreeMap[Int, Int, node_capacity_for_bytes[Int, Int, 256]()]()
    for i in range(1000):
        m[(i * 7919) % 1000] = i
    m._validate()
    assert_equal(len(m), 1000)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
