#!/usr/bin/env perl
# t_pumpcycle.pl — a closure that calls itself through its own variable must let go of
# it when its work ends, and a late answer must then be a no-op, not a crash.
#
# THE CLASS (code review 2026-10-22, found while fixing the killed-timer cycle). The
# shape is the 0.9.95 one:
#     my $pump; $pump = sub { ... $pump->() ... };
# The closure captures its own variable, so it is never freed, and with it everything
# it holds: $finish, the slots, the caller's callback. 1.0.43 declares the variable
# before $finish, undefs it there (or at the chain's one end), and guards every call
# INSIDE the closure with `if $x`, because after a watchdog finish a late answer still
# reaches those call sites.
#
# THE OBSERVABLE: each test hands the sub a callback, keeps only a WEAK copy, and asks
# afterwards whether anything still holds it. Through $finish, a leaked pump holds it.
# The timers are LMS 9.1-shaped (weak store, watcher closes over itself, KILL undefs the
# closure's copy, $sub->($obj, @args)), so a timer cannot hold it either once settled.
#
#   1. _resolveTracks — answered; watchdog-cut then a LATE answer (paced and not)
#   2. _fanFollowers  — answered; deadline-cut then a late answer
#   3. DSTM::_resolveArtistMbids — answered, synchronously and asynchronously
#   4. _searchBandcampOnly — no match; budget timer then a late answer
#   5. API::getRecordingMetadata — answered, failed, 429-retried; a stray second answer
#   6. API::getRecordingMetadata — a chunk that never calls back (the watchdog)
#   7. API::autodetectMirror — no mirror, a mirror found; stray answers after the end
#   (the trending-albums gate lives in t_spotifybackoff.pl section 6, which has its harness)
#
# ANTI-TESTED with LBF_BROWSE= / LBF_DSTM= / LBF_API= copies: the HEAD code (no release) holds every
# callback; dropping one `if $pump` guard makes the late answer die, reported as a FAIL.
use strict;
use warnings;
no warnings 'once';
use FindBin;
use File::Spec;
use Scalar::Util qw(weaken);

our $NOW;
BEGIN { $NOW = 1000; *CORE::GLOBAL::time = sub () { $main::NOW } }
use Time::HiRes ();
{ no warnings 'redefine'; *Time::HiRes::time = sub () { $main::NOW } }

my $ROOT   = File::Spec->catdir($FindBin::Bin, '..');
my $BROWSE = $ENV{LBF_BROWSE} || File::Spec->catfile($ROOT, 'ListenBrainzFreshReleases', 'Browse.pm');
my $DSTMF  = $ENV{LBF_DSTM}   || File::Spec->catfile($ROOT, 'ListenBrainzFreshReleases', 'DSTM.pm');
my $APIF   = $ENV{LBF_API}    || File::Spec->catfile($ROOT, 'ListenBrainzFreshReleases', 'API.pm');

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
# A die inside a late callback is the defect a missing guard produces: report it as a
# FAIL with the message rather than letting it take the rest of the suite down.
sub lives { my ($code, $what) = @_; my $ok = eval { $code->(); 1 }; ok($ok, $what . ($ok ? '' : " — died: $@")); }

sub slurp { my ($f) = @_; open(my $fh, '<:encoding(UTF-8)', $f) or die "$f: $!"; local $/; <$fh> }
sub grab {   # brace-matched verbatim extraction (regex scan; see t_spotifybackoff.pl)
    my ($src, $name) = @_;
    $src =~ /^sub \Q$name\E\b\s*\{/mg or die "no sub $name\n";
    my ($start, $depth, $end) = ($-[0], 1, length $src);
    while ($src =~ /([{}])/g) { $1 eq '{' ? $depth++ : $depth--; next if $depth; $end = pos($src); last }
    pos($src) = undef;
    return substr($src, $start, $end - $start) . "\n";
}
sub constant_of {
    my ($src, $name) = @_;
    my ($v) = $src =~ /use constant \Q$name\E\s*=>\s*([^;]+);/ or die "no constant $name\n";
    $v =~ s{#.*$}{};
    return eval $v;
}
sub lift {
    my ($pkg, $src, @subs) = @_;
    my $code = join '', map { grab($src, $_) } @subs;
    eval "package $pkg; no strict 'vars'; $code 1" or die "lift @subs into $pkg: $@";
}
sub constants {
    my ($pkg, $src, @names) = @_;
    eval "package $pkg; use constant { " . join(', ', map { "$_ => " . constant_of($src, $_) } @names) . " }; 1"
        or die $@;
}

# --- LMS 9.1-shaped timers ----------------------------------------------------------
my @slot;
{
    package T::Watcher;
    sub new { bless { cb => $_[1] }, $_[0] }
    sub cb  { $_[0]{cb} }
}
$INC{'Slim/Utils/Timers.pm'} = 1;
{
    no warnings 'redefine';
    *Slim::Utils::Timers::setTimer = sub {
        my ($obj, $when, $sub, @args) = @_;
        my $w;
        $w = T::Watcher->new(sub {
            if (($_[0] // '') eq 'KILL') { undef $w; return }
            $sub->($obj, @args);
            undef $w;
        });
        push @slot, [ $w, $when ];
        weaken($slot[-1][0]);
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
}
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
{ package T::Log; sub info {} sub warn {} sub error {} sub debug {} sub is_debug { 0 } sub is_info { 0 } }

my $bsrc = slurp($BROWSE);
my $dsrc = slurp($DSTMF);

# Hand $fn a callback; return (weak copy of the callback, flag set when it was called).
# The strong reference lives only inside the code under test from then on.
sub probe {
    my $called = 0;
    my $cb = sub { $called++ };
    my $weak = $cb;
    weaken($weak);
    return ($cb, \$weak, \$called);
}

# =============================================================================
section('1. _resolveTracks lets go of its pump');
# =============================================================================
{
    package R;
    our (@inflight, %SYNC, $BACKING_OFF);
    our $log = bless {}, 'T::Log';
    sub _spotifyBackingOff { $BACKING_OFF ? 1 : 0 }
    sub _findPlayableTrack {
        my ($client, $cb, $artist, $title) = @_;
        return $cb->(undef, 0, 0) if $SYNC{$title};   # a cache hit answers in-loop
        push @inflight, $cb;
        return;
    }
}
constants('R', $bsrc, qw(PLAYLIST_CONCURRENCY PLAYLIST_TIMEOUT PACED_TRACK_GAP));
lift('R', $bsrc, '_resolveTracks');

sub resolve {
    my (%o) = @_;
    @slot = (); @R::inflight = ();
    %R::SYNC = map { ("t$_" => 1) } 1 .. ($o{sync} // 0);
    $R::BACKING_OFF = $o{paced} ? 1 : 0;
    my @tracks = map { { artist => 'a', title => "t$_" } } 1 .. ($o{total} // 3);
    my ($cb, $weak, $called) = probe();
    R::_resolveTracks('player', \@tracks, $cb, undef, 0, ($o{paced} ? (paced => 1) : ()));
    return ($weak, $called);
}

{
    my ($weak, $called) = resolve(total => 3);
    ok(defined $$weak, 'control: a PENDING resolve holds its callback');
    $_->(undef, 0, 0) for @R::inflight;
    @R::inflight = ();   # the resolver lets go of its callbacks, as a real one does
    ok($$called == 1, 'precondition: the answered resolve called back once');
    ok(!defined $$weak, 'an ANSWERED resolve: nothing holds its callback');
}
{
    my ($weak, $called) = resolve(total => 3, sync => 3);
    ok($$called == 1, 'precondition: an all-cached resolve finished inside its own pump');
    ok(!defined $$weak, 'a SYNCHRONOUS resolve (pump undefined while running): nothing holds its callback');
}
{
    my ($weak, $called) = resolve(total => 10);
    my @late = @R::inflight;
    @R::inflight = ();
    advance($NOW + 46);
    ok($$called == 1, 'precondition: the watchdog finished the resolve');
    lives(sub { $_->(undef, 0, 0) for @late }, 'a LATE answer after the watchdog is a no-op, not a crash');
    ok(scalar @R::inflight == 0, 'and it launches nothing more');
    @late = ();
    ok(!defined $$weak, 'a WATCHDOG-cut resolve: nothing holds its callback');
}
{
    my ($weak, $called) = resolve(total => 10, paced => 1);
    my @late = @R::inflight;
    @R::inflight = ();
    advance($NOW + 46);
    ok($$called == 1, 'precondition: the paced resolve was finished by its watchdog');
    ok(!grep({ defined $_->[0] } @slot), 'precondition: nothing is armed once the watchdog finished it');
    lives(sub { $_->(undef, 0, 0) for @late }, 'a late answer on a PACED pass is a no-op');
    # Code review 2026-10-23: the paced branch armed a fresh PACED_TRACK_GAP wakeup for a
    # pass that had already ended (the gate's $finish killed its own; this one did not).
    ok(!grep({ defined $_->[0] } @slot), 'and it arms no gap wakeup for the finished pass');
    @late = ();
    lives(sub { advance($NOW + 5) }, 'nothing left to fire');
    ok(!defined $$weak, 'a paced, watchdog-cut resolve: nothing holds its callback');
}
{
    # A gap wakeup PENDING when the watchdog ends the pass: $finish stops it then, not
    # PACED_TRACK_GAP later.
    my $t0 = $NOW;
    my ($weak, $called) = resolve(total => 10, paced => 1);
    advance($t0 + 44);
    my $first = shift @R::inflight;
    $first->(undef, 0, 0);   # a live completion while backing off: arms the gap
    ok((grep { defined $_->[0] } @slot) == 2, 'precondition: the watchdog and a gap wakeup are armed');
    advance($t0 + 45.5);
    ok($$called == 1, 'precondition: the watchdog finished the resolve before the gap was due');
    ok(!grep({ defined $_->[0] } @slot), 'the finish stops the pending gap wakeup');
    @R::inflight = ();
}

# =============================================================================
section('2. _fanFollowers lets go of its pump');
# =============================================================================
{
    package F;
    our $log = bless {}, 'T::Log';
    our @inflight;
}
constants('F', $bsrc, qw(FOLLOWER_FANOUT FANOUT_DEADLINE));
lift('F', $bsrc, '_fanFollowers');
my $fetch = sub { my ($u, $cb) = @_; push @F::inflight, $cb };
{
    @slot = (); @F::inflight = ();
    my ($cb, $weak, $called) = probe();
    F::_fanFollowers([ map { "u$_" } 1 .. 15 ], $fetch, $cb);
    undef $cb;   # from here only the code under test holds it
    ok(defined $$weak, 'control: a PENDING fan-out holds its callback');
    while (my $c = shift @F::inflight) { $c->([]) }
    ok($$called == 1, 'precondition: the fan-out answered every follower');
    ok(!defined $$weak, 'an ANSWERED fan-out: nothing holds its callback');
}
{
    @slot = (); @F::inflight = ();
    my ($cb, $weak, $called) = probe();
    F::_fanFollowers([ map { "u$_" } 1 .. 15 ], $fetch, $cb);
    undef $cb;   # from here only the code under test holds it
    my @late = @F::inflight;
    @F::inflight = ();
    advance($NOW + 31);
    ok($$called == 1, 'precondition: the deadline cut the fan-out');
    lives(sub { $_->([]) for @late }, 'a late follower after the deadline is a no-op');
    @late = ();
    ok(!defined $$weak, 'a DEADLINE-cut fan-out: nothing holds its callback');
}

# =============================================================================
section('3. DSTM::_resolveArtistMbids lets go of its pump');
# =============================================================================
{
    package D;
    our @inflight;
    our $API = 'D::API';
    sub D::API::getArtistMbidByName { my (undef, $name, $ok, $err) = @_; push @inflight, $ok }
}
constants('D', $dsrc, 'MBID_RESOLVE_CONCURRENCY');
lift('D', $dsrc, '_resolveArtistMbids');
{
    my ($cb, $weak, $called) = probe();
    D::_resolveArtistMbids([ map { { name => "n$_" } } 1 .. 9 ], $cb);
    undef $cb;
    ok(defined $$weak, 'control: a PENDING lookup holds its callback');
    while (my $c = shift @D::inflight) { $c->('mbid') }
    ok($$called == 1, 'precondition: every name was looked up');
    ok(!defined $$weak, 'an ANSWERED lookup: nothing holds its callback');
}
{
    my ($cb, $weak, $called) = probe();
    D::_resolveArtistMbids([ map { { name => "n$_", artist_mbid => "m$_" } } 1 .. 9 ], $cb);
    undef $cb;
    ok($$called == 1, 'precondition: inline MBIDs resolve synchronously');
    ok(!defined $$weak, 'a SYNCHRONOUS lookup: nothing holds its callback');
}

# =============================================================================
section('4. _searchBandcampOnly lets go of its search chain');
# =============================================================================
{
    package C;
    our @inflight;
    our $log   = bless {}, 'T::Log';
    our $cache = bless {}, 'C::Cache';
    sub C::Cache::set { 1 }
    sub _norm { lc($_[0] // '') }
    sub _streamId { join '|', map { $_ // '' } @_ }
    sub _bcMarkerKey { "m:$_[0]" }
    sub _bandcampArtists { ($_[0]) }
    sub _streamingAdapters { ( { name => 'Bandcamp', run => sub { push @inflight, $_[5] } } ) }
}
constants('C', $bsrc, qw(STREAM_NOMATCH_TTL STREAM_SVC_TIMEOUT));
lift('C', $bsrc, '_spellQuery');
lift('C', $bsrc, '_searchBandcampOnly');
{
    @slot = (); @C::inflight = ();
    my ($cb, $weak, $called) = probe();
    C::_searchBandcampOnly('player', $cb, 'Artist', 'Album', 'mbid');
    undef $cb;
    ok(defined $$weak, 'control: a PENDING search holds its callback');
    while (my $c = shift @C::inflight) { $c->([]) }
    ok($$called == 1, 'precondition: every query missed and it reported no match');
    ok(!defined $$weak, 'a NO-MATCH search: nothing holds its callback');
}
{
    @slot = (); @C::inflight = ();
    my ($cb, $weak, $called) = probe();
    C::_searchBandcampOnly('player', $cb, 'Artist', 'Album', 'mbid');
    undef $cb;
    my @late = @C::inflight;
    @C::inflight = ();
    advance($NOW + 31);
    ok($$called == 1, 'precondition: the budget timer ended the search');
    lives(sub { $_->([]) for @late }, 'a late miss after the budget is a no-op, not a crash');
    ok(scalar @C::inflight == 0, 'and it starts no further search');
    @late = ();
    ok(!defined $$weak, 'a TIMED-OUT search: nothing holds its callback');
}

# =============================================================================
section('5. API::getRecordingMetadata lets go of its chunk chain');
# =============================================================================
# Left alone in 1.0.43 by the 1.0.35 decision ("so their code path does not move");
# fixed in 1.0.44 at Simon's call. Every caller goes through here: the playlist and
# follow-list years, DSTM's Recommended pool, and the Weekly Tracks map + $fillMeta.
{
    package M;
    our (@inflight, $RL);
    our $log = bless {}, 'T::Log';
    use constant { BASE_URL => 'https://lb.test', METADATA_CHUNK => 50, RECMETA_AGE => 30 * 86400,
                   LB_RETRY_MAX => 3 };
    sub USER_AGENT { 'test' }
    sub from_json { {} }
    sub _mergeRecordingMetadata { }
    sub _factFresh { 0 }
    sub _lbWait { 0 }
    sub _lbIsRateLimited { $RL ? 1 : 0 }
    sub _lbResetIn { 2 }
    sub Plugins::ListenBrainzFreshReleases::DB::recGet { {} }
    sub Plugins::ListenBrainzFreshReleases::DB::recPut { 1 }
    $INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = 1;
    sub Slim::Networking::SimpleAsyncHTTP::new { my ($c, $ok, $err) = @_; bless { ok => $ok, err => $err }, $c }
    sub Slim::Networking::SimpleAsyncHTTP::get { push @inflight, $_[0] }
    sub T::Resp::content { '{}' }
    sub T::Resp::error   { 'refused' }
}
constants('M', slurp($APIF), qw(RECMETA_TIMEOUT RECMETA_WATCHDOG_PAD));   # lifted, never retyped
lift('M', slurp($APIF), 'getRecordingMetadata');
my $resp = bless {}, 'T::Resp';
my @ids = map { sprintf 'mbid-%03d', $_ } 1 .. 120;   # three chunks of 50
sub answerAll { my ($how) = @_; while (my $h = shift @M::inflight) { $h->{$how}->($resp) } }
{
    @slot = (); @M::inflight = (); $M::RL = 0;
    my ($cb, $weak, $called) = probe();
    M->getRecordingMetadata(\@ids, $cb);
    undef $cb;
    ok(defined $$weak, 'control: a PENDING lookup holds its callback');
    answerAll('ok');
    ok($$called == 1, 'precondition: all three chunks answered and it called back once');
    ok(!defined $$weak, 'an ANSWERED lookup: nothing holds its callback');
}
{
    @slot = (); @M::inflight = (); $M::RL = 0;
    my ($cb, $weak, $called) = probe();
    M->getRecordingMetadata(\@ids, $cb);
    undef $cb;
    answerAll('err');
    ok($$called == 1, 'precondition: every chunk failed and it still called back once');
    ok(!defined $$weak, 'a FAILED lookup: nothing holds its callback');
}
{
    @slot = (); @M::inflight = (); $M::RL = 1;
    my ($cb, $weak, $called) = probe();
    M->getRecordingMetadata(\@ids, $cb, wait_until => $NOW + 30);
    undef $cb;
    (shift @M::inflight)->{err}->($resp);   # the first chunk is refused with a 429
    ok(scalar @slot == 1 && !@M::inflight, 'precondition: the 429 armed a retry timer');
    $M::RL = 0;
    advance($NOW + 3);
    answerAll('ok');
    ok($$called == 1, 'precondition: the retried lookup finished');
    ok(!defined $$weak, 'a 429-RETRIED lookup: nothing holds its callback');
}
{
    @slot = (); @M::inflight = (); $M::RL = 0;
    my ($cb, $weak, $called) = probe();
    M->getRecordingMetadata([ 'mbid-x' ], $cb);
    undef $cb;
    my $h = shift @M::inflight;
    $h->{ok}->($resp);
    ok($$called == 1, 'precondition: the one-chunk lookup finished');
    lives(sub { $h->{err}->($resp) }, 'a STRAY second answer after the end is a no-op, not a crash');
    ok($$called == 1 && !@M::inflight, 'and it neither calls back again nor sends anything');
    undef $h;
    ok(!defined $$weak, 'and nothing holds its callback');
}

# =============================================================================
section('6. API::getRecordingMetadata survives a chunk that never calls back');
# =============================================================================
my $WD = M::RECMETA_TIMEOUT() + M::RECMETA_WATCHDOG_PAD() + 0.5;   # one watchdog period, just past it
# Fourth code review 2026-10-23, finding 1. LMS resolves the host BEFORE it arms the
# request's own timeout, so a hung async DNS lookup answers neither callback (seen live:
# a DNS hang outlasted CoverFetch's watchdog twice). Without a watchdog of its own the
# chain stopped there: $onDone never ran, and the warm's playlist stage, the follower
# builds behind it and the Weekly Tracks build waited for ever.
{
    @slot = (); @M::inflight = (); $M::RL = 0;
    my ($cb, $weak, $called) = probe();
    M->getRecordingMetadata(\@ids, $cb);   # three chunks
    undef $cb;
    my $lost = shift @M::inflight;          # the first chunk never answers
    ok(!$$called && !@M::inflight, 'precondition: one chunk in flight, nothing answered');
    advance($NOW + $WD);
    ok(scalar @M::inflight == 1, 'the watchdog gives the lost chunk up and the NEXT chunk is sent');
    answerAll('ok');
    ok($$called == 1, 'the lookup still finishes and calls back once');
    lives(sub { $lost->{ok}->($resp); $lost->{err}->($resp) },
          'the lost chunk answering LATE (both callbacks) is a no-op, not a crash');
    ok($$called == 1 && !@M::inflight, 'and it neither calls back again nor sends another chunk');
    ok(!grep({ defined $_->[0] } @slot), 'no timer is left armed');
    undef $lost;
    ok(!defined $$weak, 'and nothing holds its callback');
}
{
    @slot = (); @M::inflight = (); $M::RL = 0;
    my ($cb, $weak, $called) = probe();
    M->getRecordingMetadata(\@ids, $cb);
    undef $cb;
    my @lost;
    for (1 .. 3) { push @lost, shift @M::inflight; advance($NOW + $WD) }
    ok($$called == 1, 'EVERY chunk lost: it still calls back once, after the last watchdog');
    ok(!@M::inflight, 'and sends nothing more');
    @lost = ();
    ok(!defined $$weak, 'and nothing holds its callback');
}
{
    @slot = (); @M::inflight = (); $M::RL = 0;
    my ($cb, $weak, $called) = probe();
    M->getRecordingMetadata(\@ids, $cb);
    undef $cb;
    my $armed = grep { defined $_->[0] } @slot;
    ok($armed == 1, 'control: a chunk in flight has exactly one watchdog armed');
    (shift @M::inflight)->{ok}->($resp);
    ok((grep { defined $_->[0] } @slot) == 1, 'an answer kills its watchdog; the next chunk arms its own');
    my ($due) = map { $_->[1] } grep { defined $_->[0] } @slot;
    ok(defined $due && $due - $NOW > 15, 'and the watchdog waits past the 15 s request timeout');
    answerAll('ok');
    ok($$called == 1 && !grep({ defined $_->[0] } @slot), 'a healthy lookup ends with no timer armed');
}

# =============================================================================
section('7. API::autodetectMirror lets go of its probe chain');
# =============================================================================
# Fifth code review 2026-10-23. `my $try; $try = sub { ... $try->() ... }` on ONE line,
# so t_timercycle §1b's start-of-line scan never saw it. It runs at every startup with
# no mb_base_url set (once per MB_AUTO_TTL), and each run kept $try, its probe state
# and the caller's callback.
{
    package A;
    our ($prefs, $cache, @MB_AUTO_CANDIDATES, $NAME, %SET);
    our $log = bless {}, 'T::Log';
    @MB_AUTO_CANDIDATES = ('http://localhost:5000/ws/2/', 'http://127.0.0.1:5000/ws/2/');
    sub USER_AGENT { 'test' }
    sub from_json { +{ name => $NAME } }
    $prefs = bless {}, 'A::Prefs'; sub A::Prefs::get { '' }
    $cache = bless {}, 'A::Cache';
    sub A::Cache::get { undef }
    sub A::Cache::set { $A::SET{$_[1]} = $_[2]; 1 }
}
{
    my $asrc = slurp($APIF);
    # Lifted, never retyped; installed by hand because constants() does not quote strings.
    for my $n (qw(MB_AUTO_KEY MB_AUTO_TTL MB_PROBE_MBID MB_PROBE_NAME)) {
        my $v = constant_of($asrc, $n);
        no strict 'refs';
        *{"A::$n"} = sub () { $v };
    }
    lift('A', $asrc, 'autodetectMirror');
}
{
    @M::inflight = (); %A::SET = (); $A::NAME = 'nobody';
    my ($cb, $weak, $called) = probe();
    A->autodetectMirror($cb);
    undef $cb;
    ok(defined $$weak, 'control: a PENDING probe holds its callback');
    my $h1 = shift @M::inflight;
    $h1->{err}->($resp);                          # nothing on localhost:5000
    ok(scalar @M::inflight == 1, 'precondition: the first candidate failed and the second is probed');
    my $h2 = shift @M::inflight;
    $h2->{ok}->($resp);                           # answers, but not MusicBrainz
    ok($$called == 1 && !@M::inflight, 'precondition: NO mirror found, it called back once');
    ok(exists $A::SET{ A::MB_AUTO_KEY() } && $A::SET{ A::MB_AUTO_KEY() } eq '',
       'precondition: "none" is remembered, as before');
    lives(sub { $h2->{err}->($resp) }, 'a STRAY second answer after the end is a no-op, not a crash');
    ok($$called == 1 && !@M::inflight, 'and it neither calls back again nor probes again');
    undef $h1; undef $h2;
    ok(!defined $$weak, 'NO mirror: nothing holds its callback');
}
{
    @M::inflight = (); %A::SET = (); $A::NAME = A::MB_PROBE_NAME();
    my ($cb, $weak, $called) = probe();
    A->autodetectMirror($cb);
    undef $cb;
    my $h = shift @M::inflight;
    $h->{ok}->($resp);                            # the first candidate is MusicBrainz
    ok($$called == 1 && !@M::inflight, 'precondition: a mirror found on the first candidate, called back once');
    ok(($A::SET{ A::MB_AUTO_KEY() } // '') eq $A::MB_AUTO_CANDIDATES[0], 'precondition: and remembered');
    lives(sub { $h->{ok}->($resp) }, 'a STRAY second MusicBrainz answer after the end is a no-op, not a crash');
    ok($$called == 1 && !@M::inflight, 'and it does not call back a second time');
    undef $h;
    ok(!defined $$weak, 'a mirror FOUND: nothing holds its callback');
}

print "\n$pass passed, $fail failed\n";
print "  FAILED: $_\n" for @failed;
exit($fail ? 1 : 0);
