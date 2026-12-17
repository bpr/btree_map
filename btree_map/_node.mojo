"""Implements the unsafe node layer of `BTreeMap`.

The design follows Rust's `alloc::collections::btree::node`. A tree is a set
of heap-allocated nodes linked by untracked pointers:

- A leaf node holds up to `node_capacity` keys and `node_capacity` values,
  inline, plus a pointer to its parent and its index among the parent's
  edges.
- An internal node is a leaf node followed by `node_capacity + 1` edges (child
  pointers). Its first field is the leaf part, so a pointer to an internal
  node can be used as a pointer to a leaf node and back.

A node doesn't record whether it is a leaf: the height of the subtree it
roots does, and every caller tracks it while walking the tree. All leaves
are at height 0.

Every function here is unsafe: it trusts its caller to pass live nodes of
the right kind and indices in bounds, and it moves values in and out of
memory that the origin system doesn't track. The `# SAFETY:` comments below
cite these invariants, which `BTreeMap` in `btree_map.mojo` upholds:

- Every node but the root holds between `min_len` and `node_capacity` keys.
  The root holds at least one key unless it is a leaf.
- Keys `0..len` and values `0..len` of a node are initialized; the rest are
  not. Edges `0..len+1` of an internal node are initialized.
- `parent(edge(n, i))` is `n` and `edge(n, i)[].parent_idx` is `i`.
- A node is an `_InternalNode` if and only if the height of its subtree is
  greater than 0.

Each operation's preconditions are checked with `debug_assert`, so building
with `-D ASSERT=all` checks them at run time.
"""

from std.memory import (
    Layout,
    ThinAllocation,
    alloc,
    dealloc,
    unsafe_destroy_n,
    unsafe_uninit_copy_n,
    unsafe_uninit_move_n,
)
from std.os import abort

comptime _Raw[T: AnyType] = Pointer[T, MutUntrackedOrigin]
"""Points to a value that the origin system doesn't track.

Parameters:
    T: The type of the value.
"""


struct _LeafNode[K: AnyType, V: AnyType, node_capacity: Int](
    not Deinitable, not Movable
):
    """Holds the part of a node that both leaves and internal nodes have.

    Nodes live on the heap and are only ever handled through pointers: they
    are never constructed, moved or destroyed as values.

    Parameters:
        K: The key type.
        V: The value type.
        node_capacity: The most keys a node holds.
    """

    var parent: Optional[_Raw[NoneType]]
    """The parent node (an `_InternalNode`), or `None` at the root.

    Untyped: an `Optional` of a pointer to a recursive node type crashes the
    compiler when it is used from another module (Mojo 1.4.0.dev2026121205).
    Use `_Nodes.parent()` and `_Nodes.set_parent()`.
    """
    var parent_idx: UInt16
    """The index of this node among its parent's edges, if it has a parent."""
    var len: UInt16
    """The number of keys (and values) in the node."""
    var keys: Array[Self.K, Self.node_capacity]
    """The keys, in order; only the first `len` are initialized."""
    var vals: Array[Self.V, Self.node_capacity]
    """The values; only the first `len` are initialized."""


struct _InternalNode[K: AnyType, V: AnyType, node_capacity: Int](
    not Deinitable, not Movable
):
    """Holds a node with children.

    `data` comes first, so that a pointer to an `_InternalNode` is also a
    pointer to its `_LeafNode`.

    Parameters:
        K: The key type.
        V: The value type.
        node_capacity: The most keys a node holds.
    """

    var data: _LeafNode[Self.K, Self.V, Self.node_capacity]
    """The keys and values."""
    var edges: Array[
        _Raw[_LeafNode[Self.K, Self.V, Self.node_capacity]],
        Self.node_capacity + 1,
    ]
    """The children; only the first `data.len + 1` are initialized."""


@fieldwise_init
struct _Handle[K: AnyType, V: AnyType, node_capacity: Int](
    TrivialRegisterPassable
):
    """Identifies a position in the tree: a key-value pair or an edge of
    `node`, whose subtree has height `height`.

    Parameters:
        K: The key type.
        V: The value type.
        node_capacity: The most keys a node holds.
    """

    var node: _Raw[_LeafNode[Self.K, Self.V, Self.node_capacity]]
    """The node."""
    var height: Int
    """The height of the subtree that `node` roots."""
    var idx: Int
    """The index of the pair or edge in `node`."""


struct _Nodes[
    K: Comparable & Movable & Deinitable, V: Movable, node_capacity: Int
]:
    """Groups the operations on nodes, as static methods.

    Parameters:
        K: The key type.
        V: The value type.
        node_capacity: The most keys a node holds.
    """

    comptime Leaf = _LeafNode[Self.K, Self.V, Self.node_capacity]
    """A leaf node."""
    comptime Internal = _InternalNode[Self.K, Self.V, Self.node_capacity]
    """An internal node."""
    comptime LeafPtr = _Raw[Self.Leaf]
    """A pointer to a node of either kind."""
    comptime InternalPtr = _Raw[Self.Internal]
    """A pointer to an internal node."""
    comptime Handle = _Handle[Self.K, Self.V, Self.node_capacity]
    """A position in the tree."""

    comptime min_len = (Self.node_capacity - 1) // 2
    """The fewest keys a node other than the root may hold."""

    # ===------------------------------------------------------------------===#
    # Allocation
    # ===------------------------------------------------------------------===#

    @staticmethod
    def new_leaf() -> Self.LeafPtr:
        """Allocates an empty leaf with no parent."""
        # SAFETY: `free_leaf` frees the node with the same layout. The fields
        # written here are trivial, so writing over uninitialized memory
        # destroys nothing.
        var node = alloc(Layout[Self.Leaf].single()).unsafe_leak()
        node[].parent = None
        node[].parent_idx = 0
        node[].len = 0
        return node

    @staticmethod
    def new_internal() -> Self.InternalPtr:
        """Allocates an empty internal node with no parent."""
        # SAFETY: As in `new_leaf`, with `free_internal`.
        var node = alloc(Layout[Self.Internal].single()).unsafe_leak()
        node[].data.parent = None
        node[].data.parent_idx = 0
        node[].data.len = 0
        return node

    @staticmethod
    def free_leaf(node: Self.LeafPtr):
        """Frees a leaf node's memory without destroying its contents."""
        # SAFETY: `node` came from `new_leaf`, with this layout, and the
        # caller has moved its pairs out or destroyed them.
        dealloc(
            ThinAllocation(unsafe_owned_ptr=node).unsafe_with_layout(
                Layout[Self.Leaf].single()
            )
        )

    @staticmethod
    def free_internal(node: Self.InternalPtr):
        """Frees an internal node's memory without destroying its contents."""
        # SAFETY: As in `free_leaf`, for a node from `new_internal`.
        dealloc(
            ThinAllocation(unsafe_owned_ptr=node).unsafe_with_layout(
                Layout[Self.Internal].single()
            )
        )

    @staticmethod
    @inline(.always)
    def free(node: Self.LeafPtr, height: Int):
        """Frees a node of height `height`, without destroying its contents."""
        if height == 0:
            Self.free_leaf(node)
        else:
            Self.free_internal(Self.internal(node))

    # ===------------------------------------------------------------------===#
    # Access
    # ===------------------------------------------------------------------===#

    @staticmethod
    @inline(.always)
    def internal(node: Self.LeafPtr) -> Self.InternalPtr:
        """Returns `node`, which must be internal, as an internal node."""
        # SAFETY: The caller passes an internal node, whose first field is
        # its `_LeafNode`.
        return node.unsafe_bitcast[Self.Internal]()

    @staticmethod
    @inline(.always)
    def leaf(node: Self.InternalPtr) -> Self.LeafPtr:
        """Returns the leaf part of an internal node."""
        # SAFETY: An `_InternalNode` starts with its `_LeafNode`.
        return node.unsafe_bitcast[Self.Leaf]()

    @staticmethod
    @inline(.always)
    def parent(node: Self.LeafPtr) -> Optional[Self.InternalPtr]:
        """Returns the parent of `node`, or `None` at the root."""
        if case .some(p) = node[].parent:
            # SAFETY: `set_parent` and `correct_parent_links` only store
            # pointers to internal nodes.
            return p.unsafe_bitcast[Self.Internal]()
        return None

    @staticmethod
    @inline(.always)
    def set_parent(node: Self.LeafPtr, parent: Optional[Self.InternalPtr]):
        """Sets the parent of `node`."""
        if case .some(p) = parent:
            # SAFETY: `parent()` casts the pointer back to its type.
            node[].parent = p.unsafe_bitcast[NoneType]()
        else:
            node[].parent = None

    @staticmethod
    @inline(.always)
    def len(node: Self.LeafPtr) -> Int:
        """Returns the number of keys in `node`."""
        return Int(node[].len)

    @staticmethod
    @inline(.always)
    def set_len(node: Self.LeafPtr, len: Int):
        """Sets the number of keys in `node`."""
        debug_assert(0 <= len <= Self.node_capacity, "node length out of range")
        node[].len = UInt16(len)

    # SAFETY: For `keys`, `vals` and `edges`: an `Array` stores its elements
    # contiguously from its start, so a pointer to it points to element 0.

    @staticmethod
    @inline(.always)
    def keys(node: Self.LeafPtr) -> _Raw[Self.K]:
        """Returns a pointer to the first key slot of `node`."""
        return Pointer(to=node[].keys).unsafe_bitcast[Self.K]()

    @staticmethod
    @inline(.always)
    def vals(node: Self.LeafPtr) -> _Raw[Self.V]:
        """Returns a pointer to the first value slot of `node`."""
        return Pointer(to=node[].vals).unsafe_bitcast[Self.V]()

    @staticmethod
    @inline(.always)
    def edges(node: Self.InternalPtr) -> _Raw[Self.LeafPtr]:
        """Returns a pointer to the first edge slot of `node`."""
        return Pointer(to=node[].edges).unsafe_bitcast[Self.LeafPtr]()

    @staticmethod
    @inline(.always)
    def key(node: Self.LeafPtr, idx: Int) -> _Raw[Self.K]:
        """Returns a pointer to key slot `idx` of `node`; `idx` may be
        `node_capacity`."""
        debug_assert(0 <= idx <= Self.node_capacity, "key index out of range")
        # SAFETY: The offset stays within the key array or one past its end.
        return Self.keys(node).unsafe_offset(idx)

    @staticmethod
    @inline(.always)
    def val(node: Self.LeafPtr, idx: Int) -> _Raw[Self.V]:
        """Returns a pointer to value slot `idx` of `node`; `idx` may be
        `node_capacity`."""
        debug_assert(0 <= idx <= Self.node_capacity, "value index out of range")
        # SAFETY: The offset stays within the value array or one past its end.
        return Self.vals(node).unsafe_offset(idx)

    @staticmethod
    @inline(.always)
    def child(node: Self.LeafPtr, idx: Int) -> Self.LeafPtr:
        """Returns edge `idx` of `node`, which must be internal."""
        debug_assert(0 <= idx <= Self.len(node), "edge index out of range")
        # SAFETY: Edges `0..len+1` of an internal node are initialized.
        return Self.edges(Self.internal(node))[unsafe_offset=idx]

    @staticmethod
    @inline(.always)
    def correct_parent_links(node: Self.InternalPtr, start: Int, end: Int):
        """Points the children at edges `start..end` back at `node`."""
        debug_assert(0 <= start and end <= Self.node_capacity + 1, "edge range")
        var edges = Self.edges(node)
        # SAFETY: `parent()` casts the pointer back to `InternalPtr`.
        var parent = Optional(node.unsafe_bitcast[NoneType]())
        for i in range(start, end):
            # SAFETY: The caller has initialized edges `start..end`.
            var child = edges[unsafe_offset=i]
            child[].parent = parent
            child[].parent_idx = UInt16(i)

    # ===------------------------------------------------------------------===#
    # Moving elements around
    # ===------------------------------------------------------------------===#

    @staticmethod
    @inline(.always)
    def move_n[T: Movable](dest: _Raw[T], src: _Raw[T], count: Int):
        """Moves `count` values between non-overlapping regions."""
        debug_assert(count >= 0, "negative count")
        # SAFETY: The caller passes `count` initialized values at `src` and
        # `count` uninitialized slots at `dest`, in different nodes or
        # different parts of one.
        unsafe_uninit_move_n[overlapping=False](dest=dest, src=src, count=count)

    @staticmethod
    @inline(.always)
    def shift_n[T: Movable](dest: _Raw[T], src: _Raw[T], count: Int):
        """Moves `count` values between possibly overlapping regions."""
        debug_assert(count >= 0, "negative count")
        # SAFETY: The caller passes `count` initialized values at `src`, and
        # the slots at `dest` that are not among them are uninitialized.
        unsafe_uninit_move_n[overlapping=True](dest=dest, src=src, count=count)

    # ===------------------------------------------------------------------===#
    # Search
    # ===------------------------------------------------------------------===#

    @staticmethod
    @inline(.always)
    def search_node(node: Self.LeafPtr, key: Self.K) -> Tuple[Bool, Int]:
        """Finds `key` in `node`.

        Returns `(True, i)` if key `i` equals `key`; otherwise `(False, i)`,
        where edge `i` leads to the keys between `key(i - 1)` and `key(i)`.
        """
        var keys = Self.keys(node)
        var n = Self.len(node)
        var i = 0
        # A linear scan, as in Rust: with nodes this small it beats binary
        # search (whose loads depend on each other) and a branchless count
        # (which can't stop early), except on small maps in cache.
        # SAFETY: Keys `0..n` are initialized.
        while i < n and keys[unsafe_offset=i] < key:
            i += 1
        return (i < n and not (key < keys[unsafe_offset=i]), i)

    # ===------------------------------------------------------------------===#
    # Insertion
    # ===------------------------------------------------------------------===#

    @staticmethod
    @inline(.always)
    def splitpoint(edge_idx: Int) -> Tuple[Int, Bool, Int]:
        """Chooses how to split a full node to insert at edge `edge_idx`.

        Returns `(middle, right, idx)`: the key at `middle` moves up to the
        parent, and the new key goes at index `idx` of the right half if
        `right`, else of the left half. Both halves end up with at least
        `min_len` keys.
        """
        comptime center = (Self.node_capacity - 1) // 2
        if edge_idx < center:
            return (center - 1, False, edge_idx)
        if edge_idx == center:
            return (center, False, edge_idx)
        if edge_idx == center + 1:
            return (center, True, 0)
        return (center + 1, True, edge_idx - (center + 2))

    @staticmethod
    def leaf_insert_fit(
        node: Self.LeafPtr, idx: Int, var key: Self.K, var val: Self.V
    ):
        """Inserts a pair at `idx` of a node that has room for it."""
        var n = Self.len(node)
        debug_assert(n < Self.node_capacity, "no room in node")
        debug_assert(0 <= idx <= n, "insertion index out of range")
        var keys = Self.keys(node)
        var vals = Self.vals(node)
        # SAFETY: `n < node_capacity`, so slot `n` is free: the pairs at
        # `idx..n` move one to the right, which leaves slot `idx`
        # uninitialized for the new pair.
        Self.shift_n(
            keys.unsafe_offset(idx + 1), keys.unsafe_offset(idx), n - idx
        )
        Self.shift_n(
            vals.unsafe_offset(idx + 1), vals.unsafe_offset(idx), n - idx
        )
        keys.unsafe_offset(idx).unsafe_write(key^)
        vals.unsafe_offset(idx).unsafe_write(val^)
        Self.set_len(node, n + 1)

    @staticmethod
    def internal_insert_fit(
        node: Self.InternalPtr,
        idx: Int,
        var key: Self.K,
        var val: Self.V,
        edge: Self.LeafPtr,
    ):
        """Inserts a pair at `idx`, and `edge` right of it, into an internal
        node that has room for them."""
        var n = Self.len(Self.leaf(node))
        Self.leaf_insert_fit(Self.leaf(node), idx, key^, val^)
        var edges = Self.edges(node)
        # SAFETY: The node had `n + 1` edges and room for `n + 2`: the edges
        # at `idx + 1..n + 1` move one to the right, freeing slot `idx + 1`.
        Self.shift_n(
            edges.unsafe_offset(idx + 2), edges.unsafe_offset(idx + 1), n - idx
        )
        edges.unsafe_offset(idx + 1).write(edge)
        Self.correct_parent_links(node, idx + 1, n + 2)

    @staticmethod
    def split_leaf(
        node: Self.LeafPtr, right: Self.LeafPtr, middle: Int
    ) -> Tuple[Self.K, Self.V]:
        """Moves the pairs after `middle` into the empty node `right`, and
        takes out the pair at `middle`."""
        var n = Self.len(node)
        debug_assert(0 <= middle < n, "split point out of range")
        debug_assert(Self.len(right) == 0, "split into a non-empty node")
        var new_len = n - middle - 1
        Self.move_n(Self.keys(right), Self.key(node, middle + 1), new_len)
        Self.move_n(Self.vals(right), Self.val(node, middle + 1), new_len)
        # SAFETY: `middle < n`, so the pair at `middle` is initialized, and
        # the new length leaves its slot out.
        var k = Self.key(node, middle).unsafe_take_pointee()
        var v = Self.val(node, middle).unsafe_take_pointee()
        Self.set_len(node, middle)
        Self.set_len(right, new_len)
        return (k^, v^)

    @staticmethod
    def split_internal(
        node: Self.InternalPtr, right: Self.InternalPtr, middle: Int
    ) -> Tuple[Self.K, Self.V]:
        """Like `split_leaf`, and moves the edges after `middle` too."""
        var n = Self.len(Self.leaf(node))
        var kv = Self.split_leaf(Self.leaf(node), Self.leaf(right), middle)
        var new_len = n - middle - 1
        # SAFETY: Edges `middle + 1..n + 1` are initialized; they become
        # edges `0..new_len + 1` of `right`.
        Self.move_n(
            Self.edges(right),
            Self.edges(node).unsafe_offset(middle + 1),
            new_len + 1,
        )
        Self.correct_parent_links(right, 0, new_len + 1)
        return kv^

    # ===------------------------------------------------------------------===#
    # Removal
    # ===------------------------------------------------------------------===#

    @staticmethod
    def leaf_remove(node: Self.LeafPtr, idx: Int) -> Tuple[Self.K, Self.V]:
        """Takes out the pair at `idx`, closing the gap."""
        var n = Self.len(node)
        debug_assert(0 <= idx < n, "removal index out of range")
        var keys = Self.keys(node)
        var vals = Self.vals(node)
        # SAFETY: `idx < n`, so the pair at `idx` is initialized; once it is
        # taken, the pairs after it move one to the left over its slot.
        var k = keys.unsafe_offset(idx).unsafe_take_pointee()
        var v = vals.unsafe_offset(idx).unsafe_take_pointee()
        Self.shift_n(
            keys.unsafe_offset(idx), keys.unsafe_offset(idx + 1), n - idx - 1
        )
        Self.shift_n(
            vals.unsafe_offset(idx), vals.unsafe_offset(idx + 1), n - idx - 1
        )
        Self.set_len(node, n - 1)
        return (k^, v^)

    @staticmethod
    def merge(parent: Self.InternalPtr, idx: Int, height: Int):
        """Merges the children on either side of key `idx` of `parent`, and
        that key, into the left child, and frees the right child.

        `height` is the height of the children. The merged node must fit.
        """
        var pleaf = Self.leaf(parent)
        var left = Self.child(pleaf, idx)
        var right = Self.child(pleaf, idx + 1)
        var parent_len = Self.len(pleaf)
        var left_len = Self.len(left)
        var right_len = Self.len(right)
        var new_left_len = left_len + 1 + right_len
        debug_assert(
            new_left_len <= Self.node_capacity, "merged node doesn't fit"
        )

        # SAFETY: Key `idx` of the parent is initialized, and slot `left_len`
        # of the left child is free since the merged node fits. Once the
        # parent's pair moves down, the pairs and edges after it move one to
        # the left over its slot and that of the right child's edge.
        var pkeys = Self.keys(pleaf)
        var pvals = Self.vals(pleaf)
        Self.key(left, left_len).unsafe_write_move_from(
            pkeys.unsafe_offset(idx)
        )
        Self.val(left, left_len).unsafe_write_move_from(
            pvals.unsafe_offset(idx)
        )
        var tail = parent_len - idx - 1
        Self.shift_n(
            pkeys.unsafe_offset(idx), pkeys.unsafe_offset(idx + 1), tail
        )
        Self.shift_n(
            pvals.unsafe_offset(idx), pvals.unsafe_offset(idx + 1), tail
        )
        var pedges = Self.edges(parent)
        Self.shift_n(
            pedges.unsafe_offset(idx + 1), pedges.unsafe_offset(idx + 2), tail
        )
        Self.correct_parent_links(parent, idx + 1, parent_len)
        Self.set_len(pleaf, parent_len - 1)

        Self.move_n(Self.key(left, left_len + 1), Self.keys(right), right_len)
        Self.move_n(Self.val(left, left_len + 1), Self.vals(right), right_len)
        Self.set_len(left, new_left_len)

        if height > 0:
            var ileft = Self.internal(left)
            # SAFETY: The right child's `right_len + 1` edges fill the left
            # child's edge slots after its own `left_len + 1`.
            Self.move_n(
                Self.edges(ileft).unsafe_offset(left_len + 1),
                Self.edges(Self.internal(right)),
                right_len + 1,
            )
            Self.correct_parent_links(ileft, left_len + 1, new_left_len + 1)
        Self.free(right, height)

    @staticmethod
    def steal_left(parent: Self.InternalPtr, idx: Int, height: Int, count: Int):
        """Moves `count` pairs from the left child of key `idx` of `parent`,
        through the parent, to the front of its right child.

        `height` is the height of the children.
        """
        var pleaf = Self.leaf(parent)
        var left = Self.child(pleaf, idx)
        var right = Self.child(pleaf, idx + 1)
        var old_left_len = Self.len(left)
        var old_right_len = Self.len(right)
        var new_left_len = old_left_len - count
        var new_right_len = old_right_len + count
        debug_assert(0 < count <= old_left_len, "steal count out of range")
        debug_assert(
            new_right_len <= Self.node_capacity, "stolen pairs don't fit"
        )

        var rkeys = Self.keys(right)
        var rvals = Self.vals(right)
        # SAFETY: The right child has room for `count` more pairs, which this
        # makes at its front. The stolen pairs, `new_left_len..old_left_len`
        # of the left child, are initialized; the first goes up to the parent
        # in place of the parent's pair, which comes down to the right.
        Self.shift_n(rkeys.unsafe_offset(count), rkeys, old_right_len)
        Self.shift_n(rvals.unsafe_offset(count), rvals, old_right_len)
        # The last `count - 1` stolen pairs go straight across.
        Self.move_n(rkeys, Self.key(left, new_left_len + 1), count - 1)
        Self.move_n(rvals, Self.val(left, new_left_len + 1), count - 1)
        # The parent's pair goes down to the right, and the first stolen pair
        # goes up.
        var pk = Self.key(pleaf, idx)
        var pv = Self.val(pleaf, idx)
        rkeys.unsafe_offset(count - 1).unsafe_write_move_from(pk)
        rvals.unsafe_offset(count - 1).unsafe_write_move_from(pv)
        pk.unsafe_write_move_from(Self.key(left, new_left_len))
        pv.unsafe_write_move_from(Self.val(left, new_left_len))
        Self.set_len(left, new_left_len)
        Self.set_len(right, new_right_len)

        if height > 0:
            var redges = Self.edges(Self.internal(right))
            # SAFETY: As for the pairs, with one more edge than pairs.
            Self.shift_n(redges.unsafe_offset(count), redges, old_right_len + 1)
            Self.move_n(
                redges,
                Self.edges(Self.internal(left)).unsafe_offset(new_left_len + 1),
                count,
            )
            Self.correct_parent_links(
                Self.internal(right), 0, new_right_len + 1
            )

    @staticmethod
    def steal_right(
        parent: Self.InternalPtr, idx: Int, height: Int, count: Int
    ):
        """Moves `count` pairs from the right child of key `idx` of `parent`,
        through the parent, to the end of its left child.

        `height` is the height of the children.
        """
        var pleaf = Self.leaf(parent)
        var left = Self.child(pleaf, idx)
        var right = Self.child(pleaf, idx + 1)
        var old_left_len = Self.len(left)
        var old_right_len = Self.len(right)
        var new_left_len = old_left_len + count
        var new_right_len = old_right_len - count
        debug_assert(0 < count <= old_right_len, "steal count out of range")
        debug_assert(
            new_left_len <= Self.node_capacity, "stolen pairs don't fit"
        )

        var rkeys = Self.keys(right)
        var rvals = Self.vals(right)
        # SAFETY: The mirror image of `steal_left`: the left child has room
        # for `count` more pairs at its end, and the stolen pairs, `0..count`
        # of the right child, are initialized.
        # The parent's pair goes down to the left, and the last stolen pair
        # goes up.
        var pk = Self.key(pleaf, idx)
        var pv = Self.val(pleaf, idx)
        Self.key(left, old_left_len).unsafe_write_move_from(pk)
        Self.val(left, old_left_len).unsafe_write_move_from(pv)
        pk.unsafe_write_move_from(rkeys.unsafe_offset(count - 1))
        pv.unsafe_write_move_from(rvals.unsafe_offset(count - 1))
        # The first `count - 1` stolen pairs go straight across.
        Self.move_n(Self.key(left, old_left_len + 1), rkeys, count - 1)
        Self.move_n(Self.val(left, old_left_len + 1), rvals, count - 1)
        # Close the gap at the front of the right child.
        Self.shift_n(rkeys, rkeys.unsafe_offset(count), new_right_len)
        Self.shift_n(rvals, rvals.unsafe_offset(count), new_right_len)
        Self.set_len(left, new_left_len)
        Self.set_len(right, new_right_len)

        if height > 0:
            var ileft = Self.internal(left)
            var iright = Self.internal(right)
            var redges = Self.edges(iright)
            # SAFETY: As for the pairs, with one more edge than pairs.
            Self.move_n(
                Self.edges(ileft).unsafe_offset(old_left_len + 1),
                redges,
                count,
            )
            Self.shift_n(redges, redges.unsafe_offset(count), new_right_len + 1)
            Self.correct_parent_links(ileft, old_left_len + 1, new_left_len + 1)
            Self.correct_parent_links(iright, 0, new_right_len + 1)

    # ===------------------------------------------------------------------===#
    # Navigation
    # ===------------------------------------------------------------------===#

    @staticmethod
    @inline(.always)
    def first_leaf_edge(var node: Self.LeafPtr, height: Int) -> Self.LeafPtr:
        """Returns the leftmost leaf of the subtree."""
        for _ in range(height):
            node = Self.child(node, 0)
        return node

    @staticmethod
    @inline(.always)
    def last_leaf_edge(var node: Self.LeafPtr, height: Int) -> Self.LeafPtr:
        """Returns the rightmost leaf of the subtree."""
        for _ in range(height):
            node = Self.child(node, Self.len(node))
        return node

    @staticmethod
    @inline(.always)
    def next_kv(var node: Self.LeafPtr, var idx: Int) -> Self.Handle:
        """Returns the first pair right of leaf edge `idx` of `node`.

        There must be one.
        """
        var height = 0
        while idx >= Self.len(node):
            guard case .some(parent) = Self.parent(node) else:
                abort("next_kv: no pair right of the last leaf edge")
            idx = Int(node[].parent_idx)
            node = Self.leaf(parent)
            height += 1
        return Self.Handle(node, height, idx)

    @staticmethod
    @inline(.always)
    def prev_kv(var node: Self.LeafPtr, var idx: Int) -> Self.Handle:
        """Returns the first pair left of leaf edge `idx` of `node`.

        There must be one.
        """
        var height = 0
        while idx == 0:
            guard case .some(parent) = Self.parent(node) else:
                abort("prev_kv: no pair left of the first leaf edge")
            idx = Int(node[].parent_idx)
            node = Self.leaf(parent)
            height += 1
        return Self.Handle(node, height, idx - 1)

    @staticmethod
    @inline(.always)
    def leaf_edge_after(kv: Self.Handle) -> Tuple[Self.LeafPtr, Int]:
        """Returns the leaf edge just right of a pair."""
        if kv.height == 0:
            return (kv.node, kv.idx + 1)
        return (
            Self.first_leaf_edge(
                Self.child(kv.node, kv.idx + 1), kv.height - 1
            ),
            0,
        )

    @staticmethod
    @inline(.always)
    def leaf_edge_before(kv: Self.Handle) -> Tuple[Self.LeafPtr, Int]:
        """Returns the leaf edge just left of a pair."""
        if kv.height == 0:
            return (kv.node, kv.idx)
        var leaf = Self.last_leaf_edge(
            Self.child(kv.node, kv.idx), kv.height - 1
        )
        return (leaf, Self.len(leaf))

    # ===------------------------------------------------------------------===#
    # Whole subtrees
    # ===------------------------------------------------------------------===#

    @staticmethod
    def destroy(
        node: Self.LeafPtr, height: Int
    ) where conforms_to(Self.V, Deinitable):
        """Destroys every pair in a subtree and frees its nodes."""
        var n = Self.len(node)
        if height > 0:
            for i in range(n + 1):
                Self.destroy(Self.child(node, i), height - 1)
        # SAFETY: Pairs `0..n` are initialized, and the node is freed next.
        unsafe_destroy_n(Self.keys(node), n)
        unsafe_destroy_n(Self.vals(node), n)
        Self.free(node, height)

    @staticmethod
    def destroy_with(
        node: Self.LeafPtr,
        height: Int,
        destroy_func: Some[def(var Self.K, var Self.V)],
    ):
        """Hands every pair in a subtree to `destroy_func`, in order, and
        frees its nodes."""
        var n = Self.len(node)
        for i in range(n):
            if height > 0:
                Self.destroy_with(Self.child(node, i), height - 1, destroy_func)
            # SAFETY: Pair `i < n` is initialized, and taken only once before
            # the node is freed.
            destroy_func(
                Self.key(node, i).unsafe_take_pointee(),
                Self.val(node, i).unsafe_take_pointee(),
            )
        if height > 0:
            Self.destroy_with(Self.child(node, n), height - 1, destroy_func)
        Self.free(node, height)

    @staticmethod
    def clone(
        node: Self.LeafPtr, height: Int
    ) -> Self.LeafPtr where conforms_to(Self.K, Copyable) and conforms_to(
        Self.V, Copyable
    ):
        """Returns a copy of a subtree, with the same shape."""
        var n = Self.len(node)
        var out: Self.LeafPtr
        if height == 0:
            out = Self.new_leaf()
        else:
            var inode = Self.new_internal()
            var edges = Self.edges(inode)
            for i in range(n + 1):
                # SAFETY: A new node has room for
                # `n + 1 <= node_capacity + 1` edges.
                edges.unsafe_offset(i).write(
                    Self.clone(Self.child(node, i), height - 1)
                )
            Self.correct_parent_links(inode, 0, n + 1)
            out = Self.leaf(inode)
        # SAFETY: Pairs `0..n` of `node` are initialized, and the same slots
        # of the new node are not.
        unsafe_uninit_copy_n[overlapping=False](
            dest=Self.keys(out),
            src=Self.keys(node),
            count=n,
        )
        unsafe_uninit_copy_n[overlapping=False](
            dest=Self.vals(out),
            src=Self.vals(node),
            count=n,
        )
        Self.set_len(out, n)
        return out
