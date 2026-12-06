#!/usr/bin/env bash
# Run the Wayland client tests (extra-tests/wlfz/t) against sway.
#
# Unlike extra-tests/t, where every test documents an i3 divergence and is
# expected to fail on sway, these are regression tests: they pass, and the
# assertions about bugs not fixed upstream yet sit in TODO blocks. The run
# exits 0 when every test passes or is skipped. WLFZ_NO_TODO=1 turns the
# TODO blocks off, to check that the bugs still reproduce.
#
#   docker exec sway-test-rig /rig/bin/run-wlfz-tests.sh [TEST.t ...]
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RIG_DIR="${RIG_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=lib/proc-cleanup.sh
source "$SCRIPT_DIR/lib/proc-cleanup.sh"

OUT_DIR="${OUT_DIR:-$(mktemp -d /tmp/wlfz-tests-XXXXXX)}"
mkdir -p "$OUT_DIR"
SUMMARY_TSV="$OUT_DIR/summary.tsv"
printf "test\tstatus\ttodo_passed\tsec\n" > "$SUMMARY_TSV"

if [ "$#" -gt 0 ]; then
    TESTS=("$@")
else
    mapfile -t TESTS < <(find "$RIG_DIR/extra-tests/wlfz/t" -maxdepth 1 -name '*.t' | sort)
fi
if [ "${#TESTS[@]}" -eq 0 ]; then
    echo "error: no tests found" >&2
    exit 2
fi

if [ -z "${I3_TEST_LIB:-}" ]; then
    if [ -d "$RIG_DIR/build/i3-test-lib" ]; then
        I3_TEST_LIB="$RIG_DIR/build/i3-test-lib"
    else
        I3_TEST_LIB="/rig/build/i3-test-lib"
    fi
fi
export I3_TEST_LIB RIG_DIR OUT_DIR SUMMARY_TSV
export SWAY_ROOT="${SWAY_ROOT:-/work/artifacts/opt/sway-dev}"
export TEST_TIMEOUT="${TEST_TIMEOUT:-60s}"
JOBS="${JOBS:-4}"

run_one() {
    local test_file="$1"
    local base; base="$(basename "$test_file")"
    local stem="${base%.t}"
    local workdir; workdir="$(mktemp -d /tmp/ew-XXXXXX)"
    chmod 700 "$workdir"
    mkdir -p "$workdir/out"
    local t0 t1 rc
    t0="$(date +%s%N)"
    (
        export XDG_RUNTIME_DIR="$workdir"
        export SWAY_RIG_WORKER_ID="$workdir"
        export SWAY_RIG_TMPDIR="$workdir"
        export OUTDIR="$workdir/out"
        # short: sway's socket paths are limited to 107 bytes
        export TESTNAME="${stem%%-*}"
        export PERL5LIB="$RIG_DIR/lib:$RIG_DIR/lib-common:$I3_TEST_LIB"
        unset WAYLAND_DISPLAY SWAYSOCK DISPLAY I3SOCK SWAY_RECORD SWAY_EVENT_LOG SWAY_RECORD_START
        timeout --kill-after=5s "$TEST_TIMEOUT" prove -v "$test_file" > "$OUT_DIR/${stem}.tap" 2>&1
    )
    rc=$?
    t1="$(date +%s%N)"
    kill_env_procs TERM "SWAY_RIG_WORKER_ID=${workdir}"
    sleep 0.05
    kill_env_procs KILL "SWAY_RIG_WORKER_ID=${workdir}"
    rm -rf "$workdir"

    local st todo sec
    if [ "$rc" -ne 0 ]; then
        st=FAIL
    elif grep -q 'skipped:' "$OUT_DIR/${stem}.tap"; then
        st=SKIP
    else
        st=PASS
    fi
    todo="$(sed -n 's/^ *TODO passed: *//p' "$OUT_DIR/${stem}.tap" | head -n 1)"
    sec="$(awk -v s="$t0" -v e="$t1" 'BEGIN { printf "%.2f", (e-s)/1e9 }')"
    (
        flock -x 200
        printf "%s\t%s\t%s\t%s\n" "$base" "$st" "${todo:--}" "$sec" >> "$SUMMARY_TSV"
        printf "%-44s %-4s %s(%ss)\n" "$base" "$st" "${todo:+TODO passed: $todo }" "$sec"
    ) 200>"${SUMMARY_TSV}.lock"
}

export -f run_one kill_env_procs kill_descendants

printf '%s\n' "${TESTS[@]}" | xargs -P "$JOBS" -n 1 bash -c 'run_one "$1"' _

{
    head -n 1 "$SUMMARY_TSV"
    tail -n +2 "$SUMMARY_TSV" | sort
} > "${SUMMARY_TSV}.sorted"
mv "${SUMMARY_TSV}.sorted" "$SUMMARY_TSV"
rm -f "${SUMMARY_TSV}.lock"

TOTAL=$(tail -n +2 "$SUMMARY_TSV" | wc -l)
FAIL=$(awk -F'\t' 'NR>1 && $2=="FAIL" {c++} END {print c+0}' "$SUMMARY_TSV")
SKIP=$(awk -F'\t' 'NR>1 && $2=="SKIP" {c++} END {print c+0}' "$SUMMARY_TSV")
echo "=== WLFZ TESTS: $((TOTAL - FAIL - SKIP)) pass, $SKIP skipped, $FAIL fail of $TOTAL (TAP in $OUT_DIR) ==="
[ "$FAIL" -eq 0 ]
