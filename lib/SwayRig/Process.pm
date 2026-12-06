package SwayRig::Process;

use strict;
use warnings;
use v5.10;

use File::Temp qw(tempfile tempdir);
use POSIX qw(:sys_wait_h);
use Time::HiRes qw(sleep clock_gettime CLOCK_MONOTONIC);

require SwayRig::Config;
require SwayRig::IPC;
require SwayRig::X11;

my $sway_pid;
my $sway_runtime_dir;
my @sway_temp_dirs;
my @before_launch_hooks;
my @after_launch_hooks;
my @before_stop_hooks;
my $config_opts_cb;

sub sway_root {
    return $ENV{SWAY_ROOT} // q(/work/artifacts/opt/sway-dev);
}

sub current_pid {
    return $sway_pid;
}

# Forget a sway that died and that the caller has reaped, so that the
# SIGCHLD handler, exit_gracefully and the END block leave its pid alone.
sub forget_pid {
    my ($pid) = @_;
    undef $sway_pid if defined($sway_pid) && (!defined($pid) || $pid == $sway_pid);
}

sub register_lifecycle_hooks {
    my (%hooks) = @_;
    push @before_launch_hooks, $hooks{before_launch} if $hooks{before_launch};
    push @after_launch_hooks,  $hooks{after_launch}  if $hooks{after_launch};
    push @before_stop_hooks,   $hooks{before_stop}   if $hooks{before_stop};
    $config_opts_cb = $hooks{config_opts_cb}         if $hooks{config_opts_cb};
}

sub stop_shim {
    if (defined(&i3test::XTEST::shutdown_shim)) {
        eval { i3test::XTEST::shutdown_shim(); };
    }
}

sub find_display_for_pid {
    my ($pid) = @_;
    for my $lockfile (sort glob('/tmp/.X*-lock')) {
        next unless $lockfile =~ m{^/tmp/\.X(\d+)-lock$};
        my $num = $1;
        open my $fh, '<', $lockfile or next;
        my $content = <$fh>;
        close $fh;
        next unless defined $content;
        if ($content =~ /(\d+)/ && $1 == $pid && -S "/tmp/.X11-unix/X$num") {
            return ":$num";
        }
    }
    return undef;
}

sub setup_sway_env {
    my ($runtime_dir) = @_;
    my $sway_root = sway_root();
    my $ld_path = "$sway_root/lib/x86_64-linux-gnu";
    my $lib_dir = "$sway_root/lib";
    my @ld_parts = grep { defined($_) && length($_) } ($ld_path, $lib_dir, $ENV{LD_LIBRARY_PATH});
    $ENV{LD_LIBRARY_PATH} = join(':', @ld_parts);

    my @path_parts = grep { defined($_) && length($_) } ("$sway_root/bin", $ENV{PATH});
    $ENV{PATH} = join(':', @path_parts);

    my $xdg_data = $ENV{XDG_DATA_DIRS} // '/usr/local/share:/usr/share';
    $ENV{XDG_DATA_DIRS} = "$sway_root/share:$xdg_data" unless $xdg_data =~ /\Q$sway_root\/share\E/;

    $ENV{WLR_BACKENDS} = 'headless';
    $ENV{WLR_RENDERER} = 'pixman';
    $ENV{WLR_LIBINPUT_NO_DEVICES} = '1';
    $ENV{XDG_RUNTIME_DIR} = $runtime_dir;

    delete $ENV{SWAY_HEADLESS_OUTPUTS};
    delete $ENV{WLR_HEADLESS_OUTPUTS};
    delete $ENV{WAYLAND_DISPLAY};
    delete $ENV{SWAYSOCK};
    delete $ENV{I3SOCK};
    delete $ENV{DISPLAY};
}

sub install_hooks {
    my ($tester) = @_;
    $tester //= do { require Test::Builder; Test::Builder->new() };

    no warnings qw(redefine once);

    *i3test::launch_with_config = sub {
        my ($config, %args) = @_;
        SwayRig::X11::reset_window_state();

        my $raw_config;
        if ($config ne '-default') {
            $raw_config = $config;
        } else {
            my $default_cfg = '/rig/vendor/i3/testcases/i3-test.config';
            open(my $conf_fh, '<', $default_cfg)
                or $tester->BAIL_OUT("could not open default config $default_cfg: $!");
            local $/;
            $raw_config = <$conf_fh>;
            close($conf_fh);
        }

        $_->() for @before_launch_hooks;
        my %cfg_opts = $config_opts_cb ? $config_opts_cb->() : ();
        my ($translated, $fake_outputs, $xwayland_disabled) =
            SwayRig::Config::translate_config($raw_config, %cfg_opts);

        my $testname = $ENV{TESTNAME} // 'test';
        $testname =~ s{[^A-Za-z0-9_.-]}{_}g;
        my @tmpdir_opt = (defined($ENV{SWAY_RIG_TMPDIR}) && -d $ENV{SWAY_RIG_TMPDIR})
            ? (DIR => $ENV{SWAY_RIG_TMPDIR})
            : (TMPDIR => 1);
        my ($fh, $tmpfile) = tempfile("sway-cfg-$testname-XXXXX", @tmpdir_opt, UNLINK => 1);
        print $fh $translated;
        close($fh);

        my $rt_dir = tempdir("sway-rt-$testname-XXXXX", @tmpdir_opt, CLEANUP => 1);
        chmod 0700, $rt_dir;
        push @sway_temp_dirs, $rt_dir;
        $sway_runtime_dir = $rt_dir;

        my $sway_root = sway_root();
        my $sway_bin = "$sway_root/bin/sway";

        my $logfile;
        if (defined($ENV{OUTDIR}) && defined($ENV{TESTNAME})) {
            $logfile = "$ENV{OUTDIR}/i3-log-for-$ENV{TESTNAME}";
        } else {
            (my $lfh, $logfile) = tempfile("sway-log-$testname-XXXXX", @tmpdir_opt, UNLINK => 1);
            close($lfh);
        }

        if ($args{validate_config}) {
            my $pid = fork();
            $tester->BAIL_OUT("fork failed: $!") unless defined $pid;
            if ($pid == 0) {
                setup_sway_env($rt_dir);
                open(STDOUT, '>', $logfile) or POSIX::_exit(126);
                open(STDERR, '>&STDOUT') or POSIX::_exit(126);
                exec($sway_bin, '-C', '-c', $tmpfile) or POSIX::_exit(127);
            }
            waitpid($pid, 0);
            undef $sway_pid;
            return ${^CHILD_ERROR_NATIVE};
        }

        $SIG{CHLD} = 'DEFAULT';

        my $pid = fork();
        $tester->BAIL_OUT("fork failed: $!") unless defined $pid;
        if ($pid == 0) {
            setup_sway_env($rt_dir);
            open(STDIN, '<', '/dev/null');
            open(STDOUT, '>', $logfile) or POSIX::_exit(126);
            open(STDERR, '>&STDOUT') or POSIX::_exit(126);
            exec($sway_bin, '-c', $tmpfile) or POSIX::_exit(127);
        }

        $sway_pid = $pid;

        # Mirror Sway runtime env in parent so IPC/X11/Wayland clients connect to this instance
        setup_sway_env($rt_dir);

        my ($swaysock, $wayland_display, $x_display);
        my $deadline = clock_gettime(CLOCK_MONOTONIC) + 10.0;
        while (clock_gettime(CLOCK_MONOTONIC) < $deadline) {
            my $dead = waitpid($sway_pid, WNOHANG);
            if ($dead == $sway_pid) {
                my $errlog = eval { i3test::Util::slurp($logfile) } // '';
                undef $sway_pid;
                $tester->BAIL_OUT("sway exited prematurely:\n$errlog");
            }

            if (!defined($swaysock)) {
                my @socks = glob("$rt_dir/sway-ipc.*.$sway_pid.sock");
                @socks = glob("$rt_dir/sway-ipc.*.sock") unless @socks;
                $swaysock = $socks[0] if @socks && -S $socks[0];
            }

            if (!defined($wayland_display)) {
                my @wls = grep { !/\.lock$/ && -S $_ } glob("$rt_dir/wayland-*");
                if (@wls) {
                    ($wayland_display = $wls[0]) =~ s{.*/}{};
                }
            }

            if (!$xwayland_disabled && !defined($x_display)) {
                $x_display = find_display_for_pid($sway_pid);
            }

            last if defined($swaysock) && defined($wayland_display) && ($xwayland_disabled || defined($x_display));
            sleep(0.02);
        }

        if (!defined($swaysock) || !defined($wayland_display)) {
            my $errlog = eval { i3test::Util::slurp($logfile) } // '';
            i3test::exit_forcefully($sway_pid, 'KILL') if defined $sway_pid;
            $tester->BAIL_OUT("Timed out waiting for Sway IPC/Wayland sockets:\n$errlog");
        }

        $ENV{SWAYSOCK} = $swaysock;
        $ENV{I3SOCK} = $swaysock;
        $ENV{WAYLAND_DISPLAY} = $wayland_display;
        $ENV{DISPLAY} = $x_display if defined $x_display;

        AnyEvent::I3::i3($swaysock)->send_tick('sway-init')->recv;

        SwayRig::IPC::using_fake_outputs(@$fake_outputs ? 1 : 0);
        if (@$fake_outputs) {
            my $ipc = AnyEvent::I3::i3($swaysock);
            for my $i (1 .. $#$fake_outputs) {
                $ipc->command('create_output')->recv;
            }
            for my $i (0 .. $#$fake_outputs) {
                my $spec = $fake_outputs->[$i];
                my $out_name = 'HEADLESS-' . ($i + 1);
                if ($spec =~ /^(\d+)x(\d+)\+(-?\d+)\+(-?\d+)P?$/) {
                    my ($w, $h, $ox, $oy) = ($1, $2, $3, $4);
                    if ($w == 0 || $h == 0) {
                        $ipc->command("output $out_name disable")->recv;
                    } else {
                        $ipc->command("output $out_name mode ${w}x${h} pos $ox $oy")->recv;
                    }
                }
            }
            $ipc->command('focus output HEADLESS-1')->recv;
            $ipc->send_tick('sway-outputs')->recv;
        }

        if (defined(&i3test::XTEST::invalidate_layout_cache)) {
            i3test::XTEST::invalidate_layout_cache();
        }

        if (!$xwayland_disabled && defined($ENV{DISPLAY})) {
            $i3test::x = i3test::X11->new;
        }

        $_->() for @after_launch_hooks;

        $SIG{CHLD} = sub {
            local ($!, $?);
            return unless defined $sway_pid;
            my $child = waitpid($sway_pid, WNOHANG);
            if ($child == $sway_pid) {
                warn "sway ($sway_pid) died, exiting!";
                exit 1;
            }
        };

        if ($args{dont_block}) {
            my $cv = AnyEvent->condvar;
            $cv->send(1);
            return $cv;
        }

        return $sway_pid;
    };

    *i3test::exit_gracefully = sub {
        my ($pid, $socketpath) = @_;
        $pid //= $sway_pid;
        $socketpath ||= i3test::get_socket_path();

        local $SIG{CHLD};
        stop_shim();
        $_->() for @before_stop_hooks;

        if (defined($pid)) {
            my $exited = 0;
            if (defined($socketpath) && -S $socketpath) {
                eval {
                    AnyEvent::I3::i3($socketpath)->command('exit')->recv;
                    $exited = 1;
                };
            }
            if ($exited) {
                for (1 .. 50) {
                    my $res = waitpid($pid, WNOHANG);
                    last if $res == $pid || $res == -1;
                    sleep(0.05);
                }
            }
            if (waitpid($pid, WNOHANG) == 0) {
                kill('TERM', $pid);
                for (1 .. 20) {
                    last if waitpid($pid, WNOHANG) != 0;
                    sleep(0.05);
                }
            }
            if (waitpid($pid, WNOHANG) == 0) {
                kill('KILL', $pid);
                waitpid($pid, 0);
            }
        }

        undef $sway_pid if defined($sway_pid) && (!defined($pid) || $pid == $sway_pid);
        return 1;
    };

    *i3test::exit_forcefully = sub {
        my ($pid, $signal) = @_;
        $pid //= $sway_pid;
        $signal ||= 'TERM';

        local $SIG{CHLD};
        stop_shim();
        $_->() for @before_stop_hooks;

        if (defined($pid)) {
            kill($signal, $pid);
            my $status;
            my $timeout = 10;
            do {
                $status = waitpid($pid, WNOHANG);
                if ($status <= 0) {
                    sleep(0.2);
                    $timeout -= 0.2;
                }
            } while ($status <= 0 && $timeout > 0);

            if ($status <= 0) {
                kill('KILL', $pid);
                waitpid($pid, 0);
            }
        }
        undef $sway_pid if defined($sway_pid) && (!defined($pid) || $pid == $sway_pid);
        return 1;
    };
}

1;
