#!/usr/bin/env perl
# t_timercycle.pl — a killed timer must not be held by the code that killed it.
#
# THE CLASS (third code review 2026-10-22). LMS 9.1 Slim::Utils::Timers::_makeTimer
# returns an EV watcher whose callback closes over that watcher and over our sub;
# _storeTimer keeps only a WEAK copy, and killSpecific / a firing undef the callback's
# own copy. So a closure that captures the watcher in a variable, and is itself reached
# from the timer's sub, makes a cycle Perl never collects:
#     watcher -> cb -> our sub -> $finish -> $watchdog -> watcher
# killSpecific does NOT break it. Only `undef $watchdog` (ours) does. The class was
# fixed one site at a time three times (CoverFetch 1.0.36, $svcTimer 1.0.41, the
# twelve sites of 1.0.42); this suite is what stops a fourth.
#
#   1. SOURCE RULE, every module: each killSpecific($lexical) is followed, within
#      a few lines, by `undef $lexical`, `$lexical = undef`, or a reassignment from
#      setTimer (which drops the old watcher just as well).
#   2. BEHAVIOUR, the real DetailWarm.pm under an LMS-shaped timer: once a job is
#      answered, or timed out, nothing holds its watchdog. The rule in section 1 is
#      only worth enforcing because this is what it buys.
#
# ANTI-TESTED: remove the `undef $watchdog` from DetailWarm.pm's $done (copy it and
# run with LBF_DETAILWARM=<copy> or LBF_DIR=<copied module dir>): section 1 names
# the line, section 2 finds the
# watchdog alive both ways. Remove any other site's undef: section 1 names it.
use strict;
use warnings;
no warnings 'once';
use FindBin;
use File::Spec;
use Scalar::Util ();
use Time::HiRes ();

my $ROOT = File::Spec->catdir($FindBin::Bin, '..');
my $DIR  = $ENV{LBF_DIR} || File::Spec->catdir($ROOT, 'ListenBrainzFreshReleases');
my %SRC  = map { my $f = $_; ($f => File::Spec->catfile($DIR, $f)) }
           qw(API.pm Browse.pm CoverFetch.pm DB.pm DetailWarm.pm Diag.pm DSTM.pm
              HomeExtras.pm Plugin.pm Settings.pm SingleFlight.pm);
$SRC{'DetailWarm.pm'} = $ENV{LBF_DETAILWARM} if $ENV{LBF_DETAILWARM};

my ($pass, $fail, @failed) = (0, 0);
sub ok {
    my ($cond, $what) = @_;
    # A missing message means the condition slot took it (a list-context eval or match
    # that returned nothing): that is a harness failure, never a pass.
    ($cond, $what) = (0, "(no message — a list-context eval or match ate the label)") unless defined $what;
    if ($cond) { $pass++; print "PASS $what\n" }
    else       { $fail++; push @failed, $what; print "FAIL $what\n" }
    return $cond;
}
sub section { print "\n$_[0]\n" }

# =============================================================================
section('1. every killSpecific($x) lets go of $x');
# =============================================================================
my $WINDOW = 8;   # lines after the kill in which the release must appear
my ($sites, @held) = (0);
for my $file (sort keys %SRC) {
    open my $fh, '<:encoding(UTF-8)', $SRC{$file} or die "open $SRC{$file}: $!";
    my @lines = <$fh>;
    close $fh;
    for my $i (0 .. $#lines) {
        next if $lines[$i] =~ /^\s*#/;
        # A bare lexical only: a hash slot or a delete() is not ours to hold.
        my ($v) = $lines[$i] =~ /killSpecific\(\s*\$(\w+)\s*\)/ or next;
        next if $v eq '_';   # a loop over a registry (SingleFlight::shutdown), not a hold
        $sites++;
        # The release must be in the SAME block as the kill. Stop at the brace that
        # closes it: the first cut took a fixed window and so accepted the closure's
        # own initial `$watchdog = setTimer(...)` a few lines BELOW the closure as a
        # release, which hid two live leaks (_fanFollowers, the warm feed chain).
        my ($depth, $tail) = (0, '');
        for my $j ($i .. ($i + $WINDOW > $#lines ? $#lines : $i + $WINDOW)) {
            (my $code = $lines[$j]) =~ s/#.*//;
            while ($code =~ /([{}])/g) {
                $depth += $1 eq '{' ? 1 : -1;
                if ($depth < 0) { $tail .= substr($code, 0, pos($code) - 1); last }
            }
            last if $depth < 0;
            $tail .= $code;
        }
        next if $tail =~ /\bundef\s+\$\Q$v\E\b/
             || $tail =~ /\$\Q$v\E\s*=\s*undef\b/
             || $tail =~ /\$\Q$v\E\s*=\s*(?:Slim::Utils::Timers::)?setTimer\b/;
        push @held, "$file:" . ($i + 1) . " \$$v";
    }
}
# Control: the scan really found the sites. A regex that matched nothing would pass
# the rule below vacuously. 1.0.42 has 17 such sites.
ok($sites >= 15, "control: the scan finds the timer kills ($sites)");
ok(!@held, 'no killed timer is still held by its killer'
         . (@held ? ': ' . join(', ', @held) : ''));

# =============================================================================
section('1b. every closure that calls itself through its own variable lets go of it');
# =============================================================================
# The sibling class (1.0.43): `my $pump; $pump = sub { ... $pump->() ... }` captures its
# own variable, so it is never freed. The rule: the ENCLOSING sub undefs the variable
# somewhere (at the work's one end), and every call INSIDE the closure is guarded
# (`if $x`, `elsif ($x)` / `if ($x)` on that line or the one before, or `$x ? ...`),
# because a late answer still reaches it. Behaviour is pinned in t_pumpcycle.pl.
# A closure can also hold itself WITHOUT calling itself: by passing its own variable to
# setTimer (`$finish = sub { ... setTimer(undef, $t, $finish) ... }`, the poll in
# _warmReleaseDetails, coverStats' $step). That is the same cycle and must be released
# the same way; it needs no guard, because the timer holds the closure itself, not the
# variable (fourth code review 2026-10-23: the scan used to see only `$x->(`).
# EXEMPT: nothing. API::getRecordingMetadata's $next was, by the 1.0.35 decision
# ("LEFT AS IT IS, deliberately"), until Simon asked for it fixed in 1.0.44. Add an
# entry here ('File.pm:$var:sub' => 1) only for a recorded decision.
my %EXEMPT = ();
my ($selfs, @leaky) = (0);
for my $file (sort keys %SRC) {
    open my $fh, '<:encoding(UTF-8)', $SRC{$file} or die "open $SRC{$file}: $!";
    my @lines = map { (my $c = $_) =~ s/#.*//; $c } <$fh>;
    close $fh;
    for my $i (0 .. $#lines) {
        # At the start of a line OR after a `;` on it: `my $try; $try = sub {` is one line
        # (API::autodetectMirror, missed until the fifth code review 2026-10-23). A
        # `my $x = sub {` is not matched and need not be: its body cannot see that $x.
        my ($v) = $lines[$i] =~ /(?:^|;)\s*\$(\w+)\s*=\s*sub\s*\{/ or next;
        my ($d, $end) = (0, $i);
        for my $j ($i .. $#lines) {
            $d += () = $lines[$j] =~ /\{/g;
            $d -= () = $lines[$j] =~ /\}/g;
            $end = $j;
            last if $d <= 0;
        }
        my @calls = grep { $lines[$_] =~ /\$\Q$v\E\s*->\s*\(/ } ($i + 1) .. $end;
        # A setTimer call is read to its `;`, ACROSS lines: this codebase usually splits
        # one over two or three (fifth code review: a one-line match missed that form).
        my @timed = grep {
            my $k = $_;
            $lines[$k] =~ /setTimer\s*\(/
                && join('', @lines[$k .. ($k + 5 > $end ? $end : $k + 5)])
                       =~ /setTimer\s*\([^;]*\$\Q$v\E\s*[,)]/;
        } ($i + 1) .. $end;
        next unless @calls || @timed;
        my ($sub) = map { /^sub (\w+)/ ? $1 : () } reverse @lines[0 .. $i];
        $sub //= '?';
        next if $EXEMPT{"$file:\$$v:$sub"};
        $selfs++;
        # A guard on the call's own line, or a block opened on that variable alone on the
        # line above (`elsif ($pump) {`). Any guard ANYWHERE on the line above used to pass,
        # so an unrelated `... if $next;` statement there covered a bare call below it
        # (code review 2026-10-23).
        my $guard = qr/\bif\s+\$\Q$v\E\b|\b(?:els)?if\s*\(\s*\$\Q$v\E\s*\)|\$\Q$v\E\s*\?/;
        my $opens = qr/\b(?:els)?if\s*\(\s*\$\Q$v\E\s*\)\s*\{\s*$/;
        my @bare = grep { $lines[$_] !~ $guard && $lines[$_ - 1] !~ $opens } @calls;
        # The enclosing sub's extent: from its `sub` line to the next top-level `sub`.
        my ($s0) = grep { $lines[$_] =~ /^sub \Q$sub\E\b/ } reverse 0 .. $i;
        my ($s1) = grep { $lines[$_] =~ /^sub \w/ } ($i + 1) .. $#lines;
        my $body = join '', @lines[($s0 // 0) .. (($s1 // @lines) - 1)];
        my $released = $body =~ /\bundef\s+\$\Q$v\E\s*;/;
        push @leaky, "$file:" . ($i + 1) . " $sub \$$v" . ($released ? '' : ' never released')
                   . (@bare ? ' unguarded call at ' . join('/', map { $_ + 1 } @bare) : '')
            if !$released || @bare;
    }
}
# 1.0.44 has seven that call themselves: _fanFollowers, the trending gate, _resolveTracks,
# the playlist warm, _searchBandcampOnly (Browse), _resolveArtistMbids (DSTM),
# getRecordingMetadata (API); and two that re-arm themselves on a timer: coverStats $step
# and _warmReleaseDetails $finish (Browse). 1.0.46 adds autodetectMirror's $try (API),
# declared on the same line as its `my`.
ok($selfs >= 10, "control: the scan finds the self-holding closures ($selfs)");
# What this SOURCE rule can see: an `undef $x;` somewhere in the enclosing sub, and a
# guard on each call. Not WHERE the undef runs (a release moved into a branch that never
# runs still passes here): that is pinned by t_pumpcycle.pl, which drives each site.
ok(!@leaky, 'each has an undef of itself in its sub and a guard on every call'
          . (@leaky ? ': ' . join(', ', @leaky) : ''));

# =============================================================================
section('2. the real DetailWarm.pm frees its watchdog, answered or timed out');
# =============================================================================
our $NOW = 1000;
my (@slot, @made);   # LMS's weak store, and every watcher made (weak, with its delay)
{
    package T::Watcher;
    sub new { bless { cb => $_[1] }, $_[0] }
    sub cb  { $_[0]{cb} }
}
{
    no warnings 'redefine';
    $INC{'Slim/Utils/Timers.pm'} = 1;
    *Time::HiRes::time = sub () { $main::NOW };
    # LMS 9.1's shape, calling convention included: $sub->($obj, @args).
    *Slim::Utils::Timers::setTimer = sub {
        my ($obj, $when, $sub, @args) = @_;
        my $w;
        $w = T::Watcher->new(sub {
            if (($_[0] // '') eq 'KILL') { undef $w; return }
            $sub->($obj, @args);
            undef $w;
        });
        push @slot, [ $w, $when ];
        Scalar::Util::weaken($slot[-1][0]);
        push @made, [ $w, $when - $main::NOW ];
        Scalar::Util::weaken($made[-1][0]);
        return $w;
    };
    *Slim::Utils::Timers::killSpecific = sub {
        my ($w) = @_;
        for my $i (0 .. $#slot) {
            next unless defined $slot[$i][0] && $slot[$i][0] == $w;
            $w->cb->('KILL');
            splice @slot, $i, 1;
            return;
        }
    };
    package T::Log; sub info {} sub warn {} sub error {}
}
require $SRC{'DetailWarm.pm'};

sub advance {
    my ($to) = @_;
    for (1 .. 1000) {
        @slot = sort { $a->[1] <=> $b->[1] } grep { defined $_->[0] } @slot;
        last unless @slot && $slot[0][1] <= $to;
        my ($w, $when) = @{ shift @slot };
        $NOW = $when;
        $w->cb->();
    }
    $NOW = $to;
}
# The watchdog is the 120 s timer. The queue's own re-arms (0.05 s, or the gap to a
# deferred retry, ~300 s) are legitimately held by the queue, so match the delay.
sub watchdogs { scalar grep { defined $_->[0] && abs($_->[1] - 120) < 1 } @made }

my @answer;
my $q = Plugins::ListenBrainzFreshReleases::DetailWarm->new(
    key => sub { $_[0]{id} }, pause => sub { 0 }, log => bless({}, 'T::Log'),
    run => sub { push @answer, $_[1] });

$q->enqueue([{ id => 'answered' }], 0);
advance($NOW + 1);
ok(scalar @answer == 1, 'precondition: the job started');
ok(watchdogs() == 1, 'control: a RUNNING job holds its watchdog');
$answer[0]->();
@answer = ();   # the job's code lets go of its callback, as a real one does
ok(watchdogs() == 0, 'an ANSWERED job: nothing holds its watchdog');

$q->enqueue([{ id => 'silent' }], 0);
advance($NOW + 1);
ok(scalar @answer == 1, 'precondition: the second job started');
@answer = ();   # it never answers, and drops its callback
advance($NOW + 121);
ok(($q->stats->{failed} // 0) == 1, 'precondition: the watchdog fired and failed the job');
ok(watchdogs() == 0, 'a TIMED-OUT job: nothing holds its watchdog');

print "\n$pass passed, $fail failed\n";
print "  FAILED: $_\n" for @failed;
exit($fail ? 1 : 0);
