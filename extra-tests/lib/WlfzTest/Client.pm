package WlfzTest::Client;
# Interactive Wayland client wrapper around `wlfz-client --interactive`, plus
# short setup helpers for patterned shm buffers and common surface roles.
use strict;
use warnings;
use v5.10;
use File::Basename qw(dirname);
use File::Temp qw(tempfile);
use IO::Select;
use JSON::XS;
use POSIX qw(:sys_wait_h);
use Time::HiRes qw(sleep time);

my %TRANSFORM = (
    'normal'      => 0,
    '90'          => 1,
    '180'         => 2,
    '270'         => 3,
    'flipped'     => 4,
    'flipped-90'  => 5, 'flipped_90'  => 5,
    'flipped-180' => 6, 'flipped_180' => 6,
    'flipped-270' => 7, 'flipped_270' => 7,
);

my %DEFAULT_VER = (
    wl_compositor                   => 6,
    wl_subcompositor                => 1,
    wl_shm                          => 1,
    wl_seat                         => 5,
    xdg_wm_base                     => 5,
    zwlr_layer_shell_v1               => 4,
    zwlr_virtual_pointer_manager_v1   => 1,
    wp_single_pixel_buffer_manager_v1 => 1,
    wp_alpha_modifier_v1              => 1,
    wp_viewporter                     => 1,
);

my %LAYER_NUM = (
    background => 0,
    bottom     => 1,
    top        => 2,
    overlay    => 3,
);

my %ANCHOR_BIT = (
    top    => 1,
    bottom => 2,
    left   => 4,
    right  => 8,
);

sub normalize_transform {
    my ($tr) = @_;
    return 0 unless defined $tr;
    return $tr + 0 if $tr =~ /^[0-7]$/;
    my $lc = lc($tr);
    return $TRANSFORM{$lc} if exists $TRANSFORM{$lc};
    die "wl_client: unknown wl_output_transform '$tr'\n";
}

sub _clean_hex {
    my ($c) = @_;
    $c =~ s/^#//;
    die "wl_client: bad hex colour '$c'\n" unless $c =~ /^[0-9a-fA-F]{6}(?:[0-9a-fA-F]{2})?$/;
    return lc($c);
}

sub _surf_name {
    my ($s) = @_;
    return ref($s) eq 'HASH' ? $s->{surface} : $s;
}

sub new {
    my ($class, %opts) = @_;
    my $client = WlfzTest::wlfz_client_path();
    die "wl_client: no wlfz-client at $client\n" unless -x $client;
    die "wl_client: sway is not running\n" unless defined SwayRig::Process::current_pid();

    my @tmp = (defined($ENV{SWAY_RIG_TMPDIR}) && -d $ENV{SWAY_RIG_TMPDIR})
        ? (DIR => $ENV{SWAY_RIG_TMPDIR}) : (TMPDIR => 1);
    my ($lfh, $lfile) = tempfile('wlfz-inter-log-XXXXX', @tmp, UNLINK => 1);
    close($lfh);

    my @argv = ($client, '--interactive',
        '--ctl-policy', $opts{ctl_policy} // WlfzTest::_ctl_policy());
    push @argv, '--trace' if $opts{trace};

    pipe(my $in_r, my $in_w) or die "pipe: $!";
    pipe(my $out_r, my $out_w) or die "pipe: $!";
    my $start = time;
    my $cpid = fork();
    die "fork: $!" unless defined $cpid;
    if ($cpid == 0) {
        close($in_w);
        close($out_r);
        open(STDIN, '<&', $in_r) or POSIX::_exit(126);
        open(STDOUT, '>&', $out_w) or POSIX::_exit(126);
        open(STDERR, '>', $lfile) or POSIX::_exit(126);
        WlfzTest::_setup_child_env($opts{env});
        exec(@argv) or POSIX::_exit(127);
    }
    close($in_r);
    close($out_w);

    my $self = bless {
        pid          => $cpid,
        in_w         => $in_w,
        out_r        => $out_r,
        sel          => IO::Select->new($out_r),
        lfile        => $lfile,
        start        => $start,
        timeout      => $opts{timeout} // 20,
        outbuf       => '',
        eof          => 0,
        closed       => 0,
        seq          => 0,
        id_seq       => 0,
        mark_seq     => 0,
        op_count     => 0,
        sent         => [],
        events       => [],
        names        => {},
        marks        => {},
        skips        => [],
        errors       => [],
        dead         => [],
        parse_errors => [],
        bound        => {},
        connected    => {},
        buffers        => {},
        pointers       => {},
        viewports      => {},
        viewport_size  => {},
        alpha_surfaces => {},
        result         => undef,
    }, $class;

    if ($opts{connect} // 1) {
        $self->connect('c0');
    }
    return $self;
}

sub _gen {
    my ($self, $pfx) = @_;
    return $pfx . '_' . (++$self->{id_seq});
}

sub connect {
    my ($self, $ci) = @_;
    $ci //= 'c0';
    return $ci if $self->{connected}{$ci};
    $self->send("connect $ci");
    $self->{connected}{$ci} = 1;
    return $ci;
}

sub send {
    my ($self, @lines) = @_;
    die "wl_client: client is already closed\n" if $self->{closed};
    local $SIG{PIPE} = 'IGNORE';
    my $chunk = '';
    for my $item (@lines) {
        next unless defined $item;
        for my $line (split /\n/, $item) {
            push @{$self->{sent}}, $line;
            $chunk .= "$line\n";
            $self->{op_count}++ unless $line =~ /^\s*(?:#|$)/;
        }
    }
    while (length $chunk) {
        my $n = syswrite($self->{in_w}, $chunk);
        die "wl_client: write to wlfz-client failed: $!\n" unless defined $n && $n > 0;
        substr($chunk, 0, $n) = '';
    }
    return $self;
}

sub _handle_line {
    my ($self, $line) = @_;
    if ($line =~ /^wlfz-mark (\S+)$/) {
        $self->{marks}{$1}++;
    } elsif ($line =~ /^wlfz-obj (c\d) (\S+) ([A-Za-z0-9_?]+)#(\d+)$/) {
        $self->{names}{$2} = { client => $1, iface => $3, id => $4 + 0, op => $self->{op_count} };
    } elsif ($line =~ /^wlfz-ev (c\d) (\S+) ([A-Za-z0-9_?]+)#(\d+)\.([A-Za-z0-9_]+)\((.*)\)$/) {
        push @{$self->{events}}, {
            seq    => scalar(@{$self->{events}}),
            op     => $self->{op_count},
            client => $1,
            name   => ($2 eq '-' ? undef : $2),
            iface  => $3,
            id     => $4 + 0,
            event  => $5,
            args   => $6,
        };
    } elsif ($line =~ /^wlfz-skip (\d+) (\S+)$/) {
        push @{$self->{skips}}, [ $1 + 0, "skip:$2" ];
    } elsif ($line =~ /^wlfz-error (c\d) ([A-Za-z0-9_?]+)#(\d+) (\d+) (.*)$/) {
        push @{$self->{errors}}, { client => $1, interface => $2, object_id => $3 + 0,
            code => $4 + 0, message => $5 };
    } elsif ($line =~ /^wlfz-dead (c\d) (.*)$/) {
        push @{$self->{dead}}, { client => $1, error => $2 };
    } elsif ($line =~ /^wlfz-parse-error (\d+) (.*)$/) {
        push @{$self->{parse_errors}}, { line => $1 + 0, message => $2 };
    } elsif ($line =~ /^wlfz-result (\{.*\})$/) {
        $self->{result} = eval { decode_json($1) };
    }
}

sub _read_more {
    my ($self, $timeout) = @_;
    return 0 if $self->{eof};
    return 0 unless $self->{sel}->can_read($timeout);
    my $n = sysread($self->{out_r}, $self->{outbuf}, 65536, length $self->{outbuf});
    if (!$n) {
        $self->{eof} = 1;
        if (length $self->{outbuf}) {
            my $tail = $self->{outbuf};
            $self->{outbuf} = '';
            $self->_handle_line($tail);
        }
        return 0;
    }
    while ($self->{outbuf} =~ s/\A([^\n]*)\n//) {
        $self->_handle_line($1);
    }
    return 1;
}

sub wait_mark {
    my ($self, $name, %opts) = @_;
    my $deadline = time + ($opts{timeout} // $self->{timeout});
    while (!$self->{marks}{$name}) {
        my $left = $deadline - time;
        die "wl_client: timed out waiting for mark '$name'\n" if $left <= 0;
        if ($self->{eof}) {
            die "wl_client: EOF before mark '$name'\n";
        }
        $self->_read_more($left);
    }
    return 1;
}

sub mark {
    my ($self, $name, %opts) = @_;
    $name //= 'm' . (++$self->{mark_seq});
    my $op = defined($opts{client}) ? "mark $name $opts{client}" : "mark $name";
    $self->send($op);
    return $self->wait_mark($name, %opts);
}

sub sync {
    my ($self, $name, %opts) = @_;
    return $self->mark($name, %opts);
}

sub _match_event {
    my ($self, $e, $what) = @_;
    return 1 unless defined $what;
    if (ref($what) eq 'ARRAY') {
        for my $w (@$what) {
            return 1 if $self->_match_event($e, $w);
        }
        return 0;
    }
    my ($obj, $ev) = split(/\./, $what, 2);
    return 0 if defined($ev) && $e->{event} ne $ev;
    if (defined $obj) {
        my $n = $self->{names}{$obj};
        if ($n) {
            return 0 unless $e->{id} == $n->{id} && $e->{iface} eq $n->{iface}
                && (!defined($n->{client}) || $e->{client} eq $n->{client});
        } elsif (defined($e->{name}) && $e->{name} eq $obj) {
            return 1;
        } else {
            return 0 unless $e->{iface} eq $obj;
        }
    }
    return 1;
}

sub events {
    my ($self, $what, %opts) = @_;
    my $after = $opts{after} // $opts{since};
    return grep {
        (!defined($after) || $_->{seq} > $after)
        && $self->_match_event($_, $what)
    } @{$self->{events}};
}

sub wait_event {
    my ($self, $what, %opts) = @_;
    my $deadline = time + ($opts{timeout} // $self->{timeout});
    my $after = $opts{after} // $opts{since};
    while (1) {
        my @m = $self->events($what, defined($after) ? (after => $after) : ());
        return $m[0] if @m;
        my $left = $deadline - time;
        return undef if $left <= 0 || $self->{eof};
        $self->_read_more($left);
    }
}

sub bind {
    my ($self, $iface, $ver, %opts) = @_;
    my $ci = $opts{client} // 'c0';
    $self->connect($ci);
    $ver //= $DEFAULT_VER{$iface} // 1;
    if (!defined($opts{name}) && !defined($opts{k}) && $self->{bound}{$ci}{$iface}) {
        return $self->{bound}{$ci}{$iface};
    }
    my $name = $opts{name} // $self->_gen($iface);
    my $spec = defined($opts{k}) ? "$iface\@$opts{k}" : $iface;
    $self->send("bind $ci $name $spec $ver");
    $self->{bound}{$ci}{$iface} = $name unless defined($opts{name}) || defined($opts{k});
    return $name;
}

sub buffer {
    my ($self, %opts) = @_;
    my $ci = $opts{client} // 'c0';
    my $w = $opts{width}  // ($opts{size} ? $opts{size}[0] : 100);
    my $h = $opts{height} // ($opts{size} ? $opts{size}[1] : 100);
    my $pat = $opts{pattern} // 'solid';
    my $fmt = $opts{format} // 0;    # WL_SHM_FORMAT_ARGB8888
    my $stride = $w * 4;
    my $size = $stride * $h;

    my $fd_tok;
    if ($pat eq 'solid') {
        my $col = _clean_hex($opts{color} // '000000');
        $fd_tok = "h:shm:solid:${w}x${h}:$col";
    } elsif ($pat eq 'quad') {
        if ($opts{colors}) {
            my @c = map { _clean_hex($_) } @{$opts{colors}};
            die "wl_client: quad pattern needs 4 colours\n" unless @c == 4;
            $fd_tok = "h:shm:quad:${w}x${h}:" . join(':', @c);
        } else {
            $fd_tok = "h:shm:quad:${w}x${h}";
        }
    } elsif ($pat eq 'checker') {
        my $cell = $opts{cell} // 8;
        if ($opts{colors}) {
            my @c = map { _clean_hex($_) } @{$opts{colors}};
            die "wl_client: checker pattern needs 2 colours\n" unless @c == 2;
            $fd_tok = "h:shm:checker:${w}x${h}:$cell:$c[0]:$c[1]";
        } else {
            $fd_tok = "h:shm:checker:${w}x${h}:$cell";
        }
    } else {
        die "wl_client: unknown buffer pattern '$pat'\n";
    }

    my $shm = $self->bind('wl_shm', 1, client => $ci);
    my $pool = $self->_gen('pool');
    my $buf = $opts{name} // $self->_gen('buf');
    $self->send(
        "req $shm.create_pool new:$pool $fd_tok i:$size",
        "req $pool.create_buffer new:$buf i:0 i:$w i:$h i:$stride u:$fmt",
        "req $pool.destroy",
    );
    $self->{buffers}{$buf} = { width => $w, height => $h, pattern => $pat, client => $ci };
    return $buf;
}

sub _norm_u32 {
    my ($v) = @_;
    $v = 0 if $v < 0;
    $v = 1 if $v > 1;
    return int($v * 0xFFFFFFFF + 0.5);
}

sub single_pixel_buffer {
    my ($self, %opts) = @_;
    my $ci = $opts{client} // 'c0';
    my ($r, $g, $b, $a);
    if (defined $opts{color}) {
        my $hex = _clean_hex($opts{color});
        my ($ah, $rh, $gh, $bh) = length($hex) == 8
            ? ($hex =~ /^(..)(..)(..)(..)$/)
            : ('ff', $hex =~ /^(..)(..)(..)$/);
        ($r, $g, $b, $a) = map { hex($_) * 0x01010101 } ($rh, $gh, $bh, $ah);
    } elsif ($opts{raw}) {
        ($r, $g, $b, $a) = map { ($opts{$_} // 0) + 0 } qw(r g b a);
    } else {
        ($r, $g, $b) = map { _norm_u32($opts{$_} // 0) } qw(r g b);
        $a = _norm_u32($opts{a} // 1);
    }
    my $mgr = $self->bind('wp_single_pixel_buffer_manager_v1', 1, client => $ci);
    my $buf = $opts{name} // $self->_gen('spb');
    $self->send("req $mgr.create_u32_rgba_buffer new:$buf u:$r u:$g u:$b u:$a");
    $self->{buffers}{$buf} = { width => 1, height => 1, pattern => 'single_pixel', client => $ci };
    return $buf;
}

sub viewport {
    my ($self, $target, %opts) = @_;
    my $ci = $opts{client} // 'c0';
    my $surf = _surf_name($target);
    my $vp = $self->{viewports}{$surf};
    if (!$vp) {
        my $vpm = $self->bind('wp_viewporter', 1, client => $ci);
        $vp = $self->_gen('vp');
        $self->send("req $vpm.get_viewport new:$vp o:$surf");
        $self->{viewports}{$surf} = $vp;
    }
    if (defined($opts{width}) && defined($opts{height})) {
        my ($w, $h) = ($opts{width} + 0, $opts{height} + 0);
        $self->send("req $vp.set_destination i:$w i:$h");
        if ($w > 0 && $h > 0) {
            $self->{viewport_size}{$surf} = [ $w, $h ];
        } else {
            delete $self->{viewport_size}{$surf};
        }
    }
    if ($opts{commit}) {
        $self->send("req $surf.commit");
        $self->sync() if $opts{sync} // 1;
    }
    return $vp;
}

sub alpha_modifier {
    my ($self, $target, $mult, %opts) = @_;
    my $ci = $opts{client} // 'c0';
    my $surf = _surf_name($target);
    my $as = $self->{alpha_surfaces}{$surf};
    if (!$as) {
        my $mgr = $self->bind('wp_alpha_modifier_v1', 1, client => $ci);
        $as = $self->_gen('alpha');
        $self->send("req $mgr.get_surface new:$as o:$surf");
        $self->{alpha_surfaces}{$surf} = $as;
    }
    my $u = $opts{raw} ? ($mult + 0) : _norm_u32($mult);
    my @ops = ("req $as.set_multiplier u:$u");
    if ($opts{commit} // 1) {
        if (my $vp_sz = $self->{viewport_size}{$surf}) {
            push @ops, "req $surf.damage i:0 i:0 i:$vp_sz->[0] i:$vp_sz->[1]";
        }
        push @ops, "req $surf.commit";
    }
    $self->send(@ops);
    $self->sync() if ($opts{commit} // 1) && ($opts{sync} // 1);
    return $as;
}

sub _resolve_buffer {
    my ($self, %opts) = @_;
    if (defined $opts{buffer}) {
        return ref($opts{buffer}) eq 'HASH'
            ? $self->buffer(%{$opts{buffer}}, ($opts{client} ? (client => $opts{client}) : ()))
            : $opts{buffer};
    }
    return $self->buffer(%opts);
}

sub attach {
    my ($self, $target, $buf, %opts) = @_;
    my $surf = _surf_name($target);
    if (ref($buf) eq 'HASH') {
        $buf = $self->buffer(%$buf, ($opts{client} ? (client => $opts{client}) : ()));
    }
    my $tr = defined($opts{transform}) ? normalize_transform($opts{transform}) : undef;
    my $meta = $self->{buffers}{$buf};
    my ($bw, $bh) = $meta ? ($meta->{width}, $meta->{height}) : ($opts{width} // 100, $opts{height} // 100);
    my ($dw, $dh) = (defined($tr) && ($tr & 1)) ? ($bh, $bw) : ($bw, $bh);
    if (my $vp_sz = $self->{viewport_size}{$surf}) {
        ($dw, $dh) = @$vp_sz unless defined($opts{width}) || defined($opts{height});
    }

    my @ops;
    push @ops, "req $surf.set_buffer_transform i:$tr" if defined $tr;
    push @ops, "req $surf.set_buffer_scale i:$opts{scale}" if defined $opts{scale};
    push @ops, "req $surf.attach o:$buf i:0 i:0";
    push @ops, "req $surf.damage i:0 i:0 i:$dw i:$dh";
    push @ops, "req $surf.commit";
    $self->send(@ops);
    $self->sync() if $opts{sync} // 1;
    return $buf;
}

sub toplevel {
    my ($self, %opts) = @_;
    my $ci = $opts{client} // 'c0';
    my $comp = $self->bind('wl_compositor', 6, client => $ci);
    my $wm = $self->bind('xdg_wm_base', 5, client => $ci);
    my $pfx = $opts{name} // $self->_gen('tl');
    my ($s, $xs, $tl) = ("${pfx}_s", "${pfx}_xs", $pfx);
    my $buf = $self->_resolve_buffer(width => 200, height => 200, pattern => 'solid',
        color => '000000', %opts, client => $ci);

    my @ops = (
        "req $comp.create_surface new:$s",
        "req $wm.get_xdg_surface new:$xs o:$s",
        "req $xs.get_toplevel new:$tl",
    );
    push @ops, "req $tl.set_app_id s:\"$opts{app_id}\"" if defined $opts{app_id};
    push @ops, "req $tl.set_title s:\"$opts{title}\"" if defined $opts{title};
    push @ops, "req $s.commit";
    $self->send(@ops);
    $self->sync();

    $self->send("req $xs.ack_configure u:\$ev!:$xs.configure.0");
    if ($opts{viewport}) {
        my ($vw, $vh) = @{$opts{viewport}};
        $self->viewport($s, width => $vw, height => $vh, client => $ci);
    }
    if (defined $opts{alpha}) {
        $self->alpha_modifier($s, $opts{alpha}, commit => 0, client => $ci);
    }
    $self->attach($s, $buf,
        (defined($opts{transform}) ? (transform => $opts{transform}) : ()),
        (defined($opts{scale}) ? (scale => $opts{scale}) : ()),
        sync => ($opts{sync} // 1),
    );
    return { surface => $s, xdg_surface => $xs, toplevel => $tl, buffer => $buf };
}

sub ack_configure {
    my ($self, $target, %opts) = @_;
    my $xs = ref($target) eq 'HASH' ? $target->{xdg_surface} : $target;
    my $surf = ref($target) eq 'HASH' ? $target->{surface} : undef;
    my @ops = ("req $xs.ack_configure u:\$ev:$xs.configure.0");
    push @ops, "req $surf.commit" if defined($surf) && ($opts{commit} // 1);
    $self->send(@ops);
    $self->sync() if $opts{sync} // 1;
    return $self;
}

sub subsurface {
    my ($self, $parent, %opts) = @_;
    my $ci = $opts{client} // 'c0';
    my $psurf = _surf_name($parent);
    my $comp = $self->bind('wl_compositor', 6, client => $ci);
    my $subc = $self->bind('wl_subcompositor', 1, client => $ci);
    my $pfx = $opts{name} // $self->_gen('sub');
    my ($s, $sub) = ("${pfx}_s", $pfx);
    my $x = $opts{x} // 0;
    my $y = $opts{y} // 0;
    my $desync = $opts{desync} // 1;

    my @ops = (
        "req $comp.create_surface new:$s",
        "req $subc.get_subsurface new:$sub o:$s o:$psurf",
        "req $sub.set_position i:$x i:$y",
    );
    push @ops, "req $sub.set_desync" if $desync;
    $self->send(@ops);

    if ($opts{viewport}) {
        my ($vw, $vh) = @{$opts{viewport}};
        $self->viewport($s, width => $vw, height => $vh, client => $ci);
    }
    if (defined $opts{alpha}) {
        $self->alpha_modifier($s, $opts{alpha}, commit => 0, client => $ci);
    }
    my $buf;
    if (defined($opts{buffer}) || defined($opts{pattern}) || defined($opts{width})) {
        $buf = $self->_resolve_buffer(%opts, client => $ci);
        $self->attach($s, $buf,
            (defined($opts{transform}) ? (transform => $opts{transform}) : ()),
            (defined($opts{scale}) ? (scale => $opts{scale}) : ()),
            sync => 0,
        );
    }
    $self->send("req $psurf.commit");
    $self->sync() if $opts{sync} // 1;
    return { surface => $s, subsurface => $sub, buffer => $buf };
}

sub pointer {
    my ($self, %opts) = @_;
    my $ci = $opts{client} // 'c0';
    return $self->{pointers}{$ci} if !$opts{name} && $self->{pointers}{$ci};
    my $seat = $self->bind('wl_seat', 5, client => $ci);
    if ($opts{virtual} // 1) {
        my $vpm = $self->bind('zwlr_virtual_pointer_manager_v1', 1, client => $ci);
        my $vp = $self->_gen('vptr');
        $self->send("req $vpm.create_virtual_pointer o:$seat new:$vp");
        $self->sync();
    }
    my $ptr = $opts{name} // $self->_gen('ptr');
    $self->send("req $seat.get_pointer new:$ptr");
    $self->sync();
    $self->{pointers}{$ci} = $ptr unless $opts{name};
    return $ptr;
}

sub cursor {
    my ($self, %opts) = @_;
    my $ci = $opts{client} // 'c0';
    my $comp = $self->bind('wl_compositor', 6, client => $ci);
    my $s = $opts{name} // $self->_gen('cur');
    $self->send("req $comp.create_surface new:$s");
    if ($opts{viewport}) {
        my ($vw, $vh) = @{$opts{viewport}};
        $self->viewport($s, width => $vw, height => $vh, client => $ci);
    }
    if (defined $opts{alpha}) {
        $self->alpha_modifier($s, $opts{alpha}, commit => 0, client => $ci);
    }
    my $buf;
    if (defined($opts{buffer}) || defined($opts{pattern}) || defined($opts{width})) {
        $buf = $self->_resolve_buffer(%opts, client => $ci);
        $self->attach($s, $buf,
            (defined($opts{transform}) ? (transform => $opts{transform}) : ()),
            (defined($opts{scale}) ? (scale => $opts{scale}) : ()),
            sync => ($opts{set} ? 0 : ($opts{sync} // 1)),
        );
    }
    my $res = { surface => $s, buffer => $buf };
    if ($opts{set} || defined $opts{serial}) {
        $self->set_cursor($res, %opts);
    }
    return $res;
}

sub set_cursor {
    my ($self, $cur, %opts) = @_;
    my $ci = $opts{client} // 'c0';
    my $ptr = $opts{pointer} // $self->pointer(client => $ci);
    my $hx = $opts{hotspot} ? $opts{hotspot}[0] : ($opts{hotspot_x} // 0);
    my $hy = $opts{hotspot} ? $opts{hotspot}[1] : ($opts{hotspot_y} // 0);
    my $surf = defined($cur) ? _surf_name($cur) : 'null';
    my $serial_arg;
    if (defined $opts{serial}) {
        $serial_arg = "u:$opts{serial}";
    } else {
        if (!$self->events("$ptr.enter")) {
            $self->wait_event("$ptr.enter", timeout => $opts{timeout} // $self->{timeout})
                or die "wl_client: timed out waiting for $ptr.enter before set_cursor\n";
        }
        $serial_arg = "u:\$ev:$ptr.enter.0";
    }
    $self->send("req $ptr.set_cursor $serial_arg o:$surf i:$hx i:$hy");
    $self->sync() if $opts{sync} // 1;
    return 1;
}

sub popup {
    my ($self, $parent, %opts) = @_;
    my $ci = $opts{client} // 'c0';
    my $pxs = ref($parent) eq 'HASH' ? $parent->{xdg_surface} : $parent;
    my $comp = $self->bind('wl_compositor', 6, client => $ci);
    my $wm = $self->bind('xdg_wm_base', 5, client => $ci);
    my $w = $opts{width} // 100;
    my $h = $opts{height} // 50;
    my ($ax, $ay, $aw, $ah) = $opts{anchor_rect}
        ? @{$opts{anchor_rect}}
        : ($opts{x} // 0, $opts{y} // 0, 1, 1);

    my $pfx = $opts{name} // $self->_gen('pp');
    my ($pos, $s, $xs, $pp) = ("${pfx}_pos", "${pfx}_s", "${pfx}_xs", $pfx);
    my $buf = $self->_resolve_buffer(width => $w, height => $h, pattern => 'solid',
        color => 'ffffff', %opts, client => $ci);

    my $anchor = $opts{anchor} // 5;      # top_left: anchor at (x, y)
    my $gravity = $opts{gravity} // 8;    # bottom_right: place popup top-left at anchor
    my @ops = (
        "req $wm.create_positioner new:$pos",
        "req $pos.set_size i:$w i:$h",
        "req $pos.set_anchor_rect i:$ax i:$ay i:$aw i:$ah",
        "req $pos.set_anchor u:$anchor",
        "req $pos.set_gravity u:$gravity",
        "req $comp.create_surface new:$s",
        "req $wm.get_xdg_surface new:$xs o:$s",
        "req $xs.get_popup new:$pp o:$pxs o:$pos",
    );
    if ($opts{grab}) {
        my $seat = $self->bind('wl_seat', 5, client => $ci);
        my $ser = defined($opts{serial}) ? "u:$opts{serial}" : 'u:$serial';
        push @ops, "req $pp.grab o:$seat $ser";
    }
    push @ops, "req $s.commit";
    $self->send(@ops);
    $self->sync();

    $self->send("req $xs.ack_configure u:\$ev!:$xs.configure.0");
    $self->attach($s, $buf,
        (defined($opts{transform}) ? (transform => $opts{transform}) : ()),
        sync => ($opts{sync} // 1),
    );
    return { surface => $s, xdg_surface => $xs, popup => $pp, positioner => $pos, buffer => $buf };
}

sub layer_surface {
    my ($self, %opts) = @_;
    my $ci = $opts{client} // 'c0';
    my $comp = $self->bind('wl_compositor', 6, client => $ci);
    my $lshell = $self->bind('zwlr_layer_shell_v1', 4, client => $ci);
    my $w = $opts{width} // 200;
    my $h = $opts{height} // 50;
    my $layer = $opts{layer} // 'top';
    $layer = $LAYER_NUM{lc $layer} // die "wl_client: unknown layer '$layer'\n"
        unless $layer =~ /^[0-3]$/;
    my $anchor = $opts{anchor} // 0;
    if (ref($anchor) eq 'ARRAY') {
        my $bits = 0;
        for my $a (@$anchor) {
            $bits |= $ANCHOR_BIT{lc $a} // die "wl_client: unknown anchor '$a'\n";
        }
        $anchor = $bits;
    }
    my $ns = $opts{namespace} // 'wlfz-layer';
    my $pfx = $opts{name} // $self->_gen('layer');
    my ($s, $ls) = ("${pfx}_s", $pfx);
    my $buf = $self->_resolve_buffer(width => $w, height => $h, pattern => 'solid',
        color => 'ffffff', %opts, client => $ci);

    my @ops = (
        "req $comp.create_surface new:$s",
        "req $lshell.get_layer_surface new:$ls o:$s o:null u:$layer s:\"$ns\"",
        "req $ls.set_size u:$w u:$h",
    );
    push @ops, "req $ls.set_anchor u:$anchor" if $anchor;
    push @ops, "req $ls.set_exclusive_zone i:$opts{exclusive_zone}" if defined $opts{exclusive_zone};
    push @ops, "req $ls.set_keyboard_interactivity u:$opts{keyboard_interactivity}"
        if defined $opts{keyboard_interactivity};
    push @ops, "req $s.commit";
    $self->send(@ops);
    $self->sync();

    $self->send("req $ls.ack_configure u:\$ev!:$ls.configure.0");
    $self->attach($s, $buf,
        (defined($opts{transform}) ? (transform => $opts{transform}) : ()),
        sync => ($opts{sync} // 1),
    );
    return { surface => $s, layer_surface => $ls, buffer => $buf };
}

sub close {
    my ($self, %opts) = @_;
    return $self->{final_result} if $self->{closed};
    $self->{closed} = 1;
    local $SIG{CHLD} = 'DEFAULT';
    CORE::close($self->{in_w}) if $self->{in_w};
    undef $self->{in_w};

    my $deadline = time + ($opts{timeout} // $self->{timeout});
    while (!$self->{eof}) {
        my $left = $deadline - time;
        last if $left <= 0;
        $self->_read_more($left);
    }
    CORE::close($self->{out_r}) if $self->{out_r};
    undef $self->{out_r};

    my ($status, $killed);
    while (1) {
        my $w = waitpid($self->{pid}, WNOHANG);
        if ($w == $self->{pid}) { $status = $?; last; }
        if (time >= $deadline) {
            kill('KILL', $self->{pid});
            waitpid($self->{pid}, 0);
            $killed = 1;
            $status = $?;
            last;
        }
        sleep(0.02);
    }

    my $text = join("\n", @{$self->{sent}}) . "\n";
    my $st = WlfzTest::_sway_status();
    my $r = {
        program    => '(interactive)',
        text       => $text,
        labels     => WlfzTest::_labels($text),
        lines      => [ undef, @{$self->{sent}} ],
        ops        => {},
        events     => $self->{events},
        names      => $self->{names},
        result     => $self->{result},
        log        => WlfzTest::_slurp($self->{lfile}) // '',
        exit       => ($status & 127) ? -($status & 127) : ($status >> 8),
        killed     => $killed ? 1 : 0,
        elapsed    => time - $self->{start},
        sway_alive => $st->{alive},
        sway_why   => $st->{why},
        sway_log   => $st->{alive} ? '' : WlfzTest::_sway_log_tail(30),
    };
    $self->{final_result} = $r;
    return $r;
}

sub DESTROY {
    my ($self) = @_;
    return if $self->{closed};
    local ($@, $!, $?);
    $self->{closed} = 1;
    CORE::close($self->{in_w}) if $self->{in_w};
    CORE::close($self->{out_r}) if $self->{out_r};
    if ($self->{pid}) {
        kill('TERM', $self->{pid});
        for (1 .. 25) {
            return if waitpid($self->{pid}, WNOHANG) == $self->{pid};
            sleep(0.02);
        }
        kill('KILL', $self->{pid});
        waitpid($self->{pid}, 0);
    }
}

1;
