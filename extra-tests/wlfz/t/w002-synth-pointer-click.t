#!perl
# Example of a test that needs the fuzz-only `synth` command (sway built
# with wl-fuzzer's targets/sway/synth-input.patch): a synthetic mouse clicks
# a mapped toplevel, which gets the pointer enter and the button press and
# release. On a stock sway it is skipped.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib";
use i3test i3_autostart => 0;
use WlfzTest;

wlfz_skip_unless_sway();

my $pid = launch_with_config(<<'EOT');
font pango:DejaVu Sans Mono 10
focus_follows_mouse no
EOT
wlfz_skip_unless_synth();

my $r = wlfz_run(<<'EOP');
# wlfz v1
connect c0
bind c0 comp wl_compositor 6
bind c0 shm wl_shm 1
bind c0 wm xdg_wm_base 5
bind c0 seat wl_seat 9
# a seat with no pointer refuses get_pointer: plug the mouse in first
#@ add
ctl "synth add ptr"
roundtrip c0
req seat.get_pointer new:ptr
req shm.create_pool new:pool h:shm:1024000 i:1024000
req pool.create_buffer new:buf i:0 i:640 i:400 i:2560 u:1
req comp.create_surface new:ts
req wm.get_xdg_surface new:txs o:ts
req txs.get_toplevel new:tl
req ts.commit
roundtrip c0
req txs.ack_configure u:$ev!:txs.configure.0
req ts.attach o:buf i:0 i:0
req ts.commit
roundtrip c0
req txs.ack_configure u:$ev!:txs.configure.0
req ts.commit
roundtrip c0
#@ click
ctl "synth ptr move @focused:content"
ctl "synth ptr click BTN_LEFT"
wait 50
roundtrip c0
#@ end
roundtrip c0
EOP

wlfz_ran($r);
wlfz_no_protocol_error($r);
wlfz_op_ok($r, 'add', 'synth add ptr ran');
is_deeply($r->{result}{ctl_failed}, [], 'no synth command failed');
wlfz_got($r, 'ptr.enter', name => 'pointer enters the toplevel');
my @b = wlfz_events($r, 'ptr.button', from => 'click');
# wl_pointer.button(serial, time, button, state): BTN_LEFT is 272
is(join(' ', map { (split /, /, $_->{args})[3] } @b), '1 0', 'button press then release');
wlfz_sway_alive($r);

exit_gracefully($pid);
done_testing;
