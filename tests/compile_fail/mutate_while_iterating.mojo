# EXPECT-ERROR: the map can't be mutated while an iterator borrows it.
from btree_map import BTreeMap


def main() raises:
    var m: BTreeMap[Int, Int] = {1: 10, 2: 20}
    for k in m.keys():
        m[k + 10] = 0
