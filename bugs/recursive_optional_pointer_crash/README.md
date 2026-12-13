# Compiler crash: `Optional` pointer to a recursive linear struct, across modules

Mojo 1.4.0.dev2026121205 (01b24369) crashes (segfault in
`mlir::TypedAttr::getType()`, no diagnostic) when compiling `main.mojo`:

```sh
cd bugs/recursive_optional_pointer_crash
pixi run --manifest-path ../../pixi.toml mojo run -I . main.mojo
```

`nod/m.mojo`:

```mojo
struct Node[T: AnyType](not Deinitable, not Movable):
    var next: Optional[Pointer[Node[Self.T], MutUntrackedOrigin]]

def f() -> Int:
    var n: Optional[Pointer[Node[Int], MutUntrackedOrigin]] = None
    return 1 if n else 0
```

It compiles and prints `0` if any one of these holds:

- the code is in the same file as `main`,
- the struct has no parameter,
- the struct drops `not Deinitable` or `not Movable`,
- the field is a bare `Pointer` rather than an `Optional` one.

`BTreeMap` works around it by storing the parent link as an
`Optional[Pointer[NoneType, MutUntrackedOrigin]]` and casting it
(`_Nodes.parent()`, `_Nodes.set_parent()` in `btree_map/_node.mojo`).
