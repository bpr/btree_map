# Does NOT compile (Mojo 1.4.0.dev2026121205): walking a pointer down a
# recursive structure in a loop. Each step yields a pointer whose origin is
# an interior origin of the previous one, a different type, and there is no
# safe way to widen it back to the root's origin.
#
#   error: invalid call to '__init__': lacking evidence to prove correctness
#   note: ... needs evidence for
#         'identical(origin_of(root), origin_of(root.children["element"]))'
#
# (With `mut root` instead of `ref root`: "cannot implicitly convert
# 'Pointer[Node, origin_of(root.children["element"])]' value to
# 'Pointer[Node, origin_of(root)]'".)
#
# `_as_origin_superset[origin_of(root)]()` doesn't help: the compiler can't
# prove that `origin_of(root)` contains `origin_of(root.children["element"])`.


struct Node(Movable):
    var keys: List[Int]
    var children: List[Node]

    def __init__(out self, k: Int):
        self.keys = [k]
        self.children = List[Node]()


def leftmost_key(ref root: Node) -> Int:
    var cur = Pointer(to=root)
    while len(cur[].children) != 0:
        cur = Pointer(to=cur[].children[0])
    return cur[].keys[0]


def main():
    var n = Node(1)
    n.children.append(Node(2))
    print(leftmost_key(n))
