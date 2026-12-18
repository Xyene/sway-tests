#!perl
# Regression test for wlroots scene_entry_render() single-pixel buffer fast
# path scaling all four premultiplied RGBA channels by scene_buffer->opacity.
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
default_floating_border none
floating_minimum_size -1 x -1
output HEADLESS-1 resolution 320x160 bg #000000 solid_color
for_window [app_id="spb-ref"] floating enable, move position 64 64
for_window [app_id="spb-dut"] floating enable, move position 192 64
EOT

my $c = wl_client();
my $bg_black = $c->buffer(width => 320, height => 160, pattern => 'solid', color => '#000000');
my $bg_check = $c->buffer(width => 320, height => 160, pattern => 'checker', cell => 4,
    colors => [ '#404040', '#808080' ]);
my $bg = $c->layer_surface(width => 320, height => 160, layer => 'background',
    anchor => [ 'top', 'left' ], buffer => $bg_black);

my $shm_white = $c->buffer(width => 1, height => 1, pattern => 'solid', color => '#ffffffff');
my $spb_white = $c->single_pixel_buffer(color => '#ffffffff');
my $shm_red50 = $c->buffer(width => 1, height => 1, pattern => 'solid', color => '#80800000');
my $spb_red50 = $c->single_pixel_buffer(color => '#80800000');

my $ref = $c->toplevel(buffer => $shm_white, viewport => [ 16, 16 ], app_id => 'spb-ref');
$c->ack_configure($ref);
my $dut = $c->toplevel(buffer => $spb_white, viewport => [ 16, 16 ], app_id => 'spb-dut');
$c->ack_configure($ref, sync => 0);
$c->ack_configure($dut);

sub check_case {
    my ($label, %want) = @_;
    my $img = capture();
    my %common = (width => 16, height => 16, tolerance => 2, %want);
    $img->ok_pattern("wl_shm reference: $label",      x => 64,  y => 64, %common);
    $img->ok_pattern("single-pixel buffer: $label",   x => 192, y => 64, %common);
}

# 1. White single-pixel buffer over black with wp_alpha_modifier_v1
for my $case (
    [ 0.0,  '#000000' ],
    [ 0.25, '#404040' ],
    [ 0.5,  '#808080' ],
    [ 0.75, '#bfbfbf' ],
) {
    my ($mult, $hex) = @$case;
    $c->alpha_modifier($ref, $mult, sync => 0);
    $c->alpha_modifier($dut, $mult);
    check_case("white, alpha_modifier $mult over black",
        pattern => 'solid', color => $hex);
}

# 2. White single-pixel buffer over a patterned backdrop at alpha_modifier 0.5
$c->attach($bg, $bg_check, sync => 0);
$c->alpha_modifier($ref, 0.5, sync => 0);
$c->alpha_modifier($dut, 0.5);
check_case('white, alpha_modifier 0.5 over checker',
    pattern => 'checker', cell => 4, colors => [ '#a0a0a0', '#c0c0c0' ]);

# 3. Coloured, partly transparent premultiplied buffer (red, alpha 0.5) at alpha_modifier 0.5
$c->attach($ref, $shm_red50, sync => 0);
$c->attach($dut, $spb_red50);
check_case('red (alpha 0.5), alpha_modifier 0.5 over checker',
    pattern => 'checker', cell => 4, colors => [ '#703030', '#a06060' ]);

# 4. White single-pixel buffer under sway's `opacity 0.5` command over black
$c->attach($bg, $bg_black, sync => 0);
$c->alpha_modifier($ref, 1.0, commit => 0);
$c->alpha_modifier($dut, 1.0, commit => 0);
$c->attach($ref, $shm_white, sync => 0);
$c->attach($dut, $spb_white);
ok(cmd('[app_id="spb-ref"] opacity 0.5')->[0]{success}, 'sway opacity 0.5 on wl_shm reference');
ok(cmd('[app_id="spb-dut"] opacity 0.5')->[0]{success}, 'sway opacity 0.5 on single-pixel buffer');
$c->sync();
check_case('white, sway opacity 0.5 over black',
    pattern => 'solid', color => '#808080');

my $r = $c->close();
wlfz_ran($r);
wlfz_no_protocol_error($r);
wlfz_sway_alive($r);

exit_gracefully($pid);
done_testing;
