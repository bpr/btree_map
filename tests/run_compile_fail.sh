#!/bin/bash
# Checks that every program in tests/compile_fail fails to compile.
# Run from the project root: pixi run test-compile-fail
status=0
for f in tests/compile_fail/*.mojo; do
    out=$(mojo build -I . "$f" -o /dev/null 2>&1 | grep "error:" | grep -v "failed to" | head -1)
    if [ -n "$out" ]; then
        printf "ok    %s: %s\n" "$f" "${out#*error: }"
    else
        printf "FAIL  %s compiled\n" "$f"
        status=1
    fi
done
exit $status
