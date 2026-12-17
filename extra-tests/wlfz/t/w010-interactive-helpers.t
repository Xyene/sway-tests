#!perl
# Sanity check for the interactive wl_client, surface setup helpers (toplevel,
# subsurface, popup, layer surface, cursor), and grim capture/pattern checks.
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
my $sq = $c->buffer(width => 16, height => 16, pattern => 'quad');
my $rect = $c->buffer(width => 24, height => 12, pattern => 'quad');
my $chk = $c->buffer(width => 32, height => 16, pattern => 'checker', cell => 4,
    colors => [ '#ff00ff', '#00ffff' ]);
my $sub = $c->subsurface($tl, x => 20, y => 60, buffer => $sq);
my $pp = $c->popup($tl, x => 120, y => 60, width => 64, height => 32,
    pattern => 'checker', cell => 8);
my $ls = $c->layer_surface(width => 100, height => 24, layer => 'top',
    anchor => [ 'top', 'left' ], pattern => 'solid', color => '#00ff00');
my $cur = $c->cursor(buffer => $sq);
my $ptr = $c->pointer();
$c->mark('mapped');

my $ws = get_ws(focused_ws());
my $app_ids = join(',', map { $_->{app_id} // '' } @{$ws->{nodes}});
is($app_ids, 'wlfz-w010', 'toplevel is mapped in the sway tree');

ok(cmd('seat seat0 cursor set 250 250')->[0]{success}, 'pointer moved onto surface');
my $ev = $c->wait_event("$ptr.enter");
ok(defined $ev, 'received wl_pointer.enter asynchronously');
$c->set_cursor($cur);

ok(scalar($c->events("$pp->{popup}.configure")), 'popup was configured');
ok(scalar($c->events("$ls->{layer_surface}.configure")), 'layer surface was configured');
ok(!scalar($c->events("$pp->{popup}.popup_done")), 'popup stayed open');

my $img = capture();
$img->ok_pixel(350, 350, '#102030', 'toplevel solid background pixel');
$img->ok_pattern('layer surface solid green', x => 0, y => 0,
    width => 100, height => 24, pattern => 'solid', color => '#00ff00');
$img->ok_pattern('popup checkerboard', x => 120, y => 60,
    width => 64, height => 32, pattern => 'checker', cell => 8);

my $reg = capture(region => [ 0, 0, 100, 24 ]);
is($reg->width, 100, 'region capture width');
is($reg->height, 24, 'region capture height');
my $sum = $reg->region_colors();
is($sum->{dominant}, '#00ff00', 'region_colors dominant colour');
is_deeply($sum->{unique}, [ '#00ff00' ], 'region_colors unique colours');

# Verify pattern matching across all 8 wl_output_transform values on a subsurface
for my $tr (0 .. 7) {
    $c->attach($sub, $sq, transform => $tr);
    my $cap = capture();
    $cap->ok_pattern("16x16 quad subsurface tr=$tr",
        x => 20, y => 60, width => 16, height => 16, pattern => 'quad', transform => $tr);
}
for my $tr (0 .. 7) {
    $c->attach($sub, $rect, transform => $tr);
    my $cap = capture();
    $cap->ok_pattern("24x12 quad subsurface tr=$tr",
        x => 20, y => 60, width => 24, height => 12, pattern => 'quad', transform => $tr);
}
for my $tr (0, 1, 5) {
    $c->attach($sub, $chk, transform => $tr);
    my $cap = capture();
    $cap->ok_pattern("32x16 checker subsurface tr=$tr",
        x => 20, y => 60, width => 32, height => 16, pattern => 'checker',
        cell => 4, colors => [ '#ff00ff', '#00ffff' ], transform => $tr);
}

# Verify PNG writer produces a valid PNG signature
my $png_path = "$ENV{OUTDIR}/sanity.png";
$img->save_png($png_path);
open(my $pfh, '<:raw', $png_path) or die "open $png_path: $!";
read($pfh, my $sig, 8);
close($pfh);
is($sig, "\x89PNG\r\n\x1a\n", 'save_png writes valid PNG header');

my $r = $c->close();
wlfz_ran($r);
wlfz_no_protocol_error($r);
wlfz_sway_alive($r);

exit_gracefully($pid);
done_testing;
