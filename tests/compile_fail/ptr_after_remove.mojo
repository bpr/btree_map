# EXPECT-ERROR: a pointer from get_ptr is invalidated by a removal.
from btree_map import BTreeMap


def main() raises:
    var m: BTreeMap[Int, Int] = {1: 10, 2: 20}
    var p = m.get_ptr(1).value()
    _ = m.remove(2)
    print(p[])
