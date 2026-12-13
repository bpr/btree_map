"""Runs the examples in the docstrings of `btree_map/`, and checks their output.

Each ```mojo block in a docstring becomes a function of one generated
program, which is run once. A line `print(...)  # text` expects `text` as
output: one line if the `print` is at the block's top level, or one line per
comma-separated item if it is nested (in a loop, a branch or a function).

    pixi run test-docs
"""

import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FENCE = re.compile(r"^( *)```mojo\n(.*?)^ *```", re.S | re.M)
IMPORTS = (
    "from btree_map import (\n"
    "    BTreeMap,\n"
    "    default_node_capacity,\n"
    "    node_capacity_for_bytes,\n"
    ")\n"
)


def examples():
    """Yields `(source file, line, code)` for every docstring example."""
    for path in sorted((ROOT / "btree_map").glob("*.mojo")):
        text = path.read_text()
        for m in FENCE.finditer(text):
            indent = len(m.group(1))
            lines = [l[indent:] for l in m.group(2).splitlines()]
            line = text.count("\n", 0, m.start()) + 1
            yield path.relative_to(ROOT), line, lines


def expected_output(lines):
    """Returns the output lines that the `# ...` comments promise."""
    out = []
    for l in lines:
        m = re.match(r"^(\s*).*\bprint\(.*\)\s+# (.*)$", l)
        if not m:
            continue
        if m.group(1):
            out.extend(m.group(2).split(", "))
        else:
            out.append(m.group(2))
    return out


def main():
    found = list(examples())
    program = [IMPORTS]
    for i, (_, _, lines) in enumerate(found):
        program.append(f"\n\ndef example_{i}() raises:")
        for l in lines:
            if not l.startswith("from btree_map import"):
                program.append(f"    {l}" if l else "")
    program.append("\n\ndef main() raises:")
    for i in range(len(found)):
        program.append(f'    print("=== {i}")')
        program.append(f"    example_{i}()")

    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "doc_examples.mojo"
        src.write_text("\n".join(program) + "\n")
        run = subprocess.run(
            ["mojo", "run", "-I", str(ROOT), str(src)],
            capture_output=True,
            text=True,
        )
        if run.returncode != 0:
            print(run.stdout + run.stderr)
            print(f"failed to run the examples; the program was {src}")
            sys.exit(1)

    chunks = re.split(r"^=== \d+\n", run.stdout, flags=re.M)[1:]
    failures = 0
    for (path, line, lines), got in zip(found, chunks):
        want = expected_output(lines)
        got = got.splitlines()
        if got != want:
            failures += 1
            print(f"{path}:{line}: expected {want}, got {got}")
    print(f"{len(found)} examples, {failures} with unexpected output")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
