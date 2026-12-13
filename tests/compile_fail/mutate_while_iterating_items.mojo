# EXPECT-ERROR: the map can't be mutated while an iterator borrows it.
from btree_map import BTreeMap


def main() raises:
    var m: BTreeMap[Int, Int] = {1: 10, 2: 20}
    for item in m.items():
        _ = m.remove(item.key() + 1)
