#!perl
# Sanity check for the interactive wl_client and surface setup helpers:
# toplevel, subsurface, popup, layer surface, and cursor surface.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib";
use i3test i3_autostart => 0;
use WlfzTest;

wlfz_skip_unless_sway();

my $pid = launch_with_config(<<'EOT');
xwayland disable
default_border none
output HEADLESS-1 resolution 400x400 bg #000000 solid_color
EOT

my $c = wl_client();
my $tl = $c->toplevel(
    width   => 400,
    height  => 400,
    pattern => 'solid',
    color   => '#102030',
    app_id  => 'wlfz-w010',
);
my $sub = $c->subsurface($tl, x => 20, y => 20, width => 32, height => 32, pattern => 'quad');
my $pp = $c->popup($tl, x => 60, y => 20, width => 64, height => 32, pattern => 'checker', cell => 8);
my $ls = $c->layer_surface(width => 100, height => 24, layer => 'top',
    anchor => [ 'top', 'left' ], pattern => 'solid', color => '#00ff00');
my $cur = $c->cursor(width => 16, height => 16, pattern => 'quad', transform => '90');
my $ptr = $c->pointer();
$c->mark('mapped');

my $ws = get_ws(focused_ws());
my $app_ids = join(',', map { $_->{app_id} // '' } @{$ws->{nodes}});
is($app_ids, 'wlfz-w010', 'toplevel is mapped in the sway tree');

ok(cmd('seat seat0 cursor set 100 100')->[0]{success}, 'pointer moved onto surface');
my $ev = $c->wait_event("$ptr.enter");
ok(defined $ev, 'received wl_pointer.enter asynchronously');
$c->set_cursor($cur);

ok(scalar($c->events("$pp->{popup}.configure")), 'popup was configured');
ok(scalar($c->events("$ls->{layer_surface}.configure")), 'layer surface was configured');
ok(!scalar($c->events("$pp->{popup}.popup_done")), 'popup stayed open');

my $r = $c->close();
wlfz_ran($r);
wlfz_no_protocol_error($r);
wlfz_sway_alive($r);

exit_gracefully($pid);
done_testing;
