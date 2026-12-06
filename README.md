# sway-tests

Headless test harness for running upstream [i3](https://github.com/i3/i3) Perl (`prove`) UI tests and custom Sway-vs-i3 behavioral regression tests against Sway (`WLR_BACKENDS=headless`, `WLR_RENDERER=pixman`) and reference `i3` (`Xvfb`), with failure recordings and side-by-side lockstep comparison videos.

## Quickstart

```bash
# Build and start the container (expects the parent directory mounted at /work)
./container.sh

# Build sway-xtest-shim inside the container (-Wall -Wextra -Werror)
docker exec sway-test-rig make clean
docker exec sway-test-rig make

# Classify upstream i3 tests
docker exec sway-test-rig python3 tools/classify_tests.py vendor/i3/testcases/t

# Run a single upstream test
docker exec sway-test-rig /rig/bin/run-worker.sh /rig/vendor/i3/testcases/t/101-focus.t

# Record a single failure (MP4 + GIF + ASS + events.tsv + TAP)
docker exec sway-test-rig /rig/bin/record-failure.sh /rig/vendor/i3/testcases/t/258-keypress-release.t /rig/artifacts/failures

# Run full upstream suite (Pass 1 + Pass 2 failure recording + PR report)
docker exec -e JOBS=1 -e RECORD_JOBS=1 -e MAX_RECORD_FAILURES=15 sway-test-rig /rig/bin/run-suite.sh

# Run the custom Sway-vs-i3 regression suite across i3-ref and sway-test-rig
./bin/run-extra-tests-host.sh

# Record side-by-side lockstep videos for extra tests
./bin/record-extra-lockstep-host.sh 002-squash-reverses-order.t
```

## Environment variables

- `SWAY_ROOT` — staged Sway install prefix inside the container (default: `/work/artifacts/opt/sway-dev`)
- `I3_TEST_LIB` — preprocessed upstream i3 Perl test library directory (default: `/rig/build/i3-test-lib`)
- `SWAY_XTEST_SHIM` — path to compiled `sway-xtest-shim` binary (default: `/rig/bin/sway-xtest-shim`)
- `JOBS` / `RECORD_JOBS` / `MAX_RECORD_FAILURES` — suite parallelism and failure-recording cap
