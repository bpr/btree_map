# Compiles and runs: recursive types through `List` (or `OwnedPointer`), and
# recursive functions that take a node by `ref` or `mut`, as long as nothing
# that points into the tree escapes the recursion.


struct Node(Movable):
    var keys: List[Int]
    var children: List[Node]

    def __init__(out self, k: Int):
        self.keys = [k]
        self.children = List[Node]()


def depth_sum(ref node: Node) -> Int:
    if len(node.children) == 0:
        return node.keys[0]
    return node.keys[0] + depth_sum(node.children[0])


def set_leftmost(mut node: Node, v: Int):
    if len(node.children) == 0:
        node.keys[0] = v
        return
    set_leftmost(node.children[0], v)


def main():
    var n = Node(1)
    n.children.append(Node(2))
    n.children[0].children.append(Node(3))
    print(depth_sum(n))  # 6
    set_leftmost(n, 10)
    print(depth_sum(n))  # 13
