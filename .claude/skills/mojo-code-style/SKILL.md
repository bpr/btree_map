---
name: mojo-code-style
description: "Applies Modular's Mojo standard library code style guide, with this project's exceptions, to Mojo code. Use when writing, reviewing, or refactoring Mojo in this repository: names, struct layout and banner comments, imports, copies, errors and raises, Optional handling, match, t-strings, assertions, unsafe calls, tests, and benchmarks. Use it together with mojo-syntax; for doc strings, also use mojo-docstring-style."
---

# Mojo code style

This project follows Modular's
[stdlib code style guide](https://github.com/modular/modular/blob/main/Mojo/docs/contributing/stdlib/code-style.md), copied whole in
`references/code-style.md`. This file condenses it and says where this
project departs from it. Read the reference when a rule here is unclear
or a case isn't covered, and load the `mojo-syntax` skill for the
language itself.

## Precedence

1. The compiler, for the toolchain `pixi.toml` and `pixi.lock` pin. The
   guide tracks Mojo's `main` branch; when this project's Mojo rejects a
   construct the guide prefers, write what compiles.
2. This project's rules: the "This project" section below and the files
   it names. Where they differ from the guide, they win.
3. The guide.

btree_map is meant to move into the standard library, so all of
`btree_map/` should meet the guide, not only new code. Fix violations in
code you change; tell the user about others you notice.

## The guide in brief

- **Formatting.** `mojo format` (`pixi run format`) decides it; code
  stays within 80 columns. Use vertical whitespace only to separate
  logical sections.
- **Names.** `PascalCase`: structs, traits, enums, unions, type
  parameters and parameter packs, `comptime` type aliases and type
  generators, local `comptime` types. `snake_case`: functions, methods,
  fields, arguments, value and origin parameters, enum and union cases,
  and `comptime` values and value generators. C FFI bindings may keep
  the C spelling.
- **Type parameters.** Short conventional names (`T`, `U`, `V`; `K`
  and `V` for maps; `E` for errors; `Ts` for a pack) unless several of
  them make the roles hard to tell apart. Type parameters come before
  value parameters. An inferred type parameter used only once is
  written `Some[Trait]`.
- **Struct layout.** Banner comments, in this order, leaving out empty
  ones: Comptime members, Fields, Life cycle methods, Factory methods,
  Operator dunders, Trait implementations, Methods.
- **Copies.** Copy with `value.copy()`, not `T(copy=value)`. A new type
  is `Copyable` but not `ImplicitlyCopyable` unless its copy is O(1).
- **Messages.** Build them with a t-string,
  `Error(t"expected {expected} but got {actual}")`, not variadic
  `Writable` arguments.
- **Branching.** `match` (or `comptime match`) when several branches
  test one value; `|` joins cases that share a body.
- **Optional.** Never test and then call `value()`. Use
  `opt.or_else(default)`; `guard case .some(x) = opt else:` when the
  absent case leaves the scope (and `abort("<reason>")` when it can't
  happen); `if case .some(x) = opt:`; or `match`.
- **Errors.** A library API raises a typed error (`raises ParseError`);
  plain `raises` belongs only in `main` and tests.
- **Imports.** Import each name you use, through the `std` package for
  the standard library, sorted; no `import *`.
- **Assertions.** Use `debug_assert` freely. Its message gives the
  expected and actual values and allocates nothing; put an expensive
  check in a closure.
- **Unsafe code.** Put a `# SAFETY:` comment above every `unsafe_` call,
  stating the facts that make it sound at that call site. One comment
  may cover consecutive calls made safe by the same facts.
- **Target-specific code.** A `comptime if` on a vendor never falls
  through to another vendor in `else`; end with
  `CompilationTarget.unsupported_target_error()` unless the `else` is a
  generic fallback.
- **Tests.** Files are named `test_*.mojo`, use the `std.testing`
  assertions, and run from
  `TestSuite.discover_tests[__functions_in_module()]().run()`. Check a
  raised error by type (`assert_raises[T]()`, `error=`, `check=`), never
  by message (`contains=`) or with a bare `assert_raises()`.
- **Benchmarks.** Files are named `bench_*.mojo` and use the `benchmark`
  module.

Because btree_map is headed for the stdlib, its stdlib rules apply too:
`btree_map/` depends on nothing but `std` (only the tests may use
`../proptest`). Two wait for the move: the license header (none until
then; the stdlib's Apache 2.0 with LLVM Exceptions header goes on when
the code moves) and the `stdlib/std` and `test/` layout with Bazel.

## This project

[AGENTS.md](../../../AGENTS.md), "Coding standards", applies the guide
here, and follows it where they overlap. What it adds:

- **Idioms.** Read the `mojo-syntax` skill's
  `references/idiomatic-mojo.md`: it lists what stdlib reviewers flag
  most.
- **Unsafe code.** Besides the `# SAFETY:` comment, state each node
  operation's preconditions with `debug_assert`, so the
  `-D ASSERT=all` test runs check them.
- **Errors.** The library raises typed errors (`BTreeMapKeyError[K]`,
  shaped like the stdlib's `DictKeyError[K]`); plain `raises` is only
  for tests and `_validate()`. Tests check them with
  `assert_raises[BTreeMapKeyError[...]]()`.
- **Layout.** After the trait implementations, the methods are grouped
  by purpose.
- **Names.** `K` and `V` for key and value types; descriptive names
  rather than cryptic ones.
- **Performance changes need numbers:** run `bench_btree full` on the
  old and new builds, as AGENTS.md describes, and report the ratios.
- Don't edit `../proptest`; write its bugs up in
  `../proptest_issues.md`.
- Run `pixi run test` while iterating, and `pixi run test-all` and
  `pixi run format` before calling a change done.

## Refreshing the guide

`references/code-style.md` is the upstream
[`code-style.md`](https://github.com/modular/modular/blob/main/Mojo/docs/contributing/stdlib/code-style.md) at modular/modular `88c25bf02d9`
(2026-12-16), unchanged. To update it, from the repository root:

```sh
git -C ~/src/mojo/repos/modular fetch origin main
git -C ~/src/mojo/repos/modular show \
    origin/main:Mojo/docs/contributing/stdlib/code-style.md \
    > .claude/skills/mojo-code-style/references/code-style.md
```

Then update the summary above and check "This project" for new conflicts.
