# EXPECT-ERROR: a reference into the map is invalidated by a mutation.
from btree_map import BTreeMap


def main() raises:
    var m: BTreeMap[Int, Int] = {1: 10}
    ref v = m[1]
    m[2] = 20
    print(v)
