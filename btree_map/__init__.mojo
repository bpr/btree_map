"""Provides `BTreeMap`, an ordered map based on a B-tree.

`BTreeMap` keeps its keys sorted, for iteration in key order and range
queries. `default_node_capacity()` and `node_capacity_for_bytes()` help
choose its `node_capacity` parameter.
"""

from .btree_map import (
    BTreeMap,
    BTreeMapItem,
    BTreeMapKeyError,
    default_node_capacity,
    node_capacity_for_bytes,
)
