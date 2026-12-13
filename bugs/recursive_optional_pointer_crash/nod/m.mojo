struct Node[T: AnyType](not Deinitable, not Movable):
    var next: Optional[Pointer[Node[Self.T], MutUntrackedOrigin]]


def f() -> Int:
    var n: Optional[Pointer[Node[Int], MutUntrackedOrigin]] = None
    return 1 if n else 0
