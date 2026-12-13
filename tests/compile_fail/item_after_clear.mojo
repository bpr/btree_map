# EXPECT-ERROR: an item view is invalidated when the map is cleared.
from btree_map import BTreeMap


def main() raises:
    var m: BTreeMap[Int, Int] = {1: 10}
    var first = m.first().value()
    m.clear()
    print(first.value())
