#!perl
# Regression test for wlroots xwayland/selection/outgoing.c:
# xwm_data_source_read() must destroy an outgoing INCR transfer when EOF
# arrives with no buffered bytes after the requestor deleted the last chunk.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../lib";
use IO::Select;
use Time::HiRes qw(time);
use X11::XCB qw(
    CW_EVENT_MASK
    EVENT_MASK_PROPERTY_CHANGE
    EVENT_MASK_STRUCTURE_NOTIFY
    GET_PROPERTY_TYPE_ANY
    PROPERTY_NEW_VALUE
    PROPERTY_NOTIFY
);
use i3test i3_autostart => 0;
use WlfzTest;

wlfz_skip_unless_sway();

my $pid = launch_with_config(<<'EOT');
xwayland enable
EOT

my $win = open_window;
sync_with_i3;
$x->change_window_attributes($win->{id}, CW_EVENT_MASK,
    EVENT_MASK_PROPERTY_CHANGE | EVENT_MASK_STRUCTURE_NOTIFY);
$x->flush;

sub intern {
    my ($name) = @_;
    my $cookie = $x->intern_atom(0, length($name), $name);
    return $x->intern_atom_reply($cookie->{sequence})->{atom};
}

my $CLIPBOARD   = intern('CLIPBOARD');
my $UTF8_STRING = intern('UTF8_STRING');
my $TIMESTAMP   = intern('TIMESTAMP');
my $INCR        = intern('INCR');
my $PROP1       = intern('WLR_TEST_PROP_1');
my $SYNC_PROP   = intern('WLR_TEST_SYNC');

my $INCR_CHUNK_SIZE = 65536;

my $c = wl_client();
my $seat = $c->bind('wl_seat', 5);
my $mgr  = $c->bind('zwlr_data_control_manager_v1', 2);
$c->send(
    "req $mgr.get_data_device new:dev o:$seat",
    "req $mgr.create_data_source new:src",
    'req src.offer s:"text/plain;charset=utf-8"',
    "req dev.set_selection o:src",
);
$c->sync();

my $xsel = IO::Select->new($x->get_file_descriptor);

sub next_xev {
    my ($timeout) = @_;
    my $deadline = time + ($timeout // 2.0);
    $x->flush;
    while (1) {
        my $ev = $x->poll_for_event;
        return $ev if defined $ev;
        my $left = $deadline - time;
        return undef if $left <= 0;
        $xsel->can_read($left);
    }
}

sub drain_xev {
    $x->flush;
    while (defined $x->poll_for_event) {}
}

sub read_prop {
    my ($prop, $delete) = @_;
    my $cookie = $x->get_property($delete ? 1 : 0, $win->{id}, $prop, GET_PROPERTY_TYPE_ANY, 0, 1024 * 1024);
    my $reply  = $x->get_property_reply($cookie->{sequence});
    $x->flush;
    return ($reply->{type}, length($reply->{value} // ''), $reply->{value} // '');
}

sub wait_new_value {
    my ($prop, $timeout) = @_;
    my $deadline = time + ($timeout // 2.0);
    while (1) {
        my $left = $deadline - time;
        die "Timed out waiting for PropertyNotify(NEW_VALUE) on atom $prop\n" if $left <= 0;
        my $ev = next_xev($left) or die "Timed out waiting for PropertyNotify(NEW_VALUE) on atom $prop\n";
        return 1 if ($ev->{response_type} & 0x7f) == PROPERTY_NOTIFY
            && $ev->{window} == $win->{id}
            && $ev->{atom} == $prop
            && $ev->{state} == PROPERTY_NEW_VALUE;
    }
}

sub sync_xwm {
    $x->convert_selection($win->{id}, $CLIPBOARD, $TIMESTAMP, $SYNC_PROP, 0);
    $x->flush;
    wait_new_value($SYNC_PROP);
    read_prop($SYNC_PROP, 1);
    drain_xev();
}

sub collect_extra_new_values {
    my ($prop) = @_;
    $x->convert_selection($win->{id}, $CLIPBOARD, $TIMESTAMP, $SYNC_PROP, 0);
    $x->flush;
    my @extras;
    my $deadline = time + 2.0;
    while (1) {
        my $left = $deadline - time;
        die "Timed out waiting for XWM sync\n" if $left <= 0;
        my $ev = next_xev($left) or die "Timed out waiting for XWM sync\n";
        if (($ev->{response_type} & 0x7f) == PROPERTY_NOTIFY
            && $ev->{window} == $win->{id}
            && $ev->{state} == PROPERTY_NEW_VALUE) {
            if ($ev->{atom} == $prop) {
                my ($t, $l) = read_prop($prop, 1);
                push @extras, { type => $t, len => $l };
            } elsif ($ev->{atom} == $SYNC_PROP) {
                read_prop($SYNC_PROP, 1);
                last;
            }
        }
    }
    return \@extras;
}

# Case 1: 2 * 64 KiB INCR transfer where EOF arrives after chunk 2 is deleted;
# deleting the 0-byte EOF property must not trigger a second 0-byte property.
drain_xev();
$c->send('sendsize c0 ' . (2 * $INCR_CHUNK_SIZE) . ' hold');
$c->sync();

$x->convert_selection($win->{id}, $CLIPBOARD, $UTF8_STRING, $PROP1, 0);
$x->flush;

wait_new_value($PROP1);
my ($t0, $l0) = read_prop($PROP1, 1);
is($t0, $INCR, 'case1: initial property has type INCR');

wait_new_value($PROP1);
my ($t1, $l1) = read_prop($PROP1, 1);
is($t1, $UTF8_STRING, 'case1: chunk 1 has type UTF8_STRING');
is($l1, $INCR_CHUNK_SIZE, 'case1: chunk 1 is 65536 bytes');

wait_new_value($PROP1);
my ($t2, $l2) = read_prop($PROP1, 1);
is($t2, $UTF8_STRING, 'case1: chunk 2 has type UTF8_STRING');
is($l2, $INCR_CHUNK_SIZE, 'case1: chunk 2 is 65536 bytes');

sync_xwm();
$c->send('drain');
$c->sync();

wait_new_value($PROP1);
my ($eof_type, $eof_len) = read_prop($PROP1, 1);
is($eof_type, $UTF8_STRING, 'case1: EOF property has type UTF8_STRING');
is($eof_len, 0, 'case1: EOF property is 0 bytes');

my $extras = collect_extra_new_values($PROP1);
is(scalar(@$extras), 0, 'case1: no duplicate 0-byte EOF PropertyNotify after deleting EOF property')
    or diag('extra PropertyNotify(NEW_VALUE): ' . Dumper($extras));

# Case 2: requestor reads 0-byte EOF without deleting it, then issues another
# UTF8_STRING request for the same selection; must not receive a spurious
# SelectionNotify with property None for the old request.
$c->send(
    'x11 connect x0',
    'x11 log x0',
    'x11 create x0 w0 root 0 0 10 10',
    'x11 sync x0',
    'sendsize c0 ' . $INCR_CHUNK_SIZE . ' hold',
);
$c->sync();

my @prev_sends = $c->events('src.send');
my $ev_seq = @prev_sends ? $prev_sends[-1]{seq} : -1;
$c->send('x11 convsel w0 CLIPBOARD UTF8_STRING WLR_TEST_PROP_1', 'x11 sync x0');
$c->sync();
ok(defined $c->wait_event('src.send', after => $ev_seq), 'case2: source received send for INCR transfer');
$c->sync();
$c->sync();
sync_xwm();

# Delete INCR marker -> XWM flushes 65536-byte chunk 1
$c->send('x11 delprop w0 WLR_TEST_PROP_1', 'x11 sync x0');
$c->sync();
sync_xwm();

# Delete chunk 1 -> XWM sets property_set = false, source_data.size = 0
$c->send('x11 delprop w0 WLR_TEST_PROP_1', 'x11 sync x0');
$c->sync();
sync_xwm();

# Close Wayland pipe -> XWM writes 0-byte EOF property; leave it undeleted
$c->send('drain');
$c->sync();
$c->sync();
sync_xwm();
$c->send('x11 getprop w0 WLR_TEST_PROP_1', 'x11 sync x0');
$c->sync();

# Issue follow-up UTF8_STRING request on WLR_TEST_PROP_2
$ev_seq = ($c->events('src.send'))[-1]{seq};
$c->send(
    'sendsize c0 5',
    'x11 convsel w0 CLIPBOARD UTF8_STRING WLR_TEST_PROP_2',
    'x11 sync x0',
);
$c->sync();
ok(defined $c->wait_event('src.send', after => $ev_seq), 'case2: source received send for follow-up request');
$c->sync();
$c->sync();
sync_xwm();
$c->send('x11 sync x0');
$c->sync();

my $r = $c->close();
wlfz_ran($r);
wlfz_no_protocol_error($r);

is($r->{result}{x11}{read}{'w0.WLR_TEST_PROP_1'}, '',
    'case2: 0-byte EOF property was present before follow-up request');

my $xlog = $r->{result}{x11}{log} // [];
my @sn_props = map { /SelectionNotify w0 CLIPBOARD UTF8_STRING (\S+)/ ? ($1) : () } @$xlog;
is_deeply(\@sn_props, [ 'WLR_TEST_PROP_1', 'WLR_TEST_PROP_2' ],
    'case2: no spurious SelectionNotify(None) on follow-up request')
    or diag('SelectionNotify log: ' . Dumper([ grep { /SelectionNotify/ } @$xlog ]));

wlfz_sway_alive($r);
exit_gracefully($pid);
done_testing;
