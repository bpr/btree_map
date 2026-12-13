# EXPECT-ERROR: an iterator can't outlive its map.
from btree_map import BTreeMap


def consume(var m: BTreeMap[Int, Int]):
    pass


def make() raises -> Int:
    var m: BTreeMap[Int, Int] = {1: 10}
    var it = m.values()
    consume(m^)
    return it.__next__()


def main() raises:
    print(make())
