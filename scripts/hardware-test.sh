#!/bin/sh
# Regression test on a real mouse. Only for the Pulsar Xlite v4 (dongle or cable), awake, with the app built.
#
#   scripts/hardware-test.sh baseline   save the mouse's settings, profiles and macros (run it with a known-good build)
#   scripts/hardware-test.sh check      read them again with the current build, run the write tests, compare at the end
#
# What "check" writes, and puts back: a test macro (created, bound to a button of profile 5, unbound, deleted), the
# lift-off distance of profile 5 (2 mm, then back to 1 mm) and the polling rate (rewritten with its current value).
# Profile 5 is the scratch profile: keep nothing you care about there. Other profiles and your macros are only read.
# The baseline goes to build.noindex/baseline (XMC_BASELINE overrides it). A sleeping mouse is retried for 3 minutes.
set -u
cd "$(dirname "$0")/.."
B=build.noindex/XliteMouseControl.app/Contents/MacOS/XliteMouseControl
DIR=${XMC_BASELINE:-build.noindex/baseline}
[ -x "$B" ] || { echo "build first: ./build.sh"; exit 2; }

try() {  # run a command, retrying while the mouse is asleep or absent
    n=0
    while :; do
        out=$("$@" 2>&1)
        case "$out" in
            *asleep*|*"did not answer"*|*"No dongle"*|*"no answer"*)
                n=$((n+1)); [ $n -gt 36 ] && { echo "$out"; return 1; }; sleep 5;;
            *) echo "$out"; return 0;;
        esac
    done
}
dump() { for t in settings profiles macros; do try "$B" --$t > "$1/$t.txt" || return 1; done; }

mouse=$(try "$B" --once) || { echo "no mouse: $mouse"; exit 1; }
echo "mouse: $mouse"
case "$mouse" in *"Xlite v4"*) ;; *) echo "this test is only for the Pulsar Xlite v4"; exit 1;; esac

case "${1:-}" in
baseline)
    mkdir -p "$DIR" && dump "$DIR" && echo "baseline saved to $DIR: $(head -1 "$DIR/settings.txt")"
    ;;
check)
    [ -f "$DIR/settings.txt" ] || { echo "no baseline in $DIR: run '$0 baseline' first"; exit 2; }
    fail=0; NEW=$(mktemp -d)
    same() {
        if diff "$DIR/$1.txt" "$NEW/$1.txt" >/dev/null; then echo "$2 $1: same"
        else fail=1; echo "$2 $1: DIFF"; diff "$DIR/$1.txt" "$NEW/$1.txt" | head -8; fi
    }
    step() {
        name=$1; want=$2; shift 2; out=$(try "$@" | tail -1)
        case "$out" in *"$want"*) echo "$name: $out";; *) fail=1; echo "$name: FAILED: $out";; esac
    }
    sh scripts/test.sh || fail=1
    dump "$NEW" || fail=1
    for t in settings profiles macros; do same $t "read"; done
    step "macro bind test" PASS "$B" --macro-bind-test
    step "macro write test" PASS "$B" --macro-test-write
    step "lift-off 2 mm on profile 5" ok "$B" --set lod=20 --profile 5
    step "lift-off 1 mm on profile 5" ok "$B" --set lod=10 --profile 5
    hz=$(sed -n 's/.*polling \([0-9]*\) Hz.*/\1/p' "$DIR/settings.txt" | head -1)
    [ -n "$hz" ] && step "polling $hz Hz rewritten" ok "$B" --set polling="$hz"
    dump "$NEW" || fail=1
    for t in settings profiles macros; do same $t "final"; done
    rm -rf "$NEW"
    [ $fail -eq 0 ] && echo "HARDWARE TEST PASS" || echo "HARDWARE TEST FAILED"
    exit $fail
    ;;
*) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 2;;
esac
