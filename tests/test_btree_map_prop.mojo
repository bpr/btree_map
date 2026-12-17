"""Property tests for `BTreeMap`, with proptest (../proptest).

The main test is model-based: proptest generates programs of map
operations, runs each on a `BTreeMap` and on a `Dict` model, compares every
result, and checks the tree's invariants (node sizes, key order, parent
links, the count) after every step. It runs at several small node
capacities, where a few dozen keys already make a tree three or four levels
deep, so that splits, merges and steals happen at every level. The other
properties check iteration, ranges, `String` keys, copies, and that every
key and value is destroyed exactly once.

A failure is shrunk to a minimal program and saved in `.proptest/examples`,
to be replayed first on the next run.

    pixi run test-prop
    PROPTEST_MAX_EXAMPLES=2000 pixi run test-prop     # search harder
"""

from std.collections import Dict
from std.testing import (
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
    TestSuite,
)

from proptest import (
    Command,
    Commands,
    ConjectureData,
    booleans,
    commands,
    given,
    integers,
    lists,
    sampled_from,
    text,
    tuples,
)

from btree_map import BTreeMap, BTreeMapKeyError, default_node_capacity


# ===-----------------------------------------------------------------------===#
# The model
# ===-----------------------------------------------------------------------===#

comptime MapModel = Dict[Int, Int]


def _sorted_keys(model: MapModel) -> List[Int]:
    var keys = List[Int](capacity=len(model))
    for k in model.keys():
        keys.append(k)
    sort(keys)
    return keys^


def _key_max[node_capacity: Int]() -> Int:
    """Keys are drawn from `[0, _key_max]`: enough for trees several levels
    deep, few enough that programs revisit keys."""
    return 16 * node_capacity * node_capacity


def _draw_key[
    node_capacity: Int
](model: MapModel, mut data: ConjectureData) raises -> Int:
    """Usually a key the map holds, so that removals and lookups hit."""
    if len(model) > 0 and data.draw(booleans()):
        return data.draw(sampled_from(_sorted_keys(model)))
    return data.draw(integers(0, _key_max[node_capacity]()))


def _check_tree[
    node_capacity: Int
](m: BTreeMap[Int, Int, node_capacity], expected_len: Int) raises:
    m._validate()
    assert_equal(len(m), expected_len, "wrong len")


def _check_contents[
    node_capacity: Int
](m: BTreeMap[Int, Int, node_capacity], model: MapModel) raises:
    """Compares the whole map with the model, in both directions."""
    m._validate()
    var keys = _sorted_keys(model)
    assert_equal(len(m), len(keys), "wrong len")
    var i = 0
    for item in m.items():
        assert_equal(item.key(), keys[i], "items() out of order")
        assert_equal(item.value(), model[keys[i]], "wrong value in items()")
        i += 1
    assert_equal(i, len(keys))
    for k in reversed(m.keys()):
        i -= 1
        assert_equal(k, keys[i], "reversed keys() out of order")
    assert_equal(i, 0)
    for v in reversed(m.values()):
        i += 1
        assert_equal(v, model[keys[len(keys) - i]], "reversed values()")
    if len(keys) > 0:
        assert_equal(m.first().value().key(), keys[0], "first()")
        assert_equal(m.last().value().key(), keys[len(keys) - 1], "last()")
    else:
        assert_false(m.first(), "first() of an empty map")
        assert_false(m.last(), "last() of an empty map")


# ===-----------------------------------------------------------------------===#
# Commands, one per operation
# ===-----------------------------------------------------------------------===#


@fieldwise_init
struct Insert[node_capacity: Int](Command):
    comptime Model = MapModel
    comptime Sut = BTreeMap[Int, Int, Self.node_capacity]
    var key: Int
    var value: Int

    @staticmethod
    def generate(model: MapModel, mut data: ConjectureData) raises -> Self:
        return Self(
            data.draw(integers(0, _key_max[Self.node_capacity]())),
            data.draw(integers(0, 99)),
        )

    def next_state(self, mut model: MapModel) raises:
        model[self.key] = self.value

    def run(self, model: MapModel, mut sut: Self.Sut) raises:
        assert_equal(
            sut.insert(self.key, self.value),
            model.get(self.key),
            "insert() returned the wrong old value",
        )
        _check_tree(sut, len(model) + (0 if self.key in model else 1))

    def write_to(self, mut writer: Some[Writer]):
        writer.write("insert(", self.key, ", ", self.value, ")")


def _strided(start: Int, count: Int, stride: Int, n: Int) -> List[Int]:
    """`count` positions in `[0, n)`, from `start` in steps of `stride`."""
    var out = List[Int](capacity=count)
    for i in range(count):
        out.append((start + i * stride) % n)
    return out^


@fieldwise_init
struct InsertMany[node_capacity: Int](Command):
    """Inserts `count` keys, from `start` in steps of `stride` (modulo the
    key range), each with its index: grows a deep tree in one step."""

    comptime Model = MapModel
    comptime Sut = BTreeMap[Int, Int, Self.node_capacity]
    var start: Int
    var count: Int
    var stride: Int

    @staticmethod
    def generate(model: MapModel, mut data: ConjectureData) raises -> Self:
        return Self(
            data.draw(integers(0, _key_max[Self.node_capacity]())),
            data.draw(integers(0, 8 * Self.node_capacity * Self.node_capacity)),
            data.draw(integers(1, 50)),
        )

    def keys(self) -> List[Int]:
        return _strided(
            self.start,
            self.count,
            self.stride,
            _key_max[Self.node_capacity]() + 1,
        )

    def next_state(self, mut model: MapModel) raises:
        var keys = self.keys()
        for i in range(len(keys)):
            model[keys[i]] = i

    def run(self, model: MapModel, mut sut: Self.Sut) raises:
        var keys = self.keys()
        for i in range(len(keys)):
            sut[keys[i]] = i
        var after = model.copy()
        self.next_state(after)
        _check_tree(sut, len(after))

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "insert_many(start=",
            self.start,
            ", count=",
            self.count,
            ", stride=",
            self.stride,
            ")",
        )


@fieldwise_init
struct RemoveMany[node_capacity: Int](Command):
    """Removes up to `count` of the keys the map holds, picked from `start`
    in steps of `stride` through the remaining keys: shrinks the tree in
    cascades of merges and steals."""

    comptime Model = MapModel
    comptime Sut = BTreeMap[Int, Int, Self.node_capacity]
    var start: Int
    var count: Int
    var stride: Int

    @staticmethod
    def generate(model: MapModel, mut data: ConjectureData) raises -> Self:
        return Self(
            data.draw(integers(0, 1000)),
            data.draw(integers(0, 8 * Self.node_capacity * Self.node_capacity)),
            data.draw(integers(1, 50)),
        )

    def keys(self, model: MapModel) -> List[Int]:
        """The keys removed, in order."""
        var left = _sorted_keys(model)
        var out = List[Int]()
        var pos = self.start
        for _ in range(self.count):
            if len(left) == 0:
                break
            pos = (pos + self.stride) % len(left)
            out.append(left.pop(pos))
        return out^

    def next_state(self, mut model: MapModel) raises:
        for k in self.keys(model):
            _ = model.pop(k)

    def run(self, model: MapModel, mut sut: Self.Sut) raises:
        var keys = self.keys(model)
        for k in keys:
            assert_equal(sut.remove(k), model.get(k), "remove()")
        _check_tree(sut, len(model) - len(keys))

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "remove_many(start=",
            self.start,
            ", count=",
            self.count,
            ", stride=",
            self.stride,
            ")",
        )


@fieldwise_init
struct Remove[node_capacity: Int](Command):
    comptime Model = MapModel
    comptime Sut = BTreeMap[Int, Int, Self.node_capacity]
    var key: Int

    @staticmethod
    def generate(model: MapModel, mut data: ConjectureData) raises -> Self:
        return Self(_draw_key[Self.node_capacity](model, data))

    def next_state(self, mut model: MapModel) raises:
        _ = model.pop(self.key, 0)

    def run(self, model: MapModel, mut sut: Self.Sut) raises:
        assert_equal(sut.remove(self.key), model.get(self.key), "remove()")
        _check_tree(sut, len(model) - (1 if self.key in model else 0))

    def write_to(self, mut writer: Some[Writer]):
        writer.write("remove(", self.key, ")")


@fieldwise_init
struct PopWithDefault[node_capacity: Int](Command):
    comptime Model = MapModel
    comptime Sut = BTreeMap[Int, Int, Self.node_capacity]
    var key: Int

    @staticmethod
    def generate(model: MapModel, mut data: ConjectureData) raises -> Self:
        return Self(_draw_key[Self.node_capacity](model, data))

    def next_state(self, mut model: MapModel) raises:
        _ = model.pop(self.key, 0)

    def run(self, model: MapModel, mut sut: Self.Sut) raises:
        assert_equal(
            sut.pop(self.key, -1), model.get(self.key, -1), "pop(k, default)"
        )
        _check_tree(sut, len(model) - (1 if self.key in model else 0))

    def write_to(self, mut writer: Some[Writer]):
        writer.write("pop(", self.key, ", -1)")


@fieldwise_init
struct Get[node_capacity: Int](Command):
    comptime Model = MapModel
    comptime Sut = BTreeMap[Int, Int, Self.node_capacity]
    var key: Int

    @staticmethod
    def generate(model: MapModel, mut data: ConjectureData) raises -> Self:
        return Self(_draw_key[Self.node_capacity](model, data))

    def next_state(self, mut model: MapModel) raises:
        pass

    def run(self, model: MapModel, mut sut: Self.Sut) raises:
        assert_equal(sut.get(self.key), model.get(self.key), "get()")
        assert_equal(self.key in sut, self.key in model, "contains")
        if self.key in model:
            assert_equal(sut[self.key], model[self.key], "m[k]")
        else:
            with assert_raises[BTreeMapKeyError[Int]]():
                _ = sut[self.key]

    def write_to(self, mut writer: Some[Writer]):
        writer.write("get(", self.key, ")")


@fieldwise_init
struct SetDefaultAndAdd[node_capacity: Int](Command):
    """`m.setdefault(k, v) += delta`: mutation through a returned reference."""

    comptime Model = MapModel
    comptime Sut = BTreeMap[Int, Int, Self.node_capacity]
    var key: Int
    var default: Int
    var delta: Int

    @staticmethod
    def generate(model: MapModel, mut data: ConjectureData) raises -> Self:
        return Self(
            _draw_key[Self.node_capacity](model, data),
            data.draw(integers(0, 99)),
            data.draw(integers(1, 9)),
        )

    def next_state(self, mut model: MapModel) raises:
        if self.key not in model:
            model[self.key] = self.default
        model[self.key] += self.delta

    def run(self, model: MapModel, mut sut: Self.Sut) raises:
        sut.setdefault(self.key, self.default) += self.delta
        var after = model.copy()
        self.next_state(after)
        assert_equal(sut[self.key], after[self.key], "setdefault()")
        _check_tree(sut, len(after))

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "setdefault(", self.key, ", ", self.default, ") += ", self.delta
        )


@fieldwise_init
struct PopEnd[node_capacity: Int](Command):
    """`pop_first()` or `pop_last()`."""

    comptime Model = MapModel
    comptime Sut = BTreeMap[Int, Int, Self.node_capacity]
    var last: Bool

    @staticmethod
    def generate(model: MapModel, mut data: ConjectureData) raises -> Self:
        return Self(data.draw(booleans()))

    def _key(self, model: MapModel) -> Optional[Int]:
        if len(model) == 0:
            return None
        var keys = _sorted_keys(model)
        return keys[len(keys) - 1] if self.last else keys[0]

    def next_state(self, mut model: MapModel) raises:
        if case .some(k) = self._key(model):
            _ = model.pop(k)

    def run(self, model: MapModel, mut sut: Self.Sut) raises:
        var got = sut.pop_last() if self.last else sut.pop_first()
        if case .some(k) = self._key(model):
            assert_true(got, "popped nothing from a non-empty map")
            assert_equal(got.value()[0], k, "popped the wrong key")
            assert_equal(got.value()[1], model[k], "popped the wrong value")
            _check_tree(sut, len(model) - 1)
        else:
            assert_false(got, "popped from an empty map")

    def write_to(self, mut writer: Some[Writer]):
        writer.write("pop_last()" if self.last else "pop_first()")


@fieldwise_init
struct Range[node_capacity: Int](Command):
    """`range(lo, hi, ...)`, forwards and reversed, and `range_from(lo)` and
    `range_to(hi)` with the same bounds."""

    comptime Model = MapModel
    comptime Sut = BTreeMap[Int, Int, Self.node_capacity]
    var lo: Int
    var hi: Int
    var lo_inclusive: Bool
    var hi_inclusive: Bool

    @staticmethod
    def generate(model: MapModel, mut data: ConjectureData) raises -> Self:
        # Bounds may be outside the keys, and hi may be below lo.
        var top = _key_max[Self.node_capacity]() + 1
        return Self(
            data.draw(integers(-1, top)),
            data.draw(integers(-1, top)),
            data.draw(booleans()),
            data.draw(booleans()),
        )

    def next_state(self, mut model: MapModel) raises:
        pass

    def _above_lo(self, k: Int) -> Bool:
        return k > self.lo or (self.lo_inclusive and k == self.lo)

    def _below_hi(self, k: Int) -> Bool:
        return k < self.hi or (self.hi_inclusive and k == self.hi)

    def run(self, model: MapModel, mut sut: Self.Sut) raises:
        var keys = _sorted_keys(model)
        var both = List[Int]()
        var from_lo = List[Int]()
        var to_hi = List[Int]()
        for k in keys:
            if self._above_lo(k):
                from_lo.append(k)
            if self._below_hi(k):
                to_hi.append(k)
            if self._above_lo(k) and self._below_hi(k):
                both.append(k)
        var got = List[Int]()
        for item in sut.range(
            self.lo,
            self.hi,
            start_inclusive=self.lo_inclusive,
            end_inclusive=self.hi_inclusive,
        ):
            assert_equal(item.value(), model[item.key()], "range() value")
            got.append(item.key())
        assert_equal(got, both, "range()")
        got.clear()
        for item in reversed(
            sut.range(
                self.lo,
                self.hi,
                start_inclusive=self.lo_inclusive,
                end_inclusive=self.hi_inclusive,
            )
        ):
            got.append(item.key())
        got.reverse()
        assert_equal(got, both, "reversed range()")
        got.clear()
        for item in sut.range_from(self.lo, inclusive=self.lo_inclusive):
            got.append(item.key())
        assert_equal(got, from_lo, "range_from()")
        got.clear()
        for item in reversed(
            sut.range_to(self.hi, inclusive=self.hi_inclusive)
        ):
            got.append(item.key())
        got.reverse()
        assert_equal(got, to_hi, "reversed range_to()")

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "range(",
            self.lo,
            ", ",
            self.hi,
            ", start_inclusive=",
            self.lo_inclusive,
            ", end_inclusive=",
            self.hi_inclusive,
            ")",
        )


@fieldwise_init
struct CheckAll[node_capacity: Int](Command):
    """Compares the whole map with the model."""

    comptime Model = MapModel
    comptime Sut = BTreeMap[Int, Int, Self.node_capacity]

    @staticmethod
    def generate(model: MapModel, mut data: ConjectureData) raises -> Self:
        return Self()

    def next_state(self, mut model: MapModel) raises:
        pass

    def run(self, model: MapModel, mut sut: Self.Sut) raises:
        _check_contents(sut, model)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("check_all()")


@fieldwise_init
struct CopyAndClear[node_capacity: Int](Command):
    """Copies the map, checks the copy, then clears it: the original must
    be unchanged."""

    comptime Model = MapModel
    comptime Sut = BTreeMap[Int, Int, Self.node_capacity]

    @staticmethod
    def generate(model: MapModel, mut data: ConjectureData) raises -> Self:
        return Self()

    def next_state(self, mut model: MapModel) raises:
        pass

    def run(self, model: MapModel, mut sut: Self.Sut) raises:
        var c = sut.copy()
        _check_contents(c, model)
        assert_true(c == sut, "copy() != original")
        c.clear()
        _check_tree(c, 0)
        _check_tree(sut, len(model))

    def write_to(self, mut writer: Some[Writer]):
        writer.write("copy().clear()")


# ===-----------------------------------------------------------------------===#
# Model-based tests
# ===-----------------------------------------------------------------------===#


def _matches_model[node_capacity: Int](max_commands: Int) raises:
    """Programs of up to `max_commands` operations on a
    `BTreeMap[Int, Int, node_capacity]`, against the model."""
    var programs = commands[
        Insert[node_capacity],
        InsertMany[node_capacity],
        Remove[node_capacity],
        RemoveMany[node_capacity],
        PopWithDefault[node_capacity],
        Get[node_capacity],
        SetDefaultAndAdd[node_capacity],
        PopEnd[node_capacity],
        Range[node_capacity],
        CheckAll[node_capacity],
        CopyAndClear[node_capacity],
    ](
        MapModel(),
        # Mostly insertions, so that trees grow several levels deep.
        # Insert, InsertMany, Remove, RemoveMany, PopWithDefault, Get,
        # SetDefaultAndAdd, PopEnd, Range, CheckAll, CopyAndClear:
        weights=[12, 2, 5, 2, 2, 3, 3, 2, 2, 1, 1],
        max_commands=max_commands,
    )

    def prop(
        program: Commands[
            Insert[node_capacity],
            InsertMany[node_capacity],
            Remove[node_capacity],
            RemoveMany[node_capacity],
            PopWithDefault[node_capacity],
            Get[node_capacity],
            SetDefaultAndAdd[node_capacity],
            PopEnd[node_capacity],
            Range[node_capacity],
            CheckAll[node_capacity],
            CopyAndClear[node_capacity],
        ]
    ) raises:
        var sut = BTreeMap[Int, Int, node_capacity]()
        program.run(MapModel(), sut)
        var model = MapModel()
        program.apply_all(model)
        _check_contents(sut, model)

    given(programs, prop)


def test_matches_model_capacity_3() raises:
    _matches_model[3](200)


def test_matches_model_capacity_4() raises:
    _matches_model[4](200)


def test_matches_model_capacity_5() raises:
    _matches_model[5](200)


def test_matches_model_capacity_6() raises:
    _matches_model[6](300)


def test_matches_model_capacity_11() raises:
    _matches_model[11](400)


# ===-----------------------------------------------------------------------===#
# Other properties
# ===-----------------------------------------------------------------------===#


def test_iteration_is_sorted_and_unique() raises:
    """After inserting a list of keys, the map iterates over the distinct
    keys in increasing order, each with the index of its last insertion."""

    def prop(xs: List[Int]) raises:
        var m = BTreeMap[Int, Int, 3]()
        for i in range(len(xs)):
            m[xs[i]] = i
        m._validate()
        var expected = xs.copy()
        sort(expected)
        var distinct = List[Int]()
        for x in expected:
            if len(distinct) == 0 or distinct[len(distinct) - 1] != x:
                distinct.append(x)
        var got = List[Int]()
        for k in m:
            got.append(k)
        assert_equal(got, distinct)
        for item in m.items():
            var last = -1
            for i in range(len(xs)):
                if xs[i] == item.key():
                    last = i
            assert_equal(item.value(), last, "value isn't the last insertion")

    given(lists(integers(-100, 100), max_size=200), prop)


def test_double_ended_iteration() raises:
    """Taking pairs from both ends of one iterator, in any interleaving,
    yields every pair once: the front in increasing order, the back in
    decreasing order, and the front below the back."""

    def prop(xs: List[Int], from_back: List[Bool]) raises:
        var m = BTreeMap[Int, Int, 4]()
        for x in xs:
            m[x] = x
        var front = List[Int]()
        var back = List[Int]()
        var it = m.keys()
        var step = 0
        while True:
            var take_back = from_back[step] if step < len(from_back) else False
            step += 1
            try:
                if take_back:
                    var r = reversed(it)
                    back.append(r.__next__())
                    it = reversed(r)
                else:
                    front.append(it.__next__())
            except StopIteration:
                break
        assert_equal(len(front) + len(back), len(m))
        for i in range(1, len(front)):
            assert_true(front[i - 1] < front[i], "front out of order")
        for i in range(1, len(back)):
            assert_true(back[i - 1] > back[i], "back out of order")
        if len(front) > 0 and len(back) > 0:
            assert_true(front[len(front) - 1] < back[len(back) - 1], "overlap")

    given(lists(integers(0, 100), max_size=100), lists(booleans()), prop)


def test_string_keys() raises:
    """`String` keys iterate in `String` order, and removing half of them
    keeps the rest."""

    def prop(xs: List[String]) raises:
        var m = BTreeMap[String, Int]()
        for i in range(len(xs)):
            m[xs[i]] = i
        m._validate()
        var expected = xs.copy()
        sort(expected)
        var distinct = List[String]()
        for x in expected:
            if len(distinct) == 0 or distinct[len(distinct) - 1] != x:
                distinct.append(x)
        var got = List[String]()
        for k in m:
            got.append(k)
        assert_equal(got, distinct)
        for i in range(0, len(distinct), 2):
            assert_true(m.remove(distinct[i]), "lost a key")
        m._validate()
        for i in range(len(distinct)):
            assert_equal(distinct[i] in m, i % 2 == 1)

    given(lists(text(max_size=4), max_size=150), prop)


def test_copy_is_independent() raises:
    """Changing a copy doesn't change the original."""

    def prop(xs: List[Int], removed: List[Int]) raises:
        var m = BTreeMap[Int, Int, 3]()
        for x in xs:
            m[x] = x
        var c = m.copy()
        assert_true(c == m)
        for k in removed:
            _ = c.remove(k)
            c[k + 1000] = k
        c._validate()
        m._validate()
        var model = MapModel()
        for x in xs:
            model[x] = x
        _check_contents(m, model)

    given(
        lists(integers(0, 60), max_size=100),
        lists(integers(0, 60), max_size=60),
        prop,
    )


struct Counted(Comparable, Copyable, Movable, Writable):
    """Counts its live instances, and has a non-trivial move constructor."""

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
        writer.write(self.value)


def test_every_key_and_value_is_destroyed_once() raises:
    """Each operation, `(kind, key)`, keeps exactly two live objects per
    pair, and destroying the map leaves none."""

    def prop(ops: List[Tuple[Int, Int]]) raises:
        var live = 0
        var lp = Pointer(to=live).unsafe_origin_cast[MutUntrackedOrigin]()
        var m = BTreeMap[Counted, Counted, 3]()
        for i in range(len(ops)):
            var kind = ops[i][0]
            var k = ops[i][1]
            if kind == 0:
                _ = m.insert(Counted(k, lp), Counted(i, lp))
            elif kind == 1:
                m[Counted(k, lp)] = Counted(i, lp)
            elif kind == 2:
                _ = m.remove(Counted(k, lp))
            elif kind == 3:
                _ = m.pop_first()
            else:
                var c = m.copy()
                assert_equal(live, 4 * len(m), "copy")
                _ = c^
            assert_equal(live, 2 * len(m), "live objects")
        m._validate()
        _ = m^
        assert_equal(live, 0, "objects left after destroying the map")

    given(
        lists(tuples(integers(0, 4), integers(0, 40)), max_size=300),
        prop,
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
