# CLAUDE.md

> **Note:** Core project architecture and coding standards are defined in [AGENTS.md](./AGENTS.md).

@AGENTS.md

This file holds what is specific to Claude Code: how to work in this
repository. Commands and everything about the code itself are in
AGENTS.md.

## Workflow

- Load the `mojo-syntax` skill before writing or reviewing Mojo, together
  with this repository's `mojo-code-style` skill, and
  `mojo-docstring-style` for doc strings. `mojo-syntax` is installed from
  `~/src/mojo/repos/skills` by symlinks in `~/.claude/skills/`;
  `git pull` there to update it. The style skills live in
  `.claude/skills/` and say how to refresh their copies of the guides.
- When you need a Mojo API, check the stdlib sources and changelog named
  in AGENTS.md rather than guessing, and confirm with a small program in
  the scratchpad: Mojo 1.4 differs from older Mojo.
- Run `pixi run test` while iterating; it runs with `-D ASSERT=all`.
  Run `pixi run test-all` and `pixi run format` before calling a change
  done.
- After changing a docstring, run `pixi run doc-check` and
  `pixi run test-docs`.
- After touching `_node.mojo` or a hot path in `btree_map.mojo`, run the
  benchmark and compare with the previous build, as AGENTS.md describes.
  Report the ratios, including any regressions.
- Don't edit `../proptest`: it is a separate project. Write proptest bugs
  up in `../proptest_issues.md` for the user to pass on.

## Where to look

| Question | Where |
|---|---|
| Commands, architecture, conventions, traps | AGENTS.md |
| The tree's invariants | `btree_map/_node.mojo`, module docstring |
| API, safety argument, test strategy, benchmarks | README.md |
| Why the nodes aren't safe Mojo | README.md, "Why the nodes are unsafe"; `experiments/` |
| Current Mojo syntax and idioms | `mojo-syntax` skill |
| Stdlib code style | `mojo-code-style` skill |
| Stdlib docstring style | `mojo-docstring-style` skill |
| proptest's API | `../proptest/README.md`, `../proptest/book/` |
