# Does NOT compile (Mojo 1.4.0.dev2026121205): returning a reference found by
# recursion. The reference's origin is an interior origin as deep as the
# recursion, which the return type can't name.
#
#   error: cannot return reference with incompatible origin:
#          'origin_of(node.keys["element"])' vs 'origin_of(node)'
#   error: cannot return reference with incompatible origin:
#          'origin_of(node.children["element"])' vs 'origin_of(node)'


struct Node(Movable):
    var keys: List[Int]
    var children: List[Node]

    def __init__(out self, k: Int):
        self.keys = [k]
        self.children = List[Node]()


def leftmost(ref node: Node) -> ref[node] Int:
    if len(node.children) == 0:
        return node.keys[0]
    return leftmost(node.children[0])


def main():
    var n = Node(1)
    n.children.append(Node(2))
    print(leftmost(n))
