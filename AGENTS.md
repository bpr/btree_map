# AGENTS.md

Project context for AI coding assistants working on `btree_map`.
Tool-specific workflow instructions live in each tool's own file, for
example CLAUDE.md.

## What this is

`BTreeMap`, an ordered map for Mojo, written for
[modular/modular#7993](https://github.com/modular/modular/issues/7993) and
meant to be proposed to the Mojo standard library one day. Hold every change
to the stdlib's standards (see [Coding standards](#coding-standards)).

The design follows Rust's `alloc::collections::btree`: nodes hold keys and
values inline, link to their parents, and are split, merged and rebalanced
as Rust does it. The performance target is Rust's `BTreeMap`; README.md has
the current comparison. `node_capacity` is a compile-time parameter, as the
issue's discussion asked, with `default_node_capacity()` and
`node_capacity_for_bytes()` to choose it.

## Commands

```sh
pixi run test               # unit tests, with -D ASSERT=all (debug_assert on)
pixi run test-asan          # unit tests under AddressSanitizer
pixi run test-compile-fail  # every tests/compile_fail/*.mojo must fail to compile
pixi run test-prop          # property tests; needs ../proptest
pixi run leak-check         # RSS must stay flat while maps churn
pixi run doc-check          # mojo doc --diagnose-missing-doc-strings -Werror
pixi run test-docs          # run every docstring example, check its output
pixi run test-all           # all of the above
pixi run format             # mojo format on all Mojo code
pixi run bench              # Mojo vs Rust table (needs cargo)
pixi run mojo run -I . bench/bench_btree.mojo quick   # a fast benchmark run

PROPTEST_MAX_EXAMPLES=2000 pixi run test-prop   # search harder
PROPTEST_SEED=123 pixi run test-prop            # reproduce a run
PROPTEST_FORK=1 pixi run test-prop              # shrink crashes too
```

`TestSuite` prints per-test times in milliseconds without a unit
(`pass [ 0.572 ]` is 0.6 ms). `mojo format` has no check mode: to see what
it would change, format a copy and diff.

## Project layout

| Path | Contents |
|---|---|
| `btree_map/__init__.mojo` | The package's exports |
| `btree_map/btree_map.mojo` | The safe API: `BTreeMap`, `BTreeMapItem`, `BTreeMapKeyError`, the iterators, the capacity helpers |
| `btree_map/_node.mojo` | The unsafe node layer; its module docstring lists the tree's invariants |
| `tests/test_btree_map.mojo` | Unit tests, including fixed-seed random operations against a `Dict` model |
| `tests/test_btree_map_prop.mojo` | Property tests: model-based command programs and other properties |
| `tests/compile_fail/` | One misuse per file, each with an `# EXPECT-ERROR:` comment; `run_compile_fail.sh` runs them |
| `tests/leak_check.mojo` | Resident-set check |
| `tests/check_doc_examples.py` | Runs the docstring examples (`pixi run test-docs`) |
| `bench/` | `bench_btree.mojo` (`quick`, `full`, `sweep`), `rust/` (the Rust benchmark), `compare.py` |
| `experiments/` | Attempts at a B-tree in safe Mojo, and why they failed or were slower |
| `bugs/recursive_optional_pointer_crash/` | A reproduction of the compiler crash below |
| `README.md` | User-facing documentation, safety argument, test strategy, benchmarks |

## Tech stack and toolchain

- Mojo 1.4 nightly, from the `max-nightly` channel, managed with pixi.
  `pixi.toml` asks for `>=1.4.0.dev2026121205,<2`; `pixi.lock` records the
  build actually tested.
- Stdlib sources: `~/src/mojo/repos/modular/Mojo/stdlib/std`. Docs and
  changelog: `~/src/mojo/repos/modular/Mojo/docs`. That checkout can lag
  the nightly toolchain: when the compiler disagrees with it, the compiler
  is right, and the current file is on GitHub's `main`.
- Modular's agent skills are cloned at `~/src/mojo/repos/skills`
  ([modular/skills](https://github.com/modular/skills)). `mojo-syntax`
  corrects outdated Mojo; its `references/idiomatic-mojo.md` lists what
  stdlib reviewers flag most. Read both before writing Mojo here. This
  repository's own skills, `.claude/skills/mojo-code-style` and
  `.claude/skills/mojo-docstring-style`, hold the stdlib's code and
  docstring style guides and condense them for this project; other
  agents can read their `SKILL.md` files directly.
- proptest is the user's own library, a sibling checkout in `../proptest`
  (not `std.testing.prop`). If it fails to compile under Mojo 1.4, the
  needed fixes are in `../proptest_issues.md`.
- The Rust benchmark builds with `cargo` and `-C target-cpu=native`.

### Known toolchain bugs

- An `Optional` of a pointer to a recursive node type crashes the compiler
  when used from another module. Parent pointers are therefore stored
  untyped, as `Optional[_Raw[NoneType]]`, and read and written only through
  `_Nodes.parent()` and `_Nodes.set_parent()`. The reproduction is in
  `bugs/`; recheck it when the toolchain is updated.
- Iterators that return references need `Copyable` elements (MSTDL-2390,
  which `Dict` also works around). `keys()` and `values()` therefore
  require `Copyable` keys or values, through `downcast` (`_CopyableK`,
  `_CopyableV`); `items()` doesn't.
- The origin checker can't follow a mutable walk down a recursive
  structure: a loop that reassigns a reference to a child, or a recursive
  function that returns a reference into a child, doesn't compile
  (`experiments/walk_down_loop.mojo`, `return_ref_recursive.mojo`). This is
  why the node layer uses untracked pointers.
- `String.__lt__` is slow on short strings, which makes `String` keys 2x
  slower than in Rust on small maps; `bench_btree.mojo` shows a faster
  comparison.

## Architecture

- **Two layers.** `_node.mojo` holds the raw nodes and the operations on them,
  as static methods of `_Nodes[K, V, node_capacity]`: allocation, search, insert
  into a node, split, remove, merge, steal from a sibling, and navigation
  between leaf edges. They trust their callers. `btree_map.mojo` is the only
  caller and upholds the invariants in `_node.mojo`'s module docstring.
- **Node layout.** `_LeafNode` holds `parent`, `parent_idx`, `len`
  (`UInt16`) and inline `Array`s of keys and values. `_InternalNode` is a
  `_LeafNode` followed by `node_capacity + 1` edges, so a pointer to
  either kind is a `LeafPtr`, and the height of a node's subtree tells
  which kind it is.
  Heights are tracked by every walk; nodes don't store them.
- **Origins.** Every reference and iterator into a map has the interior
  origin `origin_of(map)._get_owned_interior["nodes"]` (`_Interior`), so
  any mutation of the map invalidates them, and the compiler rejects their
  later use. Iterators carry `_anchor`, a never-dereferenced pointer with
  that origin, to hold the borrow. `BTreeMapItem` keeps its key pointer
  untracked, because two pointers with the same origin look like aliasing
  to the initializer; the value pointer holds the borrow. The tests in
  `tests/compile_fail/` prove each guarantee.
- **Iteration** is stackless. `_Range` is a pair of leaf edges, front and
  back; `next_kv` and `prev_kv` climb through parent pointers to the next
  pair. `remaining` is -1 for ranges whose length is unknown.
- **Insertion** finds the leaf edge for the key; a full node splits at the
  point `splitpoint()` chooses, so that both halves keep at least
  `min_len` keys, and the middle pair moves up, possibly up to a new root.
- **Removal** from an internal node swaps the pair with its predecessor,
  which is in a leaf, and removes it there. `_fix_underfull` then steals
  from the left sibling (or right, for the first child) or merges with it,
  walking up while parents become underfull, and drops a level when the
  root empties.
- **An emptied map keeps an empty root leaf.** `_root` is still `.some`
  after the last pair is removed, so ask `_root_if_nonempty()`, not
  `_root`, whether a first or last pair exists.
- **Search** is a linear scan of each node. Binary search and a branchless
  count were measured and were slower on the node sizes used; don't
  change it without a benchmark.
- **Capacity.** `node_capacity` must be in `[3, 65536)`; `min_len` is
  `(node_capacity - 1) // 2`. `default_node_capacity()` aims for about 384
  bytes of keys and values, clamped to 11..31 keys (24 for `Int` to
  `Int`).
  `node_capacity_for_bytes()` finds the largest capacity whose internal
  node fits a byte budget, checked against `size_of` of the node struct.

## Coding standards

The goal is code the stdlib team would accept, so these come first:

- The stdlib [code style guide](https://github.com/modular/modular/blob/main/Mojo/docs/contributing/stdlib/code-style.md)
  and [docstring style guide](https://github.com/modular/modular/blob/main/Mojo/docs/contributing/stdlib/docstring-style-guide.md),
  copied and condensed in `.claude/skills/mojo-code-style` and
  `.claude/skills/mojo-docstring-style`.
- The `mojo-syntax` skill and its `references/idiomatic-mojo.md`.

What they mean here in practice:

- **Unsafe code.** Put a `# SAFETY:` comment before every `unsafe_` call,
  stating the facts that make it sound; one comment may cover a run of
  calls. State each node operation's preconditions with `debug_assert`, so
  the `-D ASSERT=all` test runs check them.
- **Optionals.** Unwrap with patterns, not `value()` or
  `unsafe_value()`: `guard case .some(x) = opt else: ...`, `if case`, or
  `or_else`. Where absence would be a bug, write
  `guard case .some(x) = opt else: abort("<why>")`.
- **Errors.** Library APIs raise typed errors (`BTreeMapKeyError[K]`,
  shaped like the stdlib's `DictKeyError[K]`); plain `raises` is for tests
  and `_validate()`. Build messages with t-strings.
- **Docstrings.** Start each summary with a present-tense verb, for types
  and modules too ("Maps keys to values..."). Order the sections
  `Parameters:`, `Args:`, `Returns:`, `Raises:` (as
  `ErrorType: If ...`), `Preconditions:`, `Constraints:`, `Safety:`,
  `Performance:`, `See:`, `Examples:`. Every `where` clause and
  `comptime assert` needs a `Constraints:` entry. State defaults inline
  ("(defaults to `True`)"). Don't compare APIs with Rust or C++ in
  docstrings; comments and README.md may. Every public method with
  behavior worth showing has an `Examples:` block, and each `print` in an
  example ends with `# <expected output>` (comma-separated when the
  `print` is in a loop or branch), which `pixi run test-docs` checks.
- **Layout.** Struct sections use the stdlib's header comments, in this
  order: comptime members, fields, life cycle methods, operator dunders,
  trait implementations, then the methods grouped by purpose.
- **Naming.** `comptime` values are `snake_case` (`min_len`); type aliases
  and type parameters are `PascalCase`. Use `K` and `V` for key and value
  types. Prefer descriptive names to cryptic ones.
- **Imports** are sorted, explicit (no `import *`) and use the `std.`
  prefix.
- **Comments** are short and say why. Use American spelling, and keep
  lines to 80 columns (`mojo format`).
- **License header.** None yet; add the stdlib's Apache 2.0 with LLVM
  Exceptions header when the code moves into the stdlib.
- **Performance changes** need numbers: build the old and new code side by
  side, run `bench_btree full` on both, alternating, three times, and
  compare the best times. The hot paths are `search_node`, `next_kv` and
  `prev_kv`, `leaf_insert_fit`, and `_fix_underfull`.

## Testing

- Each test file ends with
  `TestSuite.discover_tests[__functions_in_module()]().run()`.
- Tests call `m._validate()` after mutating a map; it checks node sizes,
  key order, subtree bounds, parent links and the count.
- A bug fix gets a regression test in `tests/test_btree_map.mojo`. A new
  operation gets a unit test, a command in the property tests' model
  (`tests/test_btree_map_prop.mojo`), and, if it hands out references, a
  compile-fail test.
- `run_compile_fail.sh` only checks that a file fails to compile. When
  adding one, read the error it prints and check that it is the one the
  file's `# EXPECT-ERROR:` comment names, not an unrelated mistake.
- To check that the property tests can catch a class of bug, plant it in a
  copy of the package and run the tests against the copy. They should
  fail and shrink to a short program. A bug that corrupts memory needs
  `PROPTEST_FORK=1` to be shrunk.
- Run `pixi run test-all` before calling a change done.
