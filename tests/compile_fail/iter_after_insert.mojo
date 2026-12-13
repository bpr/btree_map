# EXPECT-ERROR: an iterator is invalidated by a mutation of the map.
from btree_map import BTreeMap


def main() raises:
    var m: BTreeMap[Int, Int] = {1: 10, 2: 20}
    var it = m.keys()
    m[3] = 30
    print(it.__next__())
