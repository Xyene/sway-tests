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

## Wayland client tests

`extra-tests/wlfz/t/` holds sway-only tests that drive Wayland clients with
[wl-fuzzer](https://github.com/Xyene/wl-fuzzer) programs, so a wl-fuzzer
reproducer can become a regression test as is. The client is wl-fuzzer's
program interpreter, `wlfz-client`, built from the submodule at
`third_party/wl-fuzzer` (pinned to a commit; bump it with
`git -C third_party/wl-fuzzer checkout <sha>` and commit the new pointer).

```bash
git submodule update --init third_party/wl-fuzzer
docker exec sway-test-rig make wlfz-client   # or any container with the sway build deps

# all Wayland client tests, or some of them
docker exec -e SWAY_ROOT=/path/to/opt/sway sway-test-rig /rig/bin/run-wlfz-tests.sh
docker exec sway-test-rig /rig/bin/run-wlfz-tests.sh /rig/extra-tests/wlfz/t/w9416-popup-before-parent-map.t
```

Unlike `extra-tests/t`, where each test documents an i3 divergence and is
expected to fail on Sway, these are regression tests: a run passes when every
test passes or is skipped. Assertions about bugs that are not fixed upstream
yet sit in TODO blocks, so they don't fail the run; on a build with the fix,
`prove` reports them as `TODO passed` (with the test numbers).
`WLFZ_NO_TODO=1` turns the TODO blocks off, to check that the bugs still
reproduce. Under i3 the tests skip themselves.

### Writing a test

A test launches sway as any other test does, runs a program with
`wlfz_run`, and checks the result with the helpers of
`extra-tests/lib/WlfzTest.pm`:

```perl
#!perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib";
use i3test i3_autostart => 0;
use WlfzTest;

wlfz_skip_unless_sway();                 # skip on i3, or if wlfz-client is not built
my $pid = launch_with_config("font pango:DejaVu Sans Mono 10\n");

my $r = wlfz_run('9416-popup-before-parent-map.wlfz');   # extra-tests/wlfz/progs/
wlfz_ran($r);
wlfz_no_protocol_error($r);

our $TODO;
{
    local $TODO = wlfz_todo('sway issue 9416');
    wlfz_got($r, [ 'pp.configure', 'pp.popup_done' ], to => 'map',
        name => 'popup is configured or dismissed before the toplevel maps');
}
wlfz_sway_alive($r);

exit_gracefully($pid);
done_testing;
```

The program is either inline text (a heredoc; anything with a newline) or a
file name under `extra-tests/wlfz/progs/`. The language is described in
wl-fuzzer's README and `client/README.md`. A comment line `#@ NAME` labels
the next op, so that assertions can refer to a step of the program by name.

`wlfz_run(PROGRAM, %opts)` runs the client against the test's sway (its
`WAYLAND_DISPLAY`, and `SWAYSOCK` for `ctl` ops, which run sway commands;
`x11` ops use sway's Xwayland) and waits for it. Options: `checkpoint => sub
{ ... }` is called while every window of the program is still mapped, before
the client hangs up (query sway from it with `cmd`, `get_ws` and so on);
`timeout` (seconds, default 20); `ctl_policy` (default: wl-fuzzer's sway
allowlist; `$WLFZ_CTL_POLICY` also works); `env`. `$WLFZ_CLIENT` overrides
the client binary. The result holds the client's result JSON (`result`: op
skips, protocol errors, failed `ctl` ops), every event it received
(`events`, from its `--trace` log), the objects the program named (`names`,
mapped to their interface and id through `WAYLAND_DEBUG=client`), and
whether sway survived (`sway_alive`; when it did not, the end of sway's log
is in `sway_log`).

Queries and assertions (OP is an op index or a `#@` label; `from` counts
events from that op on, `to` stops before that op):

| helper | checks |
|---|---|
| `wlfz_ran($r)` | the program ran to the end (exit 0, no parse error, no timeout) |
| `wlfz_got($r, WHAT, from => OP, to => OP, name => ...)` | an event matching WHAT arrived in that range |
| `wlfz_not_got($r, WHAT, ...)` | none did |
| `wlfz_events($r, WHAT, ...)` | the matching events, each `{op, client, iface, id, event, args}` |
| `wlfz_op_ok($r, OP)` | the op ran and was not skipped |
| `wlfz_op_skipped($r, OP, REASON)` | the op was skipped (e.g. `stale` for a `$ev!` value already used) |
| `wlfz_no_protocol_error($r)` | no protocol error and no client failure |
| `wlfz_protocol_error($r, IFACE, CODE)` | a protocol error was sent (IFACE and CODE optional) |
| `wlfz_sway_alive($r)` | sway is still running and answers IPC |
| `wlfz_diag($r)` | prints the result JSON and the end of the client's log |

WHAT is `NAME.EVENT` for an object the program named (`pp.popup_done`),
`IFACE.EVENT` for any object of an interface (`xdg_popup.popup_done`),
`NAME` or `IFACE` alone for any of its events, or an array of these. An
event counts at the op that read it: a `roundtrip`, `dispatch` or `connect`
(the client reads events at no other time), or the last op for the implicit
sync at the end of the program.

A sway crash does not end the test: `wlfz_run` reaps a sway that died, and
`wlfz_sway_alive` fails with sway's last log lines. Tests that need the
fuzz-only `synth` command (synthetic input devices; sway built with
wl-fuzzer's `targets/sway/synth-input.patch`) call `wlfz_skip_unless_synth()`
after `launch_with_config`, which skips the test on a stock sway. With an
ASan build of sway, pass `-e ASAN_OPTIONS=detect_leaks=0:detect_odr_violation=0`
to `docker exec`; the client itself runs without the sanitizer options and
always uses the system libwayland.

### Interactive clients and screen capture

When a test needs to interleave Wayland client actions, sway IPC commands, and
pixel checks, `wl_client()` spawns `wlfz-client --interactive` and
`capture()` grabs a `grim` screenshot into an inspectable image object:

```perl
my $c = wl_client();
my $tl  = $c->toplevel(width => 400, height => 400, pattern => 'solid', color => '#000000');
my $buf = $c->buffer(width => 24, height => 12, pattern => 'quad');
my $cur = $c->cursor(buffer => $buf, transform => '90');
$c->pointer();
$c->sync();

cmd('seat seat0 cursor set 100 100');
$c->set_cursor($cur);

my $img = capture(cursor => 1);
$img->ok_pattern('rotated quad cursor',
    x => 100, y => 100, width => 24, height => 12,
    pattern => 'quad', transform => '90');

my $r = $c->close();
wlfz_ran($r);
wlfz_no_protocol_error($r);
wlfz_sway_alive($r);
```

- `wl_client()` exposes low-level `send`, `sync`/`mark`, `wait_mark`,
  `wait_event`, `events`, and `bind`, plus surface helpers (`buffer`,
  `single_pixel_buffer`, `viewport`, `alpha_modifier`, `attach`,
  `ack_configure`, `toplevel`, `subsurface`, `pointer`, `cursor`,
  `set_cursor`, `popup`, `layer_surface`). Patterned shm buffers support
  `solid`, `quad` (four-colour quadrants), and `checker` at any size.
  `close()` shuts the client down cleanly and returns a result compatible with
  `wlfz_ran`, `wlfz_no_protocol_error`, and `wlfz_sway_alive`.
- `capture(cursor => 0|1, region => [x, y, w, h], output => ..., scale => ...)`
  returns an image with `pixel($x, $y)`, `region_colors(...)`, `matches_pattern`
  (checking `solid`, `quad`, and `checker` under any `wl_output` transform),
  `ok_pattern`, `ok_pixel`, `ok_region_eq`, and `save_png`. Any failing image
  assertion automatically writes a PNG screenshot next to the test output.
