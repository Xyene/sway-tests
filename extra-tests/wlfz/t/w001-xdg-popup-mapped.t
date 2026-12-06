#!perl
# Sanity check for the wlfz helpers: a mapped toplevel opens a popup, which
# is configured and stays open until the client hangs up. Passes on any
# sway; it shows the usual shape of a Wayland client test.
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

my $tree_app_ids;
my $r = wlfz_run(<<'EOP', checkpoint => sub {
# wlfz v1
connect c0
bind c0 comp wl_compositor 6
bind c0 shm wl_shm 1
bind c0 wm xdg_wm_base 5
req shm.create_pool new:pool h:shm:2097152 i:2097152
req pool.create_buffer new:buf i:0 i:640 i:400 i:2560 u:1
req pool.create_buffer new:pbuf i:1048576 i:100 i:50 i:400 u:1
req comp.create_surface new:ts
req wm.get_xdg_surface new:txs o:ts
req txs.get_toplevel new:tl
req tl.set_app_id s:"wlfz-w001"
req ts.commit
roundtrip c0
req txs.ack_configure u:$ev!:txs.configure.0
req ts.attach o:buf i:0 i:0
req ts.commit
roundtrip c0
#@ popup
req wm.create_positioner new:pos
req pos.set_size i:100 i:50
req pos.set_anchor_rect i:10 i:10 i:1 i:1
req comp.create_surface new:ps
req wm.get_xdg_surface new:pxs o:ps
req pxs.get_popup new:pp o:txs o:pos
req ps.commit
roundtrip c0
#@ ack
req pxs.ack_configure u:$ev!:pxs.configure.0
req ps.attach o:pbuf i:0 i:0
req ps.commit
roundtrip c0
#@ again
req pxs.ack_configure u:$ev!:pxs.configure.0
roundtrip c0
EOP
    my $ws = get_ws(focused_ws());
    $tree_app_ids = join(',', map { $_->{app_id} // '' } @{$ws->{nodes}});
});

wlfz_ran($r);
wlfz_no_protocol_error($r);
wlfz_got($r, 'tl.configure', to => 'popup', name => 'toplevel is configured');
wlfz_got($r, 'pp.configure', from => 'popup', to => 'ack', name => 'popup is configured');
wlfz_got($r, 'xdg_popup.configure', from => 'popup', to => 'ack', name => 'by interface too');
wlfz_op_ok($r, 'ack', 'popup ack_configure is sent');
wlfz_op_skipped($r, 'again', 'stale', 'a second ack of the same configure is skipped');
wlfz_not_got($r, 'pp.popup_done', name => 'popup stays open');
is($tree_app_ids, 'wlfz-w001', 'the toplevel is in the tree at the checkpoint');
wlfz_sway_alive($r);

exit_gracefully($pid);
done_testing;
