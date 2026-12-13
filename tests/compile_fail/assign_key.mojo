# EXPECT-ERROR: keys are read-only through an item view.
from btree_map import BTreeMap


def main() raises:
    var m: BTreeMap[Int, Int] = {1: 10}
    for item in m.items():
        item.key() = 5
