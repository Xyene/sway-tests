#!perl
# With the workspace focused after `focus parent`, a client maps a
# non-grabbing xdg_popup on window A. `focus child` then gives focus back to
# A, and A's popup should stay open; sway sent it xdg_popup.popup_done,
# because unfocusing the old focus (the workspace) closed the popups of
# every view under it, including A, the view gaining focus. `focus right`
# afterwards moves focus away from A and must still dismiss the popup
# (control). i3 has no xdg popups (menus and tooltips are override-redirect
# X11 windows it does not manage), so the test is sway only.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib";
use i3test i3_autostart => 0;
use WlfzTest;

wlfz_skip_unless_sway();

my $pid = launch_with_config(<<'EOT');
font pango:DejaVu Sans Mono 10
default_border pixel 2
focus_follows_mouse no
default_orientation horizontal
EOT

my $r = wlfz_run('w003-focus-child-keeps-popups.wlfz');
wlfz_ran($r);
wlfz_no_protocol_error($r);
is_deeply($r->{result}{ctl_failed}, [], 'every focus command succeeded');

wlfz_got($r, 'pp.configure', from => 'popup', to => 'child',
    name => 'popup on A is configured while the workspace has focus');
wlfz_not_got($r, 'pp.popup_done', from => 'popup', to => 'child',
    name => 'popup on A is not dismissed when it maps');

our $TODO;
{
    local $TODO = wlfz_todo('focus child dismisses the popups of the view gaining focus');
    wlfz_not_got($r, 'pp.popup_done', from => 'child', to => 'right',
        name => 'focus child: A gains focus and its popup stays open');
}

# xdg_toplevel states: 4 tiled edges (16 bytes), plus activated (20 bytes)
my @conf = wlfz_events($r, 'atl.configure', from => 'child', to => 'right');
my ($states) = @conf ? $conf[-1]{args} =~ /array\[(\d+)\]/ : ();
is($states // 'none', 20, 'focus child: A is activated');

# control: the popup is dismissed once focus has left A (on a sway with
# the bug, already at `focus child`)
wlfz_got($r, 'pp.popup_done', from => 'child',
    name => 'focus right: A has lost focus and its popup is dismissed');
wlfz_sway_alive($r);

exit_gracefully($pid);
done_testing;
