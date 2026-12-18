package WlfzTest::Capture;
# Screen capture (`grim`) and image inspection/assertion helpers for Wayland
# client tests: pixel lookup, region colour summary, pattern matching under
# any `wl_output_transform`, and saving PNG screenshots on failed assertions.
use strict;
use warnings;
use v5.10;
use Compress::Zlib qw(compress crc32);
use File::Basename qw(basename);
use POSIX ();
use Test::More ();
use WlfzTest::Client ();

my $FAIL_PNG_SEQ = 0;

sub capture {
    my (%opts) = @_;
    my @cmd = ('grim');
    push @cmd, '-c' if $opts{cursor};
    if (defined $opts{region}) {
        my $g = ref($opts{region}) eq 'ARRAY'
            ? sprintf('%d,%d %dx%d', @{$opts{region}})
            : $opts{region};
        push @cmd, '-g', $g;
    }
    push @cmd, '-o', $opts{output} if defined $opts{output};
    push @cmd, '-s', $opts{scale}  if defined $opts{scale};
    push @cmd, '-t', 'ppm', '-';

    local $SIG{CHLD} = 'DEFAULT';
    pipe(my $r_fh, my $w_fh) or die "capture: pipe: $!";
    my $pid = fork();
    die "capture: fork: $!" unless defined $pid;
    if ($pid == 0) {
        close($r_fh);
        open(STDOUT, '>&', $w_fh) or POSIX::_exit(126);
        WlfzTest::_setup_child_env($opts{env});
        exec(@cmd) or POSIX::_exit(127);
    }
    close($w_fh);
    binmode($r_fh);
    local $/;
    my $data = <$r_fh>;
    close($r_fh);
    waitpid($pid, 0);
    my $rc = $?;
    die "capture: grim exited with status $rc\n" if $rc != 0;

    return __PACKAGE__->from_ppm($data);
}

sub from_ppm {
    my ($class, $ppm) = @_;
    die "capture: empty PPM data\n" unless defined $ppm && length $ppm;
    # Strip optional P6 comments while parsing header: P6 W H MAXVAL <single ws>
    my $pos = 0;
    my @hdr;
    while (@hdr < 4) {
        pos($ppm) = $pos;
        if ($ppm =~ /\G(?:\s|#[^\n]*\n)+/gc) {
            $pos = pos($ppm);
        }
        if ($ppm =~ /\G(\S+)/gc) {
            push @hdr, $1;
            $pos = pos($ppm);
        } else {
            die "capture: malformed PPM header\n";
        }
    }
    die "capture: expected P6 PPM, got '$hdr[0]'\n" unless $hdr[0] eq 'P6';
    die "capture: unsupported PPM maxval '$hdr[3]'\n" unless $hdr[3] == 255;
    $pos++ if substr($ppm, $pos, 1) =~ /\s/;
    my ($w, $h) = ($hdr[1] + 0, $hdr[2] + 0);
    my $raw = substr($ppm, $pos);
    my $want_len = $w * $h * 3;
    die "capture: truncated PPM ($w x $h: got " . length($raw) . ", want $want_len)\n"
        if length($raw) < $want_len;
    return bless {
        width  => $w,
        height => $h,
        data   => $raw,
    }, $class;
}

sub width  { return $_[0]->{width}; }
sub height { return $_[0]->{height}; }

sub _rgb {
    my ($self, $x, $y) = @_;
    die "capture: pixel ($x, $y) out of bounds ($self->{width}x$self->{height})\n"
        if $x < 0 || $y < 0 || $x >= $self->{width} || $y >= $self->{height};
    my $off = ($y * $self->{width} + $x) * 3;
    return unpack('CCC', substr($self->{data}, $off, 3));
}

sub pixel {
    my ($self, $x, $y) = @_;
    my ($r, $g, $b) = $self->_rgb($x, $y);
    return sprintf('#%02x%02x%02x', $r, $g, $b);
}

sub _norm_hex {
    my ($c) = @_;
    $c =~ s/^#//;
    $c = substr($c, 2, 6) if length($c) == 8;    # drop alpha if AARRGGBB
    die "capture: bad hex colour '$c'\n" unless $c =~ /^[0-9a-fA-F]{6}$/;
    return '#' . lc($c);
}

sub _hex_to_rgb {
    my ($hex) = @_;
    $hex = _norm_hex($hex);
    return map { hex($_) } ($hex =~ /^#(..)(..)(..)$/);
}

sub _rgb_match {
    my ($r1, $g1, $b1, $r2, $g2, $b2, $tol) = @_;
    return abs($r1 - $r2) <= $tol && abs($g1 - $g2) <= $tol && abs($b1 - $b2) <= $tol;
}

sub region_colors {
    my ($self, @args) = @_;
    my ($rx, $ry, $rw, $rh);
    if (@args == 1 && ref($args[0]) eq 'ARRAY') {
        ($rx, $ry, $rw, $rh) = @{$args[0]};
    } elsif (@args == 4) {
        ($rx, $ry, $rw, $rh) = @args;
    } else {
        ($rx, $ry, $rw, $rh) = (0, 0, $self->{width}, $self->{height});
    }
    die "capture: region ($rx,$ry ${rw}x${rh}) out of bounds ($self->{width}x$self->{height})\n"
        if $rx < 0 || $ry < 0 || $rw <= 0 || $rh <= 0
        || $rx + $rw > $self->{width} || $ry + $rh > $self->{height};

    my %counts;
    for my $y ($ry .. $ry + $rh - 1) {
        my $row_off = ($y * $self->{width} + $rx) * 3;
        for my $dx (0 .. $rw - 1) {
            my ($r, $g, $b) = unpack('CCC', substr($self->{data}, $row_off + $dx * 3, 3));
            $counts{sprintf('#%02x%02x%02x', $r, $g, $b)}++;
        }
    }
    my @unique = sort keys %counts;
    my ($dominant) = sort { $counts{$b} <=> $counts{$a} || $a cmp $b } @unique;
    my ($qx1, $qx2) = (int($rw / 4), int($rw * 3 / 4));
    my ($qy1, $qy2) = (int($rh / 4), int($rh * 3 / 4));
    return {
        counts    => \%counts,
        dominant  => $dominant,
        unique    => \@unique,
        total     => $rw * $rh,
        quadrants => {
            tl => $self->pixel($rx + $qx1, $ry + $qy1),
            tr => $self->pixel($rx + $qx2, $ry + $qy1),
            bl => $self->pixel($rx + $qx1, $ry + $qy2),
            br => $self->pixel($rx + $qx2, $ry + $qy2),
        },
    };
}

# Map logical surface pixel (sx, sy) in [0..dw-1] x [0..dh-1] back to the
# pre-transform buffer pixel (bx, by) in [0..bw-1] x [0..bh-1] for a buffer
# submitted with `wl_surface.set_buffer_transform($tr)`.
sub _logical_to_buffer {
    my ($sx, $sy, $dw, $dh, $tr) = @_;
    return ($sx,           $sy)           if $tr == 0;    # normal
    return ($sy,           $dw - 1 - $sx) if $tr == 1;    # 90 (buffer rotated 90 CCW -> display 90 CW)
    return ($dw - 1 - $sx, $dh - 1 - $sy) if $tr == 2;    # 180
    return ($dh - 1 - $sy, $sx)           if $tr == 3;    # 270 (buffer rotated 270 CCW -> display 90 CCW)
    return ($dw - 1 - $sx, $sy)           if $tr == 4;    # flipped
    return ($sy,           $sx)           if $tr == 5;    # flipped-90
    return ($sx,           $dh - 1 - $sy) if $tr == 6;    # flipped-180
    return ($dh - 1 - $sy, $dw - 1 - $sx) if $tr == 7;    # flipped-270
    die "capture: bad transform $tr\n";
}

sub matches_pattern {
    my ($self, %opts) = @_;
    my $pat = $opts{pattern} // die "matches_pattern: pattern is required\n";
    my $tr = WlfzTest::Client::normalize_transform($opts{transform} // 0);
    my ($rx, $ry, $rw, $rh);
    if ($opts{region}) {
        ($rx, $ry, $rw, $rh) = @{$opts{region}};
    } else {
        $rx = $opts{x} // 0;
        $ry = $opts{y} // 0;
    }
    my ($bw, $bh);
    if (defined($opts{width}) && defined($opts{height})) {
        ($bw, $bh) = ($opts{width}, $opts{height});
    } elsif (defined($rw) && defined($rh)) {
        ($bw, $bh) = ($tr & 1) ? ($rh, $rw) : ($rw, $rh);
    } else {
        my ($dw0, $dh0) = ($self->{width} - $rx, $self->{height} - $ry);
        ($bw, $bh) = ($tr & 1) ? ($dh0, $dw0) : ($dw0, $dh0);
    }
    my ($dw, $dh) = ($tr & 1) ? ($bh, $bw) : ($bw, $bh);
    my $tol = $opts{tolerance} // 0;
    my $inset = $opts{inset} // 0;

    if ($rx < 0 || $ry < 0 || $rx + $dw > $self->{width} || $ry + $dh > $self->{height}) {
        my $msg = "region ($rx,$ry ${dw}x${dh}) out of bounds ($self->{width}x$self->{height})";
        return wantarray ? (0, $msg) : 0;
    }

    my @want_rgb;
    my $cell = $opts{cell} // 8;
    if ($pat eq 'solid') {
        @want_rgb = ([ _hex_to_rgb($opts{color} // '#000000') ]);
    } elsif ($pat eq 'quad') {
        my $cols = $opts{colors} // [ '#ff0000', '#00ff00', '#0000ff', '#ffff00' ];
        die "matches_pattern: quad needs 4 colours\n" unless @$cols == 4;
        @want_rgb = map { [ _hex_to_rgb($_) ] } @$cols;
    } elsif ($pat eq 'checker') {
        my $cols = $opts{colors} // [ '#ffffff', '#000000' ];
        die "matches_pattern: checker needs 2 colours\n" unless @$cols == 2;
        @want_rgb = map { [ _hex_to_rgb($_) ] } @$cols;
    } else {
        die "matches_pattern: unknown pattern '$pat'\n";
    }

    my ($hw, $hh) = (int($bw / 2), int($bh / 2));
    for my $sy ($inset .. $dh - 1 - $inset) {
        for my $sx ($inset .. $dw - 1 - $inset) {
            my ($bx, $by) = _logical_to_buffer($sx, $sy, $dw, $dh, $tr);
            my $wrgb;
            if ($pat eq 'solid') {
                $wrgb = $want_rgb[0];
            } elsif ($pat eq 'quad') {
                my $qi = ($by < $hh ? 0 : 2) + ($bx < $hw ? 0 : 1);
                $wrgb = $want_rgb[$qi];
            } else {
                my $ci = ((int($bx / $cell) + int($by / $cell)) & 1);
                $wrgb = $want_rgb[$ci];
            }
            my ($gr, $gg, $gb) = $self->_rgb($rx + $sx, $ry + $sy);
            if (!_rgb_match($gr, $gg, $gb, @$wrgb, $tol)) {
                my $got = sprintf('#%02x%02x%02x', $gr, $gg, $gb);
                my $exp = sprintf('#%02x%02x%02x', @$wrgb);
                my $msg = sprintf(
                    'pattern %s (buf %dx%d, tr=%d) mismatch at offset (%d,%d) [img (%d,%d)]: got %s, expected %s',
                    $pat, $bw, $bh, $tr, $sx, $sy, $rx + $sx, $ry + $sy, $got, $exp);
                if ($pat eq 'quad') {
                    my $q = $self->region_colors($rx, $ry, $dw, $dh)->{quadrants};
                    $msg .= sprintf(' (quadrants tl=%s tr=%s bl=%s br=%s)',
                        $q->{tl}, $q->{tr}, $q->{bl}, $q->{br});
                }
                return wantarray ? (0, $msg) : 0;
            }
        }
    }
    return wantarray ? (1, '') : 1;
}

sub _png_chunk {
    my ($type, $data) = @_;
    return pack('N', length($data)) . $type . $data . pack('N', crc32($type . $data));
}

sub save_png {
    my ($self, $path) = @_;
    my ($w, $h) = ($self->{width}, $self->{height});
    my $stride = $w * 3;
    my $scanlines = '';
    for my $y (0 .. $h - 1) {
        $scanlines .= "\x00" . substr($self->{data}, $y * $stride, $stride);
    }
    my $ihdr = pack('NNCCCCC', $w, $h, 8, 2, 0, 0, 0);    # 8-bit truecolour RGB
    my $idat = compress($scanlines, 6);
    my $png = "\x89PNG\r\n\x1a\n"
        . _png_chunk('IHDR', $ihdr)
        . _png_chunk('IDAT', $idat)
        . _png_chunk('IEND', '');
    open(my $fh, '>', $path) or die "capture: cannot write $path: $!";
    binmode($fh);
    print $fh $png;
    close($fh) or die "capture: close $path: $!";
    return $path;
}

sub _save_failure_png {
    my ($self, $name) = @_;
    my $dir = (defined($ENV{OUT_DIR}) && -d $ENV{OUT_DIR}) ? $ENV{OUT_DIR}
            : (defined($ENV{OUTDIR})  && -d $ENV{OUTDIR})  ? $ENV{OUTDIR}
            : '.';
    my $stem = basename($0);
    $stem =~ s/\.t$//;
    my $slug = lc($name // 'fail');
    $slug =~ s/[^a-z0-9]+/-/g;
    $slug =~ s/^-+|-+$//g;
    $slug = substr($slug, 0, 40) if length($slug) > 40;
    my $n = ++$FAIL_PNG_SEQ;
    my $path = sprintf('%s/%s-fail-%02d%s.png', $dir, $stem, $n, length($slug) ? "-$slug" : '');
    eval { $self->save_png($path); 1 } or return undef;
    return $path;
}

sub ok_pattern {
    my ($self, $name, %opts) = @_;
    my ($ok, $err) = $self->matches_pattern(%opts);
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    my $pass = Test::More->builder->ok($ok, $name // "matches $opts{pattern} pattern");
    unless ($pass) {
        my $png = $self->_save_failure_png($name);
        Test::More::diag($err . (defined($png) ? "\nsaved failure PNG: $png" : ''));
    }
    return $pass;
}

sub ok_pixel {
    my ($self, $x, $y, $want, $name, %opts) = @_;
    my ($gr, $gg, $gb) = $self->_rgb($x, $y);
    my $got = sprintf('#%02x%02x%02x', $gr, $gg, $gb);
    my $exp = _norm_hex($want);
    my ($er, $eg, $eb) = _hex_to_rgb($exp);
    my $tol = $opts{tolerance} // 0;
    my $ok = _rgb_match($gr, $gg, $gb, $er, $eg, $eb, $tol);
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    my $pass = Test::More->builder->ok($ok, $name // "pixel ($x,$y) is $exp");
    unless ($pass) {
        my $png = $self->_save_failure_png($name // "pixel-$x-$y");
        Test::More::diag("pixel ($x,$y): got $got, expected $exp"
            . ($tol ? " (tol $tol)" : '')
            . (defined($png) ? "\nsaved failure PNG: $png" : ''));
    }
    return $pass;
}

sub ok_region_eq {
    my ($self, $r1, $r2, $name, %opts) = @_;
    my ($x1, $y1, $w, $h) = @$r1;
    my ($x2, $y2, $w2, $h2) = @$r2;
    die "ok_region_eq: region sizes differ (${w}x${h} vs ${w2}x${h2})\n"
        if $w != $w2 || $h != $h2;
    my $tol = $opts{tolerance} // 0;
    my ($ok, $err) = (1, '');
    OUTER: for my $dy (0 .. $h - 1) {
        for my $dx (0 .. $w - 1) {
            my @c1 = $self->_rgb($x1 + $dx, $y1 + $dy);
            my @c2 = $self->_rgb($x2 + $dx, $y2 + $dy);
            if (!_rgb_match(@c1, @c2, $tol)) {
                my $p1 = sprintf('#%02x%02x%02x', @c1);
                my $p2 = sprintf('#%02x%02x%02x', @c2);
                $ok = 0;
                $err = "regions differ at offset ($dx,$dy): ($x1+$dx,$y1+$dy)=$p1 vs ($x2+$dx,$y2+$dy)=$p2"
                    . ($tol ? " (tol $tol)" : '');
                last OUTER;
            }
        }
    }
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    my $pass = Test::More->builder->ok($ok, $name // 'regions match');
    unless ($pass) {
        my $png = $self->_save_failure_png($name);
        Test::More::diag($err . (defined($png) ? "\nsaved failure PNG: $png" : ''));
    }
    return $pass;
}

1;
