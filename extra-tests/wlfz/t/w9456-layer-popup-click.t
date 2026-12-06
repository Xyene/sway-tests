#!perl
# sway issue 9456: a pointer button on a mapped popup whose layer surface
# was never mapped focused that layer surface, and sway aborted in
# `seat_set_focus_layer` (a use-after-free with assertions off).
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib";
use i3test i3_autostart => 0;
use WlfzTest;

wlfz_skip_unless_sway();

my $pid = launch_with_config(<<'EOT');
font pango:DejaVu Sans Mono 10
EOT

my $r = wlfz_run('9456-layer-popup-click.wlfz');
wlfz_ran($r);
wlfz_no_protocol_error($r);
wlfz_got($r, 'lp_p.configure', to => 'map_popup', name => 'layer popup is configured');
wlfz_op_ok($r, 'map_popup', 'popup ack_configure is sent');

our $TODO;
{
    local $TODO = wlfz_todo('sway issue 9456');
    wlfz_sway_alive($r, 'sway survives the button release on the popup');
}

exit_gracefully($pid) if defined $pid;
done_testing;
