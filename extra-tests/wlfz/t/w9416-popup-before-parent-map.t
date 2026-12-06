#!perl
# sway issue 9416: a popup created before its parent toplevel is mapped
# never gets a configure, so a client that waits for one (GTK 4 popping up a
# popover as it shows its window) freezes. The popup must be configured or
# dismissed (popup_done) before the client maps the toplevel; it was only
# dismissed once the toplevel mapped.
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

my $r = wlfz_run('9416-popup-before-parent-map.wlfz');
wlfz_ran($r);
wlfz_no_protocol_error($r);
wlfz_got($r, 'txs.configure', to => 'map', name => 'toplevel gets its initial configure');

our $TODO;
{
    local $TODO = wlfz_todo('sway issue 9416');
    wlfz_got($r, [ 'pp.configure', 'pp.popup_done' ], to => 'map',
        name => 'popup is configured or dismissed before the toplevel maps');
}

wlfz_sway_alive($r);
exit_gracefully($pid);
done_testing;
