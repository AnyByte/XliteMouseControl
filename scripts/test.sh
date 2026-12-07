#!/bin/sh
# Self-tests that need no mouse: the macro codec, the model table with the write gate, snapshots and restore, and the
# language tables. Run after ./build.sh; CI runs it on every push and pull request.
set -u
cd "$(dirname "$0")/.."
B=build.noindex/XliteMouseControl.app/Contents/MacOS/XliteMouseControl
[ -x "$B" ] || { echo "build first: ./build.sh"; exit 2; }
fail=0
for t in macro-selftest model-selftest l10n-selftest; do
    out=$("$B" --"$t" 2>&1); code=$?
    if [ $code -eq 0 ]; then echo "$t: $(echo "$out" | tail -1)"; else fail=1; echo "$t: FAILED (exit $code)"; echo "$out" | tail -30; fi
done
exit $fail
