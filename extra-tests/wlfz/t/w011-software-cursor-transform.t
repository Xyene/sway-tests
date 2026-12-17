#!perl
# Regression test for wlr_output_add_software_cursors_to_render_pass()
# honoring cursor->transform across all 8 wl_output_transform values,
# rotated/flipped outputs, and non-square cursor buffers.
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
my $tl = $c->toplevel(width => 400, height => 400, pattern => 'solid', color => '#000000');
my $sq = $c->buffer(width => 16, height => 16, pattern => 'quad');
my $rect = $c->buffer(width => 24, height => 12, pattern => 'quad');
my $ref = $c->subsurface($tl, x => 200, y => 100, buffer => $sq);
my $cur = $c->cursor(buffer => $sq);
$c->pointer();
$c->sync();

my @tr_names = qw(normal 90 180 270 flipped flipped-90 flipped-180 flipped-270);
for my $out_tr (qw(normal 90 flipped-90)) {
    ok(cmd("output HEADLESS-1 transform $out_tr")->[0]{success}, "output transform $out_tr");
    ok(cmd('seat seat0 cursor set 100 100')->[0]{success}, "pointer moved (output=$out_tr)");
    $c->sync();
    $c->set_cursor($cur);

    for my $case ([ $sq, 16, 16, [ 0 .. 7 ] ], [ $rect, 24, 12, [ 1, 5 ] ]) {
        my ($buf, $bw, $bh, $trs) = @$case;
        for my $tr (@$trs) {
            $c->attach($ref, $buf, transform => $tr, sync => 0);
            $c->attach($cur, $buf, transform => $tr);
            my $img = capture(cursor => 1);
            my %pat = (pattern => 'quad', width => $bw, height => $bh, transform => $tr);
            my $tag = "(output=$out_tr, buffer=$tr_names[$tr])";
            $img->ok_pattern("${bw}x${bh} reference $tag", x => 200, y => 100, %pat);
            $img->ok_pattern("${bw}x${bh} cursor $tag",    x => 100, y => 100, %pat);
        }
    }
}

my $r = $c->close();
wlfz_ran($r);
wlfz_no_protocol_error($r);
wlfz_sway_alive($r);

exit_gracefully($pid);
done_testing;
