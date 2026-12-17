package WlfzTest;
# Wayland client tests: run a wl-fuzzer program (wlfz-client) against the
# test's sway and check what the client saw.
#
#   use WlfzTest;
#   wlfz_skip_unless_sway();               # before launch_with_config
#   my $pid = launch_with_config($cfg);
#   my $r = wlfz_run('9416-popup-before-parent-map.wlfz');   # or inline text
#   wlfz_ran($r);
#   wlfz_got($r, 'pp.popup_done', to => 'map');
#   wlfz_sway_alive($r);
#
# See README.md, "Wayland client tests".
use strict;
use warnings;
use v5.10;
use Exporter 'import';
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Temp qw(tempfile);
use IO::Handle;
use IO::Select;
use IO::Socket::UNIX;
use JSON::XS;
use POSIX qw(:sys_wait_h);
use Test::More ();
use Time::HiRes qw(sleep time);
use WlfzTest::Client;
use WlfzTest::Capture;

our @EXPORT = qw(
    wlfz_client_path
    wlfz_skip_unless_sway
    wlfz_skip_unless_synth
    wlfz_run
    wl_client
    capture
    wlfz_events
    wlfz_op
    wlfz_ran
    wlfz_got
    wlfz_not_got
    wlfz_op_ok
    wlfz_op_skipped
    wlfz_no_protocol_error
    wlfz_protocol_error
    wlfz_sway_alive
    wlfz_diag
    wlfz_todo
);

my $ROOT = abs_path(dirname(__FILE__) . '/../..');
my $PROGS = "$ROOT/extra-tests/wlfz/progs";
my $DEFAULT_TIMEOUT = 20;

sub wlfz_client_path {
    return $ENV{WLFZ_CLIENT} // "$ROOT/third_party/wl-fuzzer/client/build/wlfz-client";
}

sub _ctl_policy {
    return $ENV{WLFZ_CTL_POLICY} // "$ROOT/third_party/wl-fuzzer/targets/sway/ctl_allowlist.txt";
}

sub _under_sway {
    return defined($INC{'SwayRig/Process.pm'}) && defined(&SwayRig::Process::current_pid);
}

# Skip the whole test unless it runs under the sway rig (not i3) and the
# client is built. Call it before launch_with_config.
sub wlfz_skip_unless_sway {
    if (!_under_sway()) {
        Test::More::plan(skip_all => 'Wayland client test: sway only');
    }
    my $client = wlfz_client_path();
    if (!-x $client) {
        Test::More::plan(skip_all => "wlfz-client not built ($client): "
            . 'git submodule update --init && make wlfz-client');
    }
    return 1;
}

# Skip unless the running sway has the fuzz-only `synth` command (sway
# built with wl-fuzzer's targets/sway/synth-input.patch). Call it after
# launch_with_config; on skip it stops sway first.
sub wlfz_skip_unless_synth {
    my $res = _ipc_command('synth');
    my $err = $res && ref($res) eq 'ARRAY' ? ($res->[0]{error} // '') : 'no reply';
    return 1 if $res && ref($res) eq 'ARRAY' && $err !~ /Unknown\/invalid command/;
    i3test::exit_gracefully(SwayRig::Process::current_pid());
    Test::More::plan(skip_all => "sway has no fuzz-only `synth` command ($err)");
}

# --- sway IPC with a deadline (sway may be dead or hung) ---

sub _ipc_raw {
    my ($type, $payload, $timeout) = @_;
    $timeout //= 2;
    my $path = $ENV{SWAYSOCK} or return undef;
    my $s = IO::Socket::UNIX->new(Peer => $path) or return undef;
    $s->blocking(0);
    my $msg = 'i3-ipc' . pack('LL', length($payload), $type) . $payload;
    my $sel = IO::Select->new($s);
    my $deadline = time + $timeout;
    while (length $msg) {
        my $left = $deadline - time;
        return undef if $left <= 0 || !IO::Select->new($s)->can_write($left);
        my $n = syswrite($s, $msg);
        return undef unless defined $n && $n > 0;
        substr($msg, 0, $n) = '';
    }
    my $buf = '';
    while (1) {
        if (length($buf) >= 14) {
            my ($len) = unpack('L', substr($buf, 6, 4));
            return substr($buf, 14, $len) if length($buf) >= 14 + $len;
        }
        my $left = $deadline - time;
        return undef if $left <= 0 || !$sel->can_read($left);
        my $n = sysread($s, $buf, 65536, length $buf);
        return undef unless $n;
    }
}

sub _ipc_command {
    my ($cmd) = @_;
    my $reply = _ipc_raw(0, $cmd);
    return undef unless defined $reply;
    return eval { decode_json($reply) };
}

# Is sway alive and answering IPC? Reaps a sway that died, so that the rig's
# SIGCHLD handler and exit_gracefully don't trip over it later. sway may
# crash only once it handles the client's hangup, so look twice.
sub _reaped {
    my ($pid) = @_;
    return undef unless waitpid($pid, WNOHANG) == $pid;
    my $st = $?;
    SwayRig::Process::forget_pid($pid);
    return 'sway ' . (($st & 127) ? 'was killed by signal ' . ($st & 127) : 'exited with ' . ($st >> 8));
}

sub _sway_status {
    my $pid = SwayRig::Process::current_pid();
    return { alive => 0, why => 'sway is not running' } unless defined $pid;
    my $answered;
    for my $try (1 .. 3) {
        my $why = _reaped($pid);
        return { alive => 0, why => $why } if defined $why;
        $answered = defined(_ipc_raw(7, '', 2));    # GET_VERSION
        sleep(0.1);
    }
    my $why = _reaped($pid);
    return { alive => 0, why => $why } if defined $why;
    return { alive => 1 } if $answered;
    # hung, or still dying (a sanitizer report takes a while): wait for it,
    # so that the rig's SIGCHLD handler never sees it die later
    for (1 .. 100) {
        $why = _reaped($pid);
        return { alive => 0, why => $why } if defined $why;
        sleep(0.1);
    }
    return { alive => 0, why => 'sway does not answer IPC' };
}

sub _sway_log_tail {
    my ($n) = @_;
    return '' unless defined($ENV{OUTDIR}) && defined($ENV{TESTNAME});
    my $f = "$ENV{OUTDIR}/i3-log-for-$ENV{TESTNAME}";
    open(my $fh, '<', $f) or return '';
    my @l = <$fh>;
    close($fh);
    @l = grep { !/^\d{2}:\d{2}:\d{2}\.\d{3} \[DEBUG\]/ } @l;
    splice(@l, 0, @l - $n) if @l > $n;
    return join('', @l);
}

# --- running a program ---

sub _program_text {
    my ($prog) = @_;
    return ($prog, undef) if $prog =~ /\n/;
    my $path = $prog;
    $path = "$PROGS/$prog" unless $path =~ m{/} || -f $path;
    open(my $fh, '<', $path) or die "wlfz_run: cannot read program $path: $!";
    local $/;
    my $text = <$fh>;
    close($fh);
    return ($text, $path);
}

# Labels: a comment line `#@ NAME` labels the next op line.
sub _labels {
    my ($text) = @_;
    my (%labels, @pending);
    my $ln = 0;
    for my $line (split /\n/, $text, -1) {
        $ln++;
        if ($line =~ /^\s*#@\s*(\S+)/) {
            push @pending, $1;
            next;
        }
        next if $line =~ /^\s*(#|$)/;
        $labels{$_} = $ln for @pending;
        @pending = ();
    }
    return \%labels;
}

sub _setup_child_env {
    my ($extra, $wayland_debug) = @_;
    $ENV{WAYLAND_DEBUG} = 'client' if $wayland_debug;
    # the socket sits next to sway's IPC socket, in its runtime dir
    $ENV{WAYLAND_DISPLAY} = dirname($ENV{SWAYSOCK}) . "/$ENV{WAYLAND_DISPLAY}"
        if defined($ENV{SWAYSOCK}) && defined($ENV{WAYLAND_DISPLAY})
        && $ENV{WAYLAND_DISPLAY} !~ m{^/};
    # x11 ops use $WLFZ_DISPLAY (sway's Xwayland), never $DISPLAY
    $ENV{WLFZ_DISPLAY} = $ENV{DISPLAY} if defined $ENV{DISPLAY};
    delete $ENV{LD_LIBRARY_PATH};
    delete $ENV{ASAN_OPTIONS};
    $ENV{$_} = $extra->{$_} for keys %{$extra // {}};
}

sub wl_client {
    return WlfzTest::Client->new(@_);
}

sub capture {
    return WlfzTest::Capture::capture(@_);
}

# run(PROGRAM, %opts) -> result
#   PROGRAM     program text (anything with a newline) or a file name,
#               looked up in extra-tests/wlfz/progs/ unless it is a path
#   checkpoint  CODE: called with the result-so-far while every window of
#               the program is still mapped (the client waits before it
#               hangs up, `--checkpoint`); query sway from it with cmd/get_tree
#   timeout     seconds before the client is killed (default 20)
#   ctl_policy  ctl allowlist (default: wl-fuzzer's sway allowlist)
#   env         extra environment for the client
sub wlfz_run {
    my ($prog, %opts) = @_;
    my ($text, $path) = _program_text($prog);
    my $client = wlfz_client_path();
    die "wlfz_run: no wlfz-client at $client\n" unless -x $client;
    die "wlfz_run: sway is not running\n" unless defined SwayRig::Process::current_pid();

    my @tmp = (defined($ENV{SWAY_RIG_TMPDIR}) && -d $ENV{SWAY_RIG_TMPDIR})
        ? (DIR => $ENV{SWAY_RIG_TMPDIR}) : (TMPDIR => 1);
    my ($pfh, $pfile) = tempfile('wlfz-prog-XXXXX', @tmp, SUFFIX => '.wlfz', UNLINK => 1);
    print $pfh $text;
    close($pfh);
    my ($rfh, $rfile) = tempfile('wlfz-result-XXXXX', @tmp, UNLINK => 1);
    close($rfh);
    my ($lfh, $lfile) = tempfile('wlfz-log-XXXXX', @tmp, UNLINK => 1);
    close($lfh);

    my $cp = $opts{checkpoint};
    my @argv = ($client, '--trace', '--result', $rfile,
        '--ctl-policy', $opts{ctl_policy} // _ctl_policy());
    push @argv, '--checkpoint' if $cp;
    push @argv, $pfile;

    my $r = {
        program  => $path // '(inline)',
        text     => $text,
        labels   => _labels($text),
        lines    => [ undef, split(/\n/, $text, -1) ],
    };

    # The rig's SIGCHLD handler exits the test when sway dies; a crash is
    # what some of these tests look for, so check sway ourselves.
    local $SIG{CHLD} = 'DEFAULT';
    local $SIG{PIPE} = 'IGNORE';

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
        _setup_child_env($opts{env}, 1);
        exec(@argv) or POSIX::_exit(127);
    }
    close($in_r);
    close($out_w);

    my $deadline = $start + ($opts{timeout} // $DEFAULT_TIMEOUT);
    my $out = '';
    my $sel = IO::Select->new($out_r);
    my $eof = 0;
    while (!$eof) {
        my $left = $deadline - time;
        last if $left <= 0;
        next unless $sel->can_read($left);
        my $n = sysread($out_r, $out, 4096, length $out);
        $eof = 1 unless $n;
        if ($cp && $out =~ s/^wlfz-checkpoint\n//m) {
            $r->{checkpointed} = 1;
            _parse_log($r, _slurp($lfile));
            eval { $cp->($r); 1 } or Test::More::diag("wlfz checkpoint callback died: $@");
            syswrite($in_w, "\n");
        }
    }
    close($in_w);
    close($out_r);

    my $status;
    while (1) {
        my $w = waitpid($cpid, WNOHANG);
        if ($w == $cpid) { $status = $?; last; }
        if (time >= $deadline) {
            kill('KILL', $cpid);
            waitpid($cpid, 0);
            $r->{killed} = 1;
            $status = $?;
            last;
        }
        sleep(0.02);
    }
    $r->{elapsed} = time - $start;
    $r->{exit} = ($status & 127) ? -($status & 127) : ($status >> 8);
    $r->{stdout} = $out;

    my $json = _slurp($rfile);
    my ($first) = split /\n/, $json // '';
    $r->{result} = (defined($first) && length $first) ? eval { decode_json($first) } : undef;
    $r->{log} = _slurp($lfile) // '';
    _parse_log($r, $r->{log});

    my $st = _sway_status();
    $r->{sway_alive} = $st->{alive};
    $r->{sway_why} = $st->{why};
    $r->{sway_log} = $st->{alive} ? '' : _sway_log_tail(30);
    return $r;
}

sub _slurp {
    my ($f) = @_;
    open(my $fh, '<', $f) or return undef;
    local $/;
    my $s = <$fh>;
    close($fh);
    return $s;
}

# The client's stderr: --trace op headers (`[I] line L: KIND`), its event
# lines (`  [ev cN] IFACE#ID.EVENT(ARGS)`), skips, and WAYLAND_DEBUG=client
# request lines, which give the ids of the objects a `req` creates.
sub _parse_log {
    my ($r, $log) = @_;
    $log //= '';
    my (@events, %ops, %names);
    my $cur = -1;
    my %client_of;    # program name -> client
    my $op_text = sub {
        my ($i) = @_;
        my $o = $ops{$i} or return '';
        return $r->{lines}[$o->{line}] // '';
    };
    my @newq;         # new:NAME tokens of the current req, in order
    for my $line (split /\n/, $log) {
        if ($line =~ /^\[(\d+)\] line (\d+): (\S+)/) {
            $cur = $1;
            $ops{$cur} = { index => $cur, line => $2, kind => $3 };
            my $t = $op_text->($cur);
            @newq = ();
            if ($t =~ /^\s*(?:connect|bind!?)\s+(c\d)\b(?:\s+(\S+))?/) {
                $client_of{$2} = $1 if defined $2;
            }
            if ($t =~ /^\s*req\s+([A-Za-z0-9_]+)\./) {
                my $obj = $1;
                my $c = $client_of{$obj} // ($obj =~ /^(c\d)_/ ? $1 : undef);
                @newq = map { { name => $_, client => $c } } ($t =~ /\bnew:([A-Za-z0-9_]+)/g);
            }
            if ($t =~ /^\s*name\s+(\S+)\s+o:\$ev:([A-Za-z0-9_]+)\./) {
                $client_of{$1} = $client_of{$2} if defined $client_of{$2};
            }
            next;
        }
        if ($line =~ /^\s+bound (\S+) v\d+ as (\S+)#(\d+)/) {
            $names{$2} = { iface => $1, id => $3, client => $client_of{$2}, op => $cur };
            next;
        }
        if ($line =~ /^\s+named (\S+)#(\d+) (\S+)/) {
            $names{$3} = { iface => $1, id => $2, client => $client_of{$3}, op => $cur };
            next;
        }
        if ($line =~ /^\s+\[ev (c\d)\] ([A-Za-z0-9_?]+)#(\d+)\.([A-Za-z0-9_]+)\((.*)\)$/) {
            push @events, { seq => scalar(@events), op => $cur, client => $1,
                iface => $2, id => $3, event => $4, args => $5 };
            next;
        }
        if (@newq && $line =~ /\s-> \S+#\d+\.\S+\((.*)\)$/) {
            my $args = $1;
            my @ids = $args =~ /new id ([A-Za-z0-9_\[\]]+)#(\d+)/g;
            while (@ids && @newq) {
                my ($iface, $id) = splice(@ids, 0, 2);
                my $n = shift @newq;
                $names{$n->{name}} = { iface => $iface, id => $id, client => $n->{client},
                    op => $cur };
                $client_of{$n->{name}} = $n->{client};
            }
        }
    }
    $r->{events} = \@events;
    $r->{ops} = \%ops;
    $r->{names} = \%names;
    return $r;
}

# For `local $TODO = wlfz_todo('sway issue N');` around the assertions of
# a bug that is not fixed upstream yet: the suite stays green, and prove
# reports "TODO passed" on a build with the fix. WLFZ_NO_TODO=1 turns the
# TODO blocks off, to check that the bug still reproduces.
sub wlfz_todo {
    my ($reason) = @_;
    return undef if $ENV{WLFZ_NO_TODO};
    return $reason;
}

# --- queries ---

# An op: an index, or a `#@ label` of the program. Undef if it never ran.
sub wlfz_op {
    my ($r, $op) = @_;
    return undef unless defined $op;
    return $op if $op =~ /^-?\d+$/;
    my $line = $r->{labels}{$op};
    die "wlfz: no label '#\@ $op' in the program\n" unless defined $line;
    for my $o (values %{$r->{ops}}) {
        return $o->{index} if $o->{line} == $line;
    }
    return undef;
}

# wlfz_events($r, WHAT, from => OP, to => OP)
#   WHAT: 'NAME.EVENT' (a program name, e.g. pp.popup_done), 'IFACE.EVENT'
#   (any object of that interface), 'NAME' or 'IFACE' (any event), undef
#   (every event), or an array of these (any of them).
#   from: first op whose events count (inclusive); to: stop before this op.
#   Events are counted at the op that read them (roundtrip, dispatch, ...);
#   the implicit final sync's events count as the last op's.
sub wlfz_events {
    my ($r, $what, %range) = @_;
    if (ref($what) eq 'ARRAY') {
        my %seen;
        return sort { $a->{seq} <=> $b->{seq} }
            grep { !$seen{$_->{seq}}++ } map { wlfz_events($r, $_, %range) } @$what;
    }
    my ($obj, $ev) = defined($what) ? split(/\./, $what, 2) : (undef, undef);
    my $n = defined($obj) ? $r->{names}{$obj} : undef;
    my $from = wlfz_op($r, $range{from});
    my $to = wlfz_op($r, $range{to});
    return () if defined($range{from}) && !defined($from);
    return () if defined($range{to}) && !defined($to);
    # a name the program gives but that never got an object matches nothing
    return () if defined($obj) && !$n && _program_name($r, $obj);
    # ids are reused after a destroy: match the interface, and only events
    # from the op that created the object on
    return grep {
        (!defined($obj) || ($n
            ? ($_->{id} == $n->{id} && $_->{iface} eq $n->{iface} && $_->{op} >= $n->{op}
                && (!defined($n->{client}) || $_->{client} eq $n->{client}))
            : $_->{iface} eq $obj))
        && (!defined($ev) || $_->{event} eq $ev)
        && (!defined($from) || $_->{op} >= $from)
        && (!defined($to) || $_->{op} < $to)
    } @{$r->{events}};
}

# Is NAME a name the program gives to an object (new:, bind, name)?
sub _program_name {
    my ($r, $name) = @_;
    return $r->{text} =~ /(?:\bnew:\Q$name\E\b|^\s*bind!?\s+c\d\s+\Q$name\E\s|^\s*name\s+\Q$name\E\s)/m;
}

# Problems that would make a negative assertion pass for nothing: a program
# name that never got an object, or a range whose op never ran.
sub _vacuous {
    my ($r, $what, %range) = @_;
    my @why;
    for my $w (ref($what) eq 'ARRAY' ? @$what : ($what)) {
        next unless defined $w;
        my ($obj) = split /\./, $w, 2;
        push @why, "$obj never got an object" if !$r->{names}{$obj} && _program_name($r, $obj);
    }
    for my $k (qw(from to)) {
        next unless defined $range{$k};
        push @why, "op $range{$k} never ran" unless defined wlfz_op($r, $range{$k});
    }
    return @why;
}

sub _what_desc {
    my ($what) = @_;
    return ref($what) eq 'ARRAY' ? join(' or ', @$what) : ($what // 'any event');
}

sub _range_desc {
    my (%range) = @_;
    my @d;
    push @d, "from $range{from}" if defined $range{from};
    push @d, "before $range{to}" if defined $range{to};
    return @d ? ' (' . join(', ', @d) . ')' : '';
}

# --- assertions ---

# The program ran to the end: exit 0, no parse error, no timeout.
sub wlfz_ran {
    my ($r, $name) = @_;
    my $j = $r->{result};
    my $ok = $r->{exit} == 0 && $j && !defined($j->{parse_error}) && !$j->{timeout}
        && !$j->{connect_failed};
    my $tb = Test::More->builder;
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    $tb->ok($ok, $name // 'wlfz program ran to the end') or wlfz_diag($r);
    return $ok;
}

sub wlfz_got {
    my ($r, $what, %range) = @_;
    my $name = delete($range{name}) // 'got ' . _what_desc($what) . _range_desc(%range);
    my @e = wlfz_events($r, $what, %range);
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    my $ok = Test::More->builder->ok(scalar(@e), $name);
    unless ($ok) {
        my @vac = _vacuous($r, $what, %range);
        Test::More::diag(join("\n", @vac)) if @vac;
        _diag_events($r, $what);
    }
    return $ok;
}

sub wlfz_not_got {
    my ($r, $what, %range) = @_;
    my $name = delete($range{name}) // 'no ' . _what_desc($what) . _range_desc(%range);
    my @e = wlfz_events($r, $what, %range);
    my @vac = _vacuous($r, $what, %range);
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    my $ok = Test::More->builder->ok(!@e && !@vac, $name);
    Test::More::diag(join("\n", @vac, map { _fmt_event($r, $_) } @e)) unless $ok;
    return $ok;
}

sub _skip_of {
    my ($r, $i) = @_;
    for my $s (@{$r->{result}{skipped} // []}) {
        return $s->[1] if $s->[0] == $i;
    }
    return undef;
}

# The op ran and was not skipped.
sub wlfz_op_ok {
    my ($r, $op, $name) = @_;
    my $i = wlfz_op($r, $op);
    my $skip = defined($i) ? _skip_of($r, $i) : undef;
    my $ok = defined($i) && !defined($skip);
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    Test::More->builder->ok($ok, $name // "op $op ran") or Test::More::diag(
        defined($i) ? "op $i: " . ($r->{lines}[$r->{ops}{$i}{line}] // '') . ' -> '
            . ($skip // 'not executed') : "op $op never ran");
    return $ok;
}

# The op was skipped, optionally for REASON (e.g. 'stale' or 'skip:stale').
sub wlfz_op_skipped {
    my ($r, $op, $reason, $name) = @_;
    my $i = wlfz_op($r, $op);
    my $skip = defined($i) ? _skip_of($r, $i) : undef;
    $reason = "skip:$reason" if defined($reason) && $reason !~ /^skip:/;
    my $ok = defined($skip) && (!defined($reason) || $skip eq $reason);
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    Test::More->builder->ok($ok, $name // "op $op skipped" . (defined $reason ? " ($reason)" : ''))
        or Test::More::diag('op ' . ($i // $op) . ': ' . ($skip // 'not skipped'));
    return $ok;
}

sub wlfz_no_protocol_error {
    my ($r, $name) = @_;
    my @pe = @{$r->{result}{protocol_errors} // []};
    my @cd = @{$r->{result}{client_dead} // []};
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    my $ok = Test::More->builder->ok($r->{result} && !@pe && !@cd, $name // 'no protocol error');
    Test::More::diag(encode_json([@pe, @cd])) unless $ok;
    return $ok;
}

# A protocol error was sent, optionally on interface IFACE (and with CODE).
sub wlfz_protocol_error {
    my ($r, $iface, $code, $name) = @_;
    my @pe = grep {
        (!defined($iface) || ($_->{interface} // '') eq $iface)
        && (!defined($code) || $_->{code} == $code)
    } @{$r->{result}{protocol_errors} // []};
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    my $ok = Test::More->builder->ok(scalar(@pe),
        $name // 'protocol error' . (defined $iface ? " on $iface" : '') . (defined $code ? " code $code" : ''));
    Test::More::diag(encode_json($r->{result}{protocol_errors} // [])) unless $ok;
    return $ok;
}

sub wlfz_sway_alive {
    my ($r, $name) = @_;
    local $Test::Builder::Level = $Test::Builder::Level + 1;
    my $ok = Test::More->builder->ok($r->{sway_alive}, $name // 'sway is still alive');
    Test::More::diag(($r->{sway_why} // '') . "\n" . ($r->{sway_log} // '')) unless $ok;
    return $ok;
}

sub _fmt_event {
    my ($r, $e) = @_;
    return "  op $e->{op} $e->{client} $e->{iface}#$e->{id}.$e->{event}($e->{args})";
}

sub _diag_events {
    my ($r, $what) = @_;
    my @all = @{$r->{events}};
    my ($obj) = split /\./, (ref($what) eq 'ARRAY' ? $what->[0] : $what) // '';
    my @rel = grep { $_->{iface} !~ /^wl_(registry|callback|display)$/
        && "$_->{iface}.$_->{event}" ne 'wl_shm.format' } @all;
    splice(@rel, 0, @rel - 40) if @rel > 40;
    my $n = $r->{names}{$obj // ''};
    Test::More::diag(($n ? "$obj is $n->{iface}#$n->{id}\n" : '')
        . "events (last 40, without registry, callback and shm formats):\n" . join("\n", map { _fmt_event($r, $_) } @rel));
}

# Print what the client did: result JSON and the end of its log.
sub wlfz_diag {
    my ($r) = @_;
    Test::More::diag("wlfz-client exit $r->{exit}" . ($r->{killed} ? ' (killed at timeout)' : '')
        . "\nresult: " . ($r->{result} ? encode_json($r->{result}) : '(none)'));
    my @l = grep { !/^\[\d+\.\d+\] / } split /\n/, $r->{log} // '';
    splice(@l, 0, @l - 30) if @l > 30;
    Test::More::diag(join("\n", @l));
}

1;
