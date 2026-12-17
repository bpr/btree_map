"""Provides `BTreeMap`, an ordered map based on a B-tree.

`BTreeMap` keeps its keys sorted. Besides lookup, insertion and removal in
O(log n) time, it offers iteration in key order from either end, range
queries, and the smallest and largest keys. `default_node_capacity()` and
`node_capacity_for_bytes()` choose how many keys each node holds.

See:
    [Rust's `BTreeMap`](https://doc.rust-lang.org/std/collections/struct.BTreeMap.html)
    for the design this implementation follows.

Examples:

```mojo
from btree_map import BTreeMap

var numbers = BTreeMap[Int, String]()
numbers[3] = "three"
numbers[1] = "one"
numbers[2] = "two"
for item in numbers.items():
    print(item.key(), item.value())  # 1 one, 2 two, 3 three
for item in numbers.range(2, 10):
    print(item.key())  # 2, 3
```
"""

# Each node holds up to `node_capacity` keys and values inline, in a single
# allocation, and links to its parent, so iterators need no stack. The unsafe
# node operations live in `_node.mojo`; this module wraps them in an
# interface that the origin system checks like any other collection's: every
# reference and iterator into a map has an interior origin of the map, so
# mutating the map invalidates them.

import std.format._utils as fmt
from std.builtin.rebind import downcast
from std.sys import size_of

from ._node import _Handle, _InternalNode, _Nodes, _Raw


# ===-----------------------------------------------------------------------===#
# Errors
# ===-----------------------------------------------------------------------===#


struct BTreeMapKeyError[K: AnyType](ImplicitlyCopyable, Writable):
    """Signals that a key isn't in a `BTreeMap`.

    Parameters:
        K: The key type of the map.
    """

    @doc_hidden
    def __init__(out self):
        pass

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error to `writer`.

        Args:
            writer: The writer to write to.
        """
        self.write_repr_to(writer)

    def write_repr_to(self, mut writer: Some[Writer]):
        """Writes the error to `writer`, with its key type.

        Args:
            writer: The writer to write to.
        """
        fmt.FormatStruct(writer, "BTreeMapKeyError").params(
            fmt.TypeNames[Self.K]()
        ).fields()


# ===-----------------------------------------------------------------------===#
# Iterators
# ===-----------------------------------------------------------------------===#


struct _Range[
    K: Comparable & Movable & Deinitable, V: Movable, node_capacity: Int
](TrivialRegisterPassable):
    """Tracks the pairs between two leaf edges, consumed from either end.

    The pairs run from the first one right of edge `front_idx` of leaf
    `front` to the last one left of edge `back_idx` of leaf `back`; the range
    is empty when the two edges are the same.

    Parameters:
        K: The key type.
        V: The value type.
        node_capacity: The most keys a node holds.
    """

    comptime N = _Nodes[Self.K, Self.V, Self.node_capacity]
    """The node operations."""

    var front: Self.N.LeafPtr
    """The leaf of the front edge."""
    var front_idx: Int
    """The index of the front edge in `front`."""
    var back: Self.N.LeafPtr
    """The leaf of the back edge."""
    var back_idx: Int
    """The index of the back edge in `back`."""
    var remaining: Int
    """The number of pairs left, or -1 if unknown (for a subrange)."""

    @inline(.always)
    def __init__(
        out self,
        front: Self.N.LeafPtr,
        front_idx: Int,
        back: Self.N.LeafPtr,
        back_idx: Int,
        remaining: Int,
    ):
        self.front = front
        self.front_idx = front_idx
        self.back = back
        self.back_idx = back_idx
        self.remaining = remaining

    @staticmethod
    @inline(.always)
    def empty() -> Self:
        """Returns an empty range, whose edges are never followed."""
        # SAFETY: An empty range never dereferences its edges.
        var nowhere = Self.N.LeafPtr.unsafe_dangling()
        return Self(nowhere, 0, nowhere, 0, 0)

    @inline(.always)
    def is_empty(self) -> Bool:
        """Returns whether the range has no pairs left."""
        return self.front == self.back and self.front_idx == self.back_idx

    @inline(.always)
    def next(mut self) -> Self.N.Handle:
        """Takes the first pair; the range must not be empty."""
        var kv = Self.N.next_kv(self.front, self.front_idx)
        self.front, self.front_idx = Self.N.leaf_edge_after(kv)
        self.remaining -= 1
        return kv

    @inline(.always)
    def next_back(mut self) -> Self.N.Handle:
        """Takes the last pair; the range must not be empty."""
        var kv = Self.N.prev_kv(self.back, self.back_idx)
        self.back, self.back_idx = Self.N.leaf_edge_before(kv)
        self.remaining -= 1
        return kv

    @inline(.always)
    def take[forward: Bool](mut self) raises StopIteration -> Self.N.Handle:
        """Takes the pair at the front or the back, if there is one."""
        if self.is_empty():
            raise StopIteration()
        comptime if forward:
            return self.next()
        else:
            return self.next_back()

    @inline(.always)
    def bounds(self) -> Tuple[Int, Optional[Int]]:
        """Returns the bounds on the number of pairs left."""
        if self.remaining < 0:
            return (0, None)
        return (self.remaining, {self.remaining})


@fieldwise_init
struct BTreeMapItem[
    mut: Bool,
    //,
    K: AnyType,
    V: AnyType,
    origin: Origin[mut=mut],
](ImplicitlyCopyable, TrivialRegisterPassable):
    """Views one key-value pair of a `BTreeMap`.

    Parameters:
        mut: Whether the map is mutable (inferred).
        K: The key type.
        V: The value type.
        origin: The origin of the map's nodes, an interior origin of the map.

    The key is always read-only; the value is mutable when the map is.
    Mutating the map invalidates the view.

    Examples:

    ```mojo
    var counts: BTreeMap[String, Int] = {"a": 1, "b": 2}
    for item in counts.items():
        item.value() += 10
    print(counts)  # {a: 11, b: 12}
    ```
    """

    # The key pointer is untracked: a second pointer with the same origin
    # would make the initializer see aliasing. `_value` holds the borrow.
    var _key: _Raw[Self.K]
    var _value: Pointer[Self.V, Self.origin]

    @inline(.always)
    def key(self) -> ref[ImmOrigin(Self.origin)] Self.K:
        """Returns the key.

        Returns:
            A reference to the key.
        """
        # SAFETY: The key lives in the same node as the value, which
        # `_value` borrows with `origin`.
        return self._key.as_imm().unsafe_origin_cast[ImmOrigin(Self.origin)]()[]

    @inline(.always)
    def value(self) -> ref[Self.origin] Self.V:
        """Returns the value.

        Returns:
            A reference to the value.
        """
        return self._value[]


@fieldwise_init
struct _BTreeMapKeyIter[
    mut: Bool,
    //,
    K: Comparable & Copyable & Deinitable,
    V: Movable,
    node_capacity: Int,
    origin: Origin[mut=mut],
    forward: Bool = True,
](ImplicitlyCopyable, Iterable, Iterator, ReversibleRange):
    """Iterates over the keys of a `BTreeMap`, in order.

    Parameters:
        mut: Whether the map is mutable (inferred).
        K: The key type.
        V: The value type.
        node_capacity: The most keys a node holds.
        origin: The origin of the map's nodes.
        forward: Whether to iterate in increasing key order.
    """

    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self
    comptime Element = Self.K

    var _range: _Range[Self.K, Self.V, Self.node_capacity]
    var _anchor: Pointer[NoneType, Self.origin]
    """Holds the borrow of the map's nodes: `origin` is an interior origin of
    the map, which any mutation of the map invalidates."""

    @inline(.always)
    def __iter__(ref self) -> Self.IteratorType[origin_of(self)]:
        return self.copy()

    comptime ReversedType: Iterator = _BTreeMapKeyIter[
        Self.K, Self.V, Self.node_capacity, Self.origin, not Self.forward
    ]

    @inline(.always)
    def __reversed__(self) -> Self.ReversedType:
        """Returns an iterator over what remains, in the other direction."""
        return {self._range, self._anchor}

    @inline(.always)
    def __next__(
        mut self,
    ) raises StopIteration -> ref[ImmOrigin(Self.origin)] Self.Element:
        var kv = self._range.take[Self.forward]()
        # SAFETY: `_anchor` borrows the map's nodes with `origin`.
        return (
            _Nodes[Self.K, Self.V, Self.node_capacity]
            .key(kv.node, kv.idx)
            .as_imm()
            .unsafe_origin_cast[ImmOrigin(Self.origin)]()[]
        )

    @inline(.always)
    def bounds(self) -> Tuple[Int, Optional[Int]]:
        return self._range.bounds()


@fieldwise_init
struct _BTreeMapValueIter[
    mut: Bool,
    //,
    K: Comparable & Movable & Deinitable,
    V: Copyable,
    node_capacity: Int,
    origin: Origin[mut=mut],
    forward: Bool = True,
](ImplicitlyCopyable, Iterable, Iterator, ReversibleRange):
    """Iterates over the values of a `BTreeMap`, in key order.

    Parameters:
        mut: Whether the map is mutable (inferred).
        K: The key type.
        V: The value type.
        node_capacity: The most keys a node holds.
        origin: The origin of the map's nodes.
        forward: Whether to iterate in increasing key order.
    """

    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self
    comptime Element = Self.V

    var _range: _Range[Self.K, Self.V, Self.node_capacity]
    var _anchor: Pointer[NoneType, Self.origin]
    """Holds the borrow of the map's nodes: `origin` is an interior origin of
    the map, which any mutation of the map invalidates."""

    @inline(.always)
    def __iter__(ref self) -> Self.IteratorType[origin_of(self)]:
        return self.copy()

    comptime ReversedType: Iterator = _BTreeMapValueIter[
        Self.K, Self.V, Self.node_capacity, Self.origin, not Self.forward
    ]

    @inline(.always)
    def __reversed__(self) -> Self.ReversedType:
        """Returns an iterator over what remains, in the other direction."""
        return {self._range, self._anchor}

    @inline(.always)
    def __next__(
        mut self,
    ) raises StopIteration -> ref[Self.origin] Self.Element:
        var kv = self._range.take[Self.forward]()
        # SAFETY: `_anchor` borrows the map's nodes with `origin`, which is
        # mutable only when the map is.
        return (
            _Nodes[Self.K, Self.V, Self.node_capacity]
            .val(kv.node, kv.idx)
            .unsafe_mut_cast[Self.mut]()
            .unsafe_origin_cast[Self.origin]()[]
        )

    @inline(.always)
    def bounds(self) -> Tuple[Int, Optional[Int]]:
        return self._range.bounds()


@fieldwise_init
struct _BTreeMapItemIter[
    mut: Bool,
    //,
    K: Comparable & Movable & Deinitable,
    V: Movable,
    node_capacity: Int,
    origin: Origin[mut=mut],
    forward: Bool = True,
](ImplicitlyCopyable, Iterable, Iterator, ReversibleRange):
    """Iterates over the key-value pairs of a `BTreeMap`, in key order.

    Parameters:
        mut: Whether the map is mutable (inferred).
        K: The key type.
        V: The value type.
        node_capacity: The most keys a node holds.
        origin: The origin of the map's nodes.
        forward: Whether to iterate in increasing key order.
    """

    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self
    comptime Element = BTreeMapItem[Self.K, Self.V, Self.origin]

    var _range: _Range[Self.K, Self.V, Self.node_capacity]
    var _anchor: Pointer[NoneType, Self.origin]
    """Holds the borrow of the map's nodes: `origin` is an interior origin of
    the map, which any mutation of the map invalidates."""

    @inline(.always)
    def __iter__(ref self) -> Self.IteratorType[origin_of(self)]:
        return self.copy()

    comptime ReversedType: Iterator = _BTreeMapItemIter[
        Self.K, Self.V, Self.node_capacity, Self.origin, not Self.forward
    ]

    @inline(.always)
    def __reversed__(self) -> Self.ReversedType:
        """Returns an iterator over what remains, in the other direction."""
        return {self._range, self._anchor}

    @inline(.always)
    def __next__(mut self) raises StopIteration -> Self.Element:
        var kv = self._range.take[Self.forward]()
        return BTreeMap[Self.K, Self.V, Self.node_capacity]._item[Self.origin](
            kv
        )

    @inline(.always)
    def bounds(self) -> Tuple[Int, Optional[Int]]:
        return self._range.bounds()


# ===-----------------------------------------------------------------------===#
# Node capacity
# ===-----------------------------------------------------------------------===#


def default_node_capacity[K: AnyType, V: AnyType]() -> Int:
    """Returns the default `node_capacity` of a `BTreeMap[K, V]`.

    Nodes hold about 384 bytes of keys and values, with between 11 keys
    (which suits large keys or values) and 31. For `Int` keys and values
    that is 24 keys, which makes lookups and insertions in large maps 10-20%
    faster than with 11, and iteration twice as fast.

    Parameters:
        K: The key type.
        V: The value type.

    Returns:
        The number of keys a node holds.

    Examples:

    ```mojo
    print(default_node_capacity[Int, Int]())  # 24
    print(default_node_capacity[String, String]())  # 11
    ```
    """
    return max(11, min(31, 384 // max(1, size_of[K]() + size_of[V]())))


def node_capacity_for_bytes[K: AnyType, V: AnyType, bytes: Int]() -> Int:
    """Returns the largest `node_capacity` whose nodes take at most `bytes`
    bytes, for sizing nodes to cache lines, pages or disk blocks.

    The size of a node is that of its struct, padding included: a leaf holds
    a parent pointer, two 16-bit counts and the arrays of keys and values,
    and an internal node adds `node_capacity + 1` child pointers. The bound
    applies to internal nodes, the larger kind, so leaves fit too. It
    doesn't count the allocator's own overhead, and nodes come from the
    default allocator, so they aren't aligned to `bytes`.

    Parameters:
        K: The key type.
        V: The value type.
        bytes: The most bytes a node may take.

    Returns:
        The capacity, at most 65535.

    Constraints:
        A node with 3 keys, the smallest capacity, must fit in `bytes`.

    Examples:

    A `BTreeMap[Int, Int]` whose nodes fit in a 4 KiB page:

    ```mojo
    comptime page_capacity = node_capacity_for_bytes[Int, Int, 4096]()
    print(page_capacity)  # 169
    var numbers = BTreeMap[Int, Int, page_capacity]()
    ```
    """
    comptime smallest = size_of[_InternalNode[K, V, 3]]()
    comptime assert bytes >= smallest, "bytes is too small for a node"
    # Each key adds its key, its value and a child pointer. Padding can make
    # a node with fewer keys bigger by less than that, so this guess is at
    # least the answer, and rarely more than one above it.
    comptime per_key = size_of[K]() + size_of[V]() + size_of[_Raw[NoneType]]()
    comptime guess = min(65535, (bytes - smallest) // per_key + 4)
    return _largest_capacity_within[K, V, bytes, guess]()


def _largest_capacity_within[
    K: AnyType, V: AnyType, bytes: Int, node_capacity: Int
]() -> Int:
    """Returns the largest capacity, `node_capacity` or less, whose internal
    nodes take at most `bytes` bytes."""
    comptime if node_capacity <= 3 or size_of[
        _InternalNode[K, V, node_capacity]
    ]() <= bytes:
        return node_capacity
    else:
        return _largest_capacity_within[K, V, bytes, node_capacity - 1]()


# ===-----------------------------------------------------------------------===#
# BTreeMap
# ===-----------------------------------------------------------------------===#


struct BTreeMap[
    K: Comparable & Movable & Deinitable,
    V: Movable,
    node_capacity: Int = default_node_capacity[K, V](),
](
    Boolable,
    Copyable where conforms_to(K, Copyable) and conforms_to(V, Copyable),
    Defaultable,
    Deinitable where conforms_to(V, Deinitable) else (
        "Use `deinit_with()` to destroy a `BTreeMap` whose values are not"
        " `Deinitable`"
    ),
    Equatable where conforms_to(V, Equatable),
    Iterable,
    Movable,
    Sized,
    Writable where conforms_to(K, Writable) and conforms_to(V, Writable),
):
    """Maps keys to values, keeping the keys in sorted order in a B-tree.

    Parameters:
        K: The key type. Keys are kept in the order of `<`, which must be a
            strict total order; two keys are the same key when neither is
            less than the other.
        V: The value type.
        node_capacity: The most keys a node holds (defaults to
            `default_node_capacity[K, V]()`, between 11 and 31 depending on
            the size of the keys and values). Larger nodes make the tree
            shallower and faster to iterate, at the cost of moving more keys
            on each insertion and removal. Must be at least 3 and less than
            65536.

    Each node is one heap allocation holding up to `node_capacity` keys and
    values. References and iterators into the map borrow it, so the
    compiler rejects code that mutates the map while one is in use.

    Performance:
        Lookup, insertion and removal take O(log n) time. Iterating over the
        whole map takes O(n) time, and a range of k pairs O(log n + k).

    Examples:

    ```mojo
    var ages: BTreeMap[String, Int] = {"bo": 31, "al": 25, "cy": 42}
    ages["al"] += 1
    for name in ages:
        print(name, ages[name])  # al 26, bo 31, cy 42
    ```
    """

    # ===-------------------------------------------------------------------===#
    # Comptime members
    # ===-------------------------------------------------------------------===#

    comptime _N = _Nodes[Self.K, Self.V, Self.node_capacity]
    comptime _Range = _Range[Self.K, Self.V, Self.node_capacity]

    # The key and value iterators return references, which needs `Copyable`
    # elements for now (MSTDL-2390, as for `Dict`).
    comptime _CopyableK = downcast[Self.K, Comparable & Copyable & Deinitable]
    comptime _CopyableV = downcast[Self.V, Copyable]
    comptime _KeyIter[origin: Origin, forward: Bool = True] = _BTreeMapKeyIter[
        Self._CopyableK, Self.V, Self.node_capacity, origin, forward
    ]
    comptime _ValueIter[
        origin: Origin, forward: Bool = True
    ] = _BTreeMapValueIter[
        Self.K, Self._CopyableV, Self.node_capacity, origin, forward
    ]
    comptime _ItemIter[
        origin: Origin, forward: Bool = True
    ] = _BTreeMapItemIter[Self.K, Self.V, Self.node_capacity, origin, forward]

    comptime _Interior[o: Origin] = o._get_owned_interior["nodes"]
    """The origin of references into the nodes of a map with origin `o`. It
    is an interior origin, so mutating the map invalidates them."""

    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self._KeyIter[Self._Interior[iterable_origin]]
    """The type of an iterator over the keys.

    Parameters:
        iterable_mut: Whether the map is mutable (inferred).
        iterable_origin: The origin of the map.
    """

    # ===-------------------------------------------------------------------===#
    # Fields
    # ===-------------------------------------------------------------------===#

    var _root: Optional[Self._N.LeafPtr]
    """The root node; `None` until the first insertion."""
    var _height: Int
    """The height of the root; 0 when it is a leaf."""
    var _len: Int
    """The number of pairs."""

    # ===-------------------------------------------------------------------===#
    # Life cycle methods
    # ===-------------------------------------------------------------------===#

    def __init__(out self):
        """Creates an empty map, without allocating."""
        comptime assert (
            3 <= Self.node_capacity < 65536
        ), "node_capacity must be in [3, 65536)"
        self._root = None
        self._height = 0
        self._len = 0

    def __init__(
        out self,
        var keys: List[Self.K],
        var values: List[Self.V],
        __dict_literal__: NoneType,
    ) where conforms_to(Self.V, Deinitable):
        """Creates a map from a dictionary literal, such as `{1: "a"}`.

        A later pair replaces an earlier one with the same key.

        Args:
            keys: The keys.
            values: The values, one for each key.
            __dict_literal__: `None`. Selects this initializer for
                dictionary literals.

        Preconditions:
            `keys` and `values` have the same length.

        Constraints:
            `V` must be `Deinitable`, since a repeated key's earlier value
            is destroyed.

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {2: "two", 1: "one", 2: "deux"}
        print(numbers)  # {1: one, 2: deux}
        ```
        """
        assert len(keys) == len(values), "need one value for each key"
        self = Self()
        while len(keys) > 0:
            # Pop from the back, keeping the first of duplicate keys last.
            var k = keys.pop()
            var v = values.pop()
            if k not in self:
                _ = self.insert(k^, v^)

    def __init__(
        out self, *, copy: Self
    ) where conforms_to(Self.K, Copyable) and conforms_to(Self.V, Copyable):
        """Creates a copy of a map, node by node.

        Call `copy()` rather than this initializer.

        Args:
            copy: The map to copy.

        Constraints:
            `K` and `V` must be `Copyable`.

        Performance:
            O(n) time, with one allocation per node.

        Examples:

        ```mojo
        var original: BTreeMap[Int, String] = {1: "one"}
        var copied = original.copy()
        copied[2] = "two"
        print(len(original), len(copied))  # 1 2
        ```
        """
        self = Self()
        if case .some(root) = copy._root:
            self._root = Self._N.clone(root, copy._height)
        self._height = copy._height
        self._len = copy._len

    def __deinit__(deinit self) where conforms_to(Self.V, Deinitable):
        """Destroys every pair and frees the nodes.

        Constraints:
            `V` must be `Deinitable`; otherwise, use `deinit_with()`.
        """
        if case .some(root) = self._root:
            Self._N.destroy(root, self._height)

    def deinit_with(
        deinit self, destroy_func: Some[def(var Self.K, var Self.V)], /
    ):
        """Destroys the map, handing each pair to `destroy_func` in key order.

        Use this to destroy a map whose values are not `Deinitable`.

        Args:
            destroy_func: Called once for each pair, to take ownership of it.

        Examples:

        ```mojo
        def show(var key: Int, var value: String):
            print(key, value)  # 1 one, 2 two

        var numbers: BTreeMap[Int, String] = {2: "two", 1: "one"}
        numbers^.deinit_with(show)
        ```
        """
        if case .some(root) = self._root:
            Self._N.destroy_with(root, self._height, destroy_func)

    # ===-------------------------------------------------------------------===#
    # Operator dunders
    # ===-------------------------------------------------------------------===#

    def __getitem__(
        ref self, key: Self.K
    ) raises BTreeMapKeyError[Self.K] -> ref[
        origin_of(self)._get_owned_interior["nodes"]
    ] Self.V:
        """Returns the value of `key`.

        Args:
            key: The key to look up.

        Returns:
            A reference to the value, mutable when the map is.

        Raises:
            BTreeMapKeyError: If the key isn't in the map.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var counts: BTreeMap[String, Int] = {"a": 1}
        counts["a"] += 1
        print(counts["a"])  # 2
        ```
        """
        guard case .some(kv) = self._find(key) else:
            raise BTreeMapKeyError[Self.K]()
        return Self._N.val(
            kv.node, kv.idx
        )._get_ref_with_unsafe_interior_origin["nodes", origin_of(self)]()

    def __setitem__(
        mut self, var key: Self.K, var value: Self.V
    ) where conforms_to(Self.V, Deinitable):
        """Sets the value of `key`, replacing any value it had.

        Args:
            key: The key.
            value: The value.

        Constraints:
            `V` must be `Deinitable`, since the value it replaces is
            destroyed. Use `insert()` to get that value back instead.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var numbers = BTreeMap[Int, String]()
        numbers[1] = "one"
        numbers[1] = "uno"
        print(numbers)  # {1: uno}
        ```
        """
        _ = self.insert(key^, value^)

    def __iter__(ref self) -> Self.IteratorType[origin_of(self)]:
        """Returns an iterator over the keys, in order.

        Returns:
            An iterator over the keys.

        Constraints:
            `K` must be `Copyable`; otherwise, use `items()`.

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {2: "two", 1: "one"}
        for key in numbers:
            print(key)  # 1, 2
        ```
        """
        comptime assert conforms_to(
            Self.K, Copyable
        ), "iterating over keys requires `Copyable` keys; use `items()`"
        return {self._key_range(), self._anchor()}

    def __contains__(self, key: Self.K) -> Bool:
        """Returns whether `key` is in the map.

        Args:
            key: The key to look for.

        Returns:
            `True` if the map has the key.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {1: "one"}
        print(1 in numbers, 2 in numbers)  # True False
        ```
        """
        return Bool(self._find(key))

    def __eq__(self, other: Self) -> Bool where conforms_to(Self.V, Equatable):
        """Returns whether two maps have the same pairs.

        Args:
            other: The map to compare with.

        Returns:
            `True` if the maps have the same keys, with equal values.

        Constraints:
            `V` must be `Equatable`.

        Performance:
            O(n).

        Examples:

        ```mojo
        var a: BTreeMap[Int, String] = {1: "one", 2: "two"}
        var b: BTreeMap[Int, String] = {2: "two", 1: "one"}
        print(a == b)  # True
        ```
        """
        if len(self) != len(other):
            return False
        var a = self._full_range()
        var b = other._full_range()
        while not a.is_empty():
            var x = a.next()
            var y = b.next()
            ref xk = Self._N.key(x.node, x.idx)[]
            ref yk = Self._N.key(y.node, y.idx)[]
            if xk < yk or yk < xk:
                return False
            if Self._N.val(x.node, x.idx)[] != Self._N.val(y.node, y.idx)[]:
                return False
        return True

    # ===-------------------------------------------------------------------===#
    # Trait implementations
    # ===-------------------------------------------------------------------===#

    @inline(.always)
    def __bool__(self) -> Bool:
        """Returns whether the map has any pairs.

        Returns:
            `True` if the map isn't empty.
        """
        return self._len > 0

    @inline(.always)
    def __len__(self) -> Int:
        """Returns the number of pairs.

        Returns:
            The number of pairs.
        """
        return self._len

    def write_to(
        self, mut writer: Some[Writer]
    ) where conforms_to(Self.K, Writable) and conforms_to(Self.V, Writable):
        """Writes the map to `writer`, as `{k1: v1, k2: v2}`.

        Args:
            writer: The writer to write to.

        Constraints:
            `K` and `V` must be `Writable`.

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {2: "two", 1: "one"}
        print(numbers)  # {1: one, 2: two}
        ```
        """
        self._write_body[fmt.write_to[Self.K], fmt.write_to[Self.V]](writer)

    def write_repr_to(
        self, mut writer: Some[Writer]
    ) where conforms_to(Self.K, Writable) and conforms_to(Self.V, Writable):
        """Writes the map's representation to `writer`.

        Args:
            writer: The writer to write to.

        Constraints:
            `K` and `V` must be `Writable`.

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {1: "one"}
        print(repr(numbers))  # BTreeMap({Int(1): 'one'})
        ```
        """
        writer.write("BTreeMap(")
        self._write_body[fmt.write_repr_to[Self.K], fmt.write_repr_to[Self.V]](
            writer
        )
        writer.write(")")

    def _write_body[
        f_key: def(Self.K, mut Some[Writer]) thin,
        f_val: def(Self.V, mut Some[Writer]) thin,
    ](self, mut writer: Some[Writer]):
        writer.write("{")
        var r = self._full_range()
        var first = True
        while not r.is_empty():
            var kv = r.next()
            if not first:
                writer.write(", ")
            first = False
            f_key(Self._N.key(kv.node, kv.idx)[], writer)
            writer.write(": ")
            f_val(Self._N.val(kv.node, kv.idx)[], writer)
        writer.write("}")

    # ===-------------------------------------------------------------------===#
    # Lookup
    # ===-------------------------------------------------------------------===#

    def get(
        self, key: Self.K
    ) -> Optional[Self.V] where conforms_to(Self.V, Copyable):
        """Returns a copy of the value of `key`, if it's in the map.

        Args:
            key: The key to look up.

        Returns:
            A copy of the value, or `None`.

        Constraints:
            `V` must be `Copyable`.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {1: "one"}
        print(numbers.get(1).or_else("?"))  # one
        print(numbers.get(2).or_else("?"))  # ?
        ```
        """
        if case .some(kv) = self._find(key):
            return Self._N.val(kv.node, kv.idx)[].copy()
        return None

    def get(
        self, key: Self.K, var default: Self.V
    ) -> Self.V where conforms_to(Self.V, Copyable & Deinitable):
        """Returns a copy of the value of `key`, or `default`.

        Args:
            key: The key to look up.
            default: The value to return if the key isn't in the map.

        Returns:
            A copy of the value, or `default`.

        Constraints:
            `V` must be `Copyable` and `Deinitable`.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {1: "one"}
        print(numbers.get(2, "?"))  # ?
        ```
        """
        if case .some(kv) = self._find(key):
            return Self._N.val(kv.node, kv.idx)[].copy()
        return default^

    def get_ptr(
        ref self, key: Self.K
    ) -> Optional[
        Pointer[Self.V, origin_of(self)._get_owned_interior["nodes"]]
    ]:
        """Returns a pointer to the value of `key`, if it's in the map.

        Unlike `key in map` followed by `map[key]`, this looks the key up
        once, and unlike `get()`, it doesn't copy the value.

        Args:
            key: The key to look up.

        Returns:
            A pointer to the value, or `None`.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var counts: BTreeMap[String, Int] = {"a": 1}
        if case .some(count) = counts.get_ptr("a"):
            count[] += 1
        print(counts["a"])  # 2
        ```
        """
        if case .some(kv) = self._find(key):
            return Pointer(
                to=Self._N.val(
                    kv.node, kv.idx
                )._get_ref_with_unsafe_interior_origin[
                    "nodes", origin_of(self)
                ]()
            )
        return None

    def first(
        ref self,
    ) -> Optional[
        BTreeMapItem[Self.K, Self.V, Self._Interior[origin_of(self)]]
    ]:
        """Returns the pair with the smallest key, if any.

        Returns:
            A view of the first pair, or `None` if the map is empty.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {2: "two", 1: "one"}
        if case .some(item) = numbers.first():
            print(item.key(), item.value())  # 1 one
        ```
        """
        guard case .some(root) = self._root_if_nonempty() else:
            return None
        var leaf = Self._N.first_leaf_edge(root, self._height)
        return Self._item[Self._Interior[origin_of(self)]](
            Self._N.Handle(leaf, 0, 0)
        )

    def last(
        ref self,
    ) -> Optional[
        BTreeMapItem[Self.K, Self.V, Self._Interior[origin_of(self)]]
    ]:
        """Returns the pair with the largest key, if any.

        Returns:
            A view of the last pair, or `None` if the map is empty.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {2: "two", 1: "one"}
        if case .some(item) = numbers.last():
            print(item.key(), item.value())  # 2 two
        ```
        """
        guard case .some(root) = self._root_if_nonempty() else:
            return None
        var leaf = Self._N.last_leaf_edge(root, self._height)
        return Self._item[Self._Interior[origin_of(self)]](
            Self._N.Handle(leaf, 0, Self._N.len(leaf) - 1)
        )

    # ===-------------------------------------------------------------------===#
    # Insertion
    # ===-------------------------------------------------------------------===#

    def insert(
        mut self, var key: Self.K, var value: Self.V
    ) -> Optional[Self.V]:
        """Sets the value of `key`, and returns the value it replaces.

        If the key is already in the map, the map keeps its key and drops
        `key`.

        Args:
            key: The key.
            value: The value.

        Returns:
            The key's previous value, or `None` if it wasn't in the map.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var numbers = BTreeMap[Int, String]()
        print(numbers.insert(1, "one").or_else("none"))  # none
        print(numbers.insert(1, "uno").or_else("none"))  # one
        ```
        """
        var leaf: Self._N.LeafPtr
        var idx: Int
        if case .some(root) = self._root:
            var found, pos = self._search(root, key)
            if found:
                var slot = Self._N.val(pos.node, pos.idx)
                # SAFETY: The slot holds the key's value, which is taken out
                # and replaced at once.
                var old = slot.unsafe_take_pointee()
                slot.unsafe_write(value^)
                return old^
            leaf = pos.node
            idx = pos.idx
        else:
            leaf = Self._N.new_leaf()
            self._root = leaf
            self._height = 0
            idx = 0
        _ = self._insert_at(leaf, idx, key^, value^)
        return None

    def setdefault(
        mut self, var key: Self.K, var default: Self.V
    ) -> ref[
        origin_of(self)._get_owned_interior["nodes"]
    ] Self.V where conforms_to(Self.V, Deinitable):
        """Returns the value of `key`, inserting `default` first if the key
        isn't in the map.

        Args:
            key: The key.
            default: The value to insert if the key isn't in the map.

        Returns:
            A reference to the key's value.

        Constraints:
            `V` must be `Deinitable`, since an unused `default` is destroyed.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var counts = BTreeMap[String, Int]()
        for word in ["b", "a", "b"]:
            counts.setdefault(word, 0) += 1
        print(counts)  # {a: 1, b: 2}
        ```
        """
        var slot: _Raw[Self.V]
        if case .some(root) = self._root:
            var found, pos = self._search(root, key)
            if found:
                slot = Self._N.val(pos.node, pos.idx)
            else:
                slot = self._insert_at(pos.node, pos.idx, key^, default^)
        else:
            var leaf = Self._N.new_leaf()
            self._root = leaf
            self._height = 0
            slot = self._insert_at(leaf, 0, key^, default^)
        return slot._get_ref_with_unsafe_interior_origin[
            "nodes", origin_of(self)
        ]()

    def update(
        mut self, other: Self
    ) where conforms_to(Self.K, Copyable) and conforms_to(
        Self.V, Copyable & Deinitable
    ):
        """Copies every pair of `other` into this map, replacing the values
        of keys it already has.

        Args:
            other: The map to copy pairs from.

        Constraints:
            `K` must be `Copyable`, and `V` must be `Copyable` and
            `Deinitable`.

        Performance:
            O(m log(n + m)), where m is the length of `other`.

        Examples:

        ```mojo
        var a: BTreeMap[Int, String] = {1: "one", 2: "two"}
        var b: BTreeMap[Int, String] = {2: "deux", 3: "trois"}
        a.update(b)
        print(a)  # {1: one, 2: deux, 3: trois}
        ```
        """
        var r = other._full_range()
        while not r.is_empty():
            var kv = r.next()
            self[Self._N.key(kv.node, kv.idx)[].copy()] = Self._N.val(
                kv.node, kv.idx
            )[].copy()

    # ===-------------------------------------------------------------------===#
    # Removal
    # ===-------------------------------------------------------------------===#

    def remove(mut self, key: Self.K) -> Optional[Self.V]:
        """Removes `key` from the map and returns its value, if it was there.

        Args:
            key: The key to remove.

        Returns:
            The key's value, or `None` if it wasn't in the map.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {1: "one"}
        print(numbers.remove(1).or_else("none"))  # one
        print(numbers.remove(1).or_else("none"))  # none
        ```
        """
        if case .some(kv) = self._find(key):
            _, var v = self._remove_kv(kv)
            return v^
        return None

    def pop(mut self, key: Self.K) raises BTreeMapKeyError[Self.K] -> Self.V:
        """Removes `key` from the map and returns its value.

        Args:
            key: The key to remove.

        Returns:
            The key's value.

        Raises:
            BTreeMapKeyError: If the key isn't in the map.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {1: "one"}
        print(numbers.pop(1))  # one
        try:
            _ = numbers.pop(1)
        except:
            print("gone")  # gone
        ```
        """
        guard case .some(kv) = self._find(key) else:
            raise BTreeMapKeyError[Self.K]()
        _, var v = self._remove_kv(kv)
        return v^

    def pop(
        mut self, key: Self.K, var default: Self.V
    ) -> Self.V where conforms_to(Self.V, Deinitable):
        """Removes `key` from the map and returns its value, or `default` if
        it wasn't there.

        Args:
            key: The key to remove.
            default: The value to return if the key isn't in the map.

        Returns:
            The key's value, or `default`.

        Constraints:
            `V` must be `Deinitable`, since an unused `default` is destroyed.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {1: "one"}
        print(numbers.pop(2, "none"))  # none
        ```
        """
        if case .some(kv) = self._find(key):
            _, var v = self._remove_kv(kv)
            return v^
        return default^

    def pop_first(mut self) -> Optional[Tuple[Self.K, Self.V]]:
        """Removes and returns the pair with the smallest key, if any.

        Returns:
            The first pair, or `None` if the map is empty.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {2: "two", 1: "one"}
        while case .some((key, value)) = numbers.pop_first():
            print(key, value)  # 1 one, 2 two
        ```
        """
        guard case .some(root) = self._root_if_nonempty() else:
            return None
        var leaf = Self._N.first_leaf_edge(root, self._height)
        return self._remove_kv(Self._N.Handle(leaf, 0, 0))

    def pop_last(mut self) -> Optional[Tuple[Self.K, Self.V]]:
        """Removes and returns the pair with the largest key, if any.

        Returns:
            The last pair, or `None` if the map is empty.

        Performance:
            O(log n).

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {2: "two", 1: "one"}
        while case .some((key, value)) = numbers.pop_last():
            print(key, value)  # 2 two, 1 one
        ```
        """
        guard case .some(root) = self._root_if_nonempty() else:
            return None
        var leaf = Self._N.last_leaf_edge(root, self._height)
        return self._remove_kv(Self._N.Handle(leaf, 0, Self._N.len(leaf) - 1))

    def clear(mut self) where conforms_to(Self.V, Deinitable):
        """Removes every pair, and frees every node.

        Constraints:
            `V` must be `Deinitable`, since every pair is destroyed.

        Performance:
            O(n).

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {1: "one", 2: "two"}
        numbers.clear()
        print(len(numbers))  # 0
        ```
        """
        if case .some(root) = self._root:
            Self._N.destroy(root, self._height)
        self._root = None
        self._height = 0
        self._len = 0

    # ===-------------------------------------------------------------------===#
    # Iteration
    # ===-------------------------------------------------------------------===#

    def keys(
        ref self,
    ) -> Self._KeyIter[Self._Interior[origin_of(self)]] where conforms_to(
        Self.K, Copyable
    ):
        """Returns an iterator over the keys, in order.

        Returns:
            An iterator over the keys. Reverse it with `reversed()` to
            iterate from the largest key.

        Constraints:
            `K` must be `Copyable`.

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {1: "one", 2: "two"}
        for key in reversed(numbers.keys()):
            print(key)  # 2, 1
        ```
        """
        return {self._key_range(), self._anchor()}

    def values(
        ref self,
    ) -> Self._ValueIter[Self._Interior[origin_of(self)]] where conforms_to(
        Self.V, Copyable
    ):
        """Returns an iterator over the values, in key order.

        Returns:
            An iterator over the values, which are mutable when the map is.

        Constraints:
            `V` must be `Copyable`.

        Examples:

        ```mojo
        var counts: BTreeMap[String, Int] = {"a": 1, "b": 2}
        for ref count in counts.values():
            count *= 10
        print(counts)  # {a: 10, b: 20}
        ```
        """
        return {
            rebind[_Range[Self.K, Self._CopyableV, Self.node_capacity]](
                self._full_range()
            ),
            self._anchor(),
        }

    def items(
        ref self,
    ) -> Self._ItemIter[Self._Interior[origin_of(self)]]:
        """Returns an iterator over the pairs, in key order.

        Returns:
            An iterator of `BTreeMapItem`s.

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {2: "two", 1: "one"}
        for item in numbers.items():
            print(item.key(), item.value())  # 1 one, 2 two
        ```
        """
        return {self._full_range(), self._anchor()}

    def range(
        ref self,
        start: Self.K,
        end: Self.K,
        *,
        start_inclusive: Bool = True,
        end_inclusive: Bool = False,
    ) -> Self._ItemIter[Self._Interior[origin_of(self)]]:
        """Returns an iterator over the pairs with keys between `start` and
        `end`, by default `start <= key < end`.

        Args:
            start: The lower bound.
            end: The upper bound.
            start_inclusive: Whether to include `start` (defaults to `True`).
            end_inclusive: Whether to include `end` (defaults to `False`).

        Returns:
            An iterator over the pairs in the range, in key order. It's empty
            if the range is.

        Performance:
            O(log n) to start, then O(1) amortized for each pair.

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {1: "a", 2: "b", 3: "c", 4: "d"}
        for item in numbers.range(2, 4):
            print(item.key())  # 2, 3
        for item in numbers.range(2, 4, end_inclusive=True):
            print(item.key())  # 2, 3, 4
        ```
        """
        if end < start or (
            not (start < end) and not (start_inclusive and end_inclusive)
        ):
            return {Self._Range.empty(), self._anchor()}
        guard case .some(root) = self._root else:
            return {Self._Range.empty(), self._anchor()}
        var front, front_idx = self._leaf_edge_at(root, start, start_inclusive)
        var back, back_idx = self._leaf_edge_at(root, end, not end_inclusive)
        return {
            Self._Range(front, front_idx, back, back_idx, -1),
            self._anchor(),
        }

    def range_from(
        ref self, start: Self.K, *, inclusive: Bool = True
    ) -> Self._ItemIter[Self._Interior[origin_of(self)]]:
        """Returns an iterator over the pairs with keys from `start` on.

        Its first pair has the smallest key at least `start` (or greater
        than `start`, when not `inclusive`).

        Args:
            start: The lower bound.
            inclusive: Whether to include `start` (defaults to `True`).

        Returns:
            An iterator over the pairs with `key >= start` (or `>`).

        Performance:
            O(log n) to start, then O(1) amortized for each pair.

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {10: "a", 20: "b", 30: "c"}
        for item in numbers.range_from(15):
            print(item.key())  # 20, 30
        ```
        """
        guard case .some(root) = self._root else:
            return {Self._Range.empty(), self._anchor()}
        var front, front_idx = self._leaf_edge_at(root, start, inclusive)
        var back = Self._N.last_leaf_edge(root, self._height)
        return {
            Self._Range(front, front_idx, back, Self._N.len(back), -1),
            self._anchor(),
        }

    def range_to(
        ref self, end: Self.K, *, inclusive: Bool = False
    ) -> Self._ItemIter[Self._Interior[origin_of(self)]]:
        """Returns an iterator over the pairs with keys up to `end`.

        Reverse it to find the largest keys below a bound.

        Args:
            end: The upper bound.
            inclusive: Whether to include `end` (defaults to `False`).

        Returns:
            An iterator over the pairs with `key < end` (or `<=`).

        Performance:
            O(log n) to start, then O(1) amortized for each pair.

        Examples:

        ```mojo
        var numbers: BTreeMap[Int, String] = {10: "a", 20: "b", 30: "c"}
        for item in reversed(numbers.range_to(25)):
            print(item.key())  # 20, 10
        ```
        """
        guard case .some(root) = self._root else:
            return {Self._Range.empty(), self._anchor()}
        var front = Self._N.first_leaf_edge(root, self._height)
        var back, back_idx = self._leaf_edge_at(root, end, not inclusive)
        return {Self._Range(front, 0, back, back_idx, -1), self._anchor()}

    # ===-------------------------------------------------------------------===#
    # Internals
    # ===-------------------------------------------------------------------===#

    @staticmethod
    @inline(.always)
    def _item[
        mut: Bool, //, origin: Origin[mut=mut]
    ](kv: _Handle[Self.K, Self.V, Self.node_capacity]) -> BTreeMapItem[
        Self.K, Self.V, origin
    ]:
        # SAFETY: The caller holds a borrow of the map's nodes with `origin`,
        # which is mutable only when the map is.
        return {
            Self._N.key(kv.node, kv.idx),
            Self._N.val(kv.node, kv.idx)
            .unsafe_mut_cast[mut]()
            .unsafe_origin_cast[origin](),
        }

    @inline(.always)
    def _search(
        self, root: Self._N.LeafPtr, key: Self.K
    ) -> Tuple[Bool, Self._N.Handle]:
        """Finds `key`: either its pair, or the leaf edge where it belongs."""
        var node = root
        var height = self._height
        while True:
            var found, idx = Self._N.search_node(node, key)
            if found or height == 0:
                return (found, Self._N.Handle(node, height, idx))
            node = Self._N.child(node, idx)
            height -= 1

    @inline(.always)
    def _root_if_nonempty(self) -> Optional[Self._N.LeafPtr]:
        """Returns the root, or `None` if the map has no pairs.

        A map whose pairs were all removed keeps an empty root leaf, so
        `_root` alone doesn't say whether the map is empty.
        """
        if self._len == 0:
            return None
        return self._root

    @inline(.always)
    def _find(self, key: Self.K) -> Optional[Self._N.Handle]:
        """Finds the pair with key `key`, if any."""
        if case .some(root) = self._root:
            var found, pos = self._search(root, key)
            if found:
                return pos
        return None

    @inline(.always)
    def _anchor(
        ref self,
    ) -> Pointer[NoneType, Self._Interior[origin_of(self)]]:
        """Returns a pointer that borrows the map's nodes, for iterators."""
        # SAFETY: The pointer is never dereferenced; it only carries the
        # interior origin, which a mutation of the map invalidates.
        return (
            Pointer(to=self)
            .unsafe_bitcast[NoneType]()
            .unsafe_origin_cast[Self._Interior[origin_of(self)]]()
        )

    @inline(.always)
    def _key_range(self) -> _Range[Self._CopyableK, Self.V, Self.node_capacity]:
        return rebind[_Range[Self._CopyableK, Self.V, Self.node_capacity]](
            self._full_range()
        )

    def _full_range(self) -> Self._Range:
        guard case .some(root) = self._root else:
            return Self._Range.empty()
        var first = Self._N.first_leaf_edge(root, self._height)
        var last = Self._N.last_leaf_edge(root, self._height)
        return Self._Range(first, 0, last, Self._N.len(last), self._len)

    def _leaf_edge_at(
        self, root: Self._N.LeafPtr, bound: Self.K, before: Bool
    ) -> Tuple[Self._N.LeafPtr, Int]:
        """Returns the leaf edge just before the first key `>= bound` (if
        `before`) or `> bound` (if not)."""
        var node = root
        var height = self._height
        while True:
            var n = Self._N.len(node)
            var keys = Self._N.keys(node)
            var i = 0
            # SAFETY: Keys `0..n` are initialized.
            if before:
                while i < n and keys[unsafe_offset=i] < bound:
                    i += 1
            else:
                while i < n and not (bound < keys[unsafe_offset=i]):
                    i += 1
            if height == 0:
                return (node, i)
            node = Self._N.child(node, i)
            height -= 1

    def _insert_at(
        mut self,
        leaf: Self._N.LeafPtr,
        idx: Int,
        var key: Self.K,
        var value: Self.V,
    ) -> _Raw[Self.V]:
        """Inserts a pair at edge `idx` of `leaf`, splitting nodes up the
        tree as needed, and returns where the value ended up."""
        self._len += 1
        if Self._N.len(leaf) < Self.node_capacity:
            Self._N.leaf_insert_fit(leaf, idx, key^, value^)
            return Self._N.val(leaf, idx)

        var middle, go_right, at = Self._N.splitpoint(idx)
        var right = Self._N.new_leaf()
        var up = Self._N.split_leaf(leaf, right, middle)
        var target = right if go_right else leaf
        Self._N.leaf_insert_fit(target, at, key^, value^)
        var slot = Self._N.val(target, at)

        # Insert the middle pair, and the new right half after it, into the
        # parent, splitting it in turn if it is full.
        var left = leaf
        var height = 0
        var k, v = up^
        while True:
            guard case .some(parent) = Self._N.parent(left) else:
                var new_root = Self._N.new_internal()
                var root_leaf = Self._N.leaf(new_root)
                # SAFETY: A new node's slots are all free, with room for one
                # pair and two edges.
                Self._N.key(root_leaf, 0).unsafe_write(k^)
                Self._N.val(root_leaf, 0).unsafe_write(v^)
                Self._N.set_len(root_leaf, 1)
                var edges = Self._N.edges(new_root)
                edges.unsafe_offset(0).write(left)
                edges.unsafe_offset(1).write(right)
                Self._N.correct_parent_links(new_root, 0, 2)
                self._root = root_leaf
                self._height = height + 1
                return slot
            var pidx = Int(left[].parent_idx)
            if Self._N.len(Self._N.leaf(parent)) < Self.node_capacity:
                Self._N.internal_insert_fit(parent, pidx, k^, v^, right)
                return slot
            var pmiddle, pgo_right, pat = Self._N.splitpoint(pidx)
            var pright = Self._N.new_internal()
            var pup = Self._N.split_internal(parent, pright, pmiddle)
            Self._N.internal_insert_fit(
                pright if pgo_right else parent, pat, k^, v^, right
            )
            left = Self._N.leaf(parent)
            right = Self._N.leaf(pright)
            k, v = pup^
            height += 1

    def _remove_kv(mut self, kv: Self._N.Handle) -> Tuple[Self.K, Self.V]:
        """Removes the pair at `kv`, rebalancing the tree."""
        var leaf = kv.node
        var idx = kv.idx
        if kv.height > 0:
            # Swap the pair with its predecessor, which is in a leaf, and
            # remove it from there.
            leaf = Self._N.last_leaf_edge(
                Self._N.child(kv.node, kv.idx), kv.height - 1
            )
            idx = Self._N.len(leaf) - 1
            Self._N.key(kv.node, kv.idx).swap_pointees(Self._N.key(leaf, idx))
            Self._N.val(kv.node, kv.idx).swap_pointees(Self._N.val(leaf, idx))
        var pair = Self._N.leaf_remove(leaf, idx)
        self._len -= 1
        if Self._N.len(leaf) < Self._N.min_len:
            self._fix_underfull(leaf)
        return pair^

    def _fix_underfull(mut self, var node: Self._N.LeafPtr):
        """Restores the invariants after `node`, a leaf, lost a pair.

        An underfull node steals pairs from a sibling, or merges with it,
        which takes a pair from the parent; that may leave the parent
        underfull in turn.
        """
        var height = 0
        while True:
            var n = Self._N.len(node)
            if n >= Self._N.min_len:
                return
            guard case .some(parent) = Self._N.parent(node) else:
                if n == 0 and height > 0:
                    # The root has a single child left: drop a level.
                    var child = Self._N.child(node, 0)
                    Self._N.set_parent(child, None)
                    Self._N.free_internal(Self._N.internal(node))
                    self._root = child
                    self._height -= 1
                return
            var pidx = Int(node[].parent_idx)
            var pleaf = Self._N.leaf(parent)
            if pidx > 0:
                var left = Self._N.child(pleaf, pidx - 1)
                if Self._N.len(left) + 1 + n <= Self.node_capacity:
                    Self._N.merge(parent, pidx - 1, height)
                else:
                    Self._N.steal_left(
                        parent, pidx - 1, height, Self._N.min_len - n
                    )
                    return
            else:
                var right = Self._N.child(pleaf, 1)
                if n + 1 + Self._N.len(right) <= Self.node_capacity:
                    Self._N.merge(parent, 0, height)
                else:
                    Self._N.steal_right(parent, 0, height, Self._N.min_len - n)
                    return
            node = pleaf
            height += 1

    def _validate(self) raises:
        """Checks the tree's invariants, raising if one is broken. For tests."""
        guard case .some(root) = self._root else:
            if self._len != 0 or self._height != 0:
                raise Error("empty map with len or height")
            return
        if Self._N.parent(root):
            raise Error("root has a parent")
        var count = self._validate_node(root, self._height, None, None, True)
        if count != self._len:
            raise Error(t"len is {self._len} but the tree has {count} pairs")

    def _validate_node(
        self,
        node: Self._N.LeafPtr,
        height: Int,
        lo: Optional[_Raw[Self.K]],
        hi: Optional[_Raw[Self.K]],
        is_root: Bool,
    ) raises -> Int:
        var n = Self._N.len(node)
        if n > Self.node_capacity:
            raise Error(t"node over capacity: {n}")
        if not is_root and n < Self._N.min_len:
            raise Error(t"node underfull: {n}")
        if is_root and height > 0 and n == 0:
            raise Error("empty internal root")
        for i in range(n):
            ref k = Self._N.key(node, i)[]
            if i > 0 and not (Self._N.key(node, i - 1)[] < k):
                raise Error(t"keys out of order at index {i}")
            if case .some(l) = lo:
                if not (l[] < k):
                    raise Error("key below its subtree's bound")
            if case .some(h) = hi:
                if not (k < h[]):
                    raise Error("key above its subtree's bound")
        if height == 0:
            return n
        var count = n
        var inode = Self._N.internal(node)
        for i in range(n + 1):
            var child = Self._N.child(node, i)
            guard case .some(p) = Self._N.parent(child) else:
                raise Error(t"child {i} without parent")
            if p != inode or Int(child[].parent_idx) != i:
                raise Error(t"bad parent link at child {i}")
            var clo = lo if i == 0 else Optional(Self._N.key(node, i - 1))
            var chi = hi if i == n else Optional(Self._N.key(node, i))
            count += self._validate_node(child, height - 1, clo, chi, False)
        return count
