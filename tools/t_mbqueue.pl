#!/usr/bin/env perl
#
# t_mbqueue.pl — the two request queues and the tracklist source (2026-09-14).
#
# WHY. On 2026-09-14 the live server logged ~80 MusicBrainz 503s in ten minutes
# after a restart. MusicBrainz's rule is ~1 request per second per IP, averaged,
# and above it EVERY request from the IP is refused. Five code paths called it and
# each paced itself at best, so the sum went over. The fix is structural:
#
#   1. API::_mbGet — ONE queue for public MusicBrainz: one in flight, MB_GAP apart,
#      nothing sent during the shared 503 backoff. A mirror is not queued.
#   2. API::_hostedGet — ONE queue for the LMS-community API: one in flight (MAI's
#      own precedent for this service), the existing 429 backoff and budgets.
#   3. API::getTracklist — ListenBrainz by release group first, MusicBrainz for the
#      exact release only when ListenBrainz has none.
#
# Everything is driven BEHAVIOURALLY over a fake clock and a transport that answers
# only when the test says so, because the properties are "how many requests are out
# at once" and "when does the next one go", which no pattern match can show.
#
# The subs are lifted from the real API.pm (LBF_API overrides it), not restated.
# ANTI-TEST, each should turn its own section red:
#   - _mbPump: drop `!$mbInFlight &&` from the while            -> 1 red
#   - _mbPump: ignore $mbBusyUntil                              -> 2 red
#   - _mbSend: release AFTER the caller's callback, no local     -> 4 red
#   - _mbSend / _mbIsGlobalRetry: the shed + global retry          -> 4c red
#     (every planted bug caught: python3 -I tools/mut_mbretry.py)
#   - _hostedPump: drop `!$hostedInFlight &&`                   -> 5 red
#   - getTracklist: skip ListenBrainz and go straight to MB     -> 7 red

use strict;
use warnings;
use FindBin;
use JSON::PP ();

our $now = 100;
BEGIN { *CORE::GLOBAL::time = sub { int $main::now } }
# LOAD Time::HiRes BEFORE replacing its clock. SingleFlight.pm does `use
# Time::HiRes ()`, and loading the real module after the override silently puts the
# real clock back — the queue then waits on wall-clock time the fake clock never
# reaches, which reads exactly like a queue that never sends its second request.
use Time::HiRes ();
BEGIN { no warnings 'redefine'; *Time::HiRes::time = sub () { $main::now } }

my ($pass, $fail) = (0, 0);
sub ok { my ($c, $m) = @_; die "ok() needs a message\n" unless defined $m && length $m;
         if ($c) { $pass++; print "  ok   $m\n" } else { $fail++; print "  FAIL $m\n" } }
sub is { my ($g, $w, $m) = @_; $g //= '(undef)'; $w //= '(undef)';
         if ($g eq $w) { $pass++; print "  ok   $m\n" }
         else { $fail++; print "  FAIL $m  ->  '$g' (wanted '$w')\n" } }
sub section { print "\n$_[0]\n", '-' x 74, "\n" }

# ---------------------------------------------------------------- the stubs --
our (@TIMERS, @HTTP);
{
    package Slim::Utils::Timers;
    sub setTimer { my $t = [@_]; push @main::TIMERS, $t; $t }
    sub killSpecific { $_[0][4] = 1 if ref $_[0] }
    $INC{'Slim/Utils/Timers.pm'} = 1;

    package Slim::Utils::Log;
    sub logger { bless {}, 'T::Log' }
    $INC{'Slim/Utils/Log.pm'} = 1;
    package T::Log; sub info { push @main::LOG, $_[1] } sub warn { push @main::LOG, $_[1] } sub error {} sub is_info { 0 }

    package Slim::Utils::Misc;     # no apiHeaders: the literal-header fallback is used

    # A transport that answers ONLY when the test calls ->answer / ->fail. $SYNC
    # makes it answer inside ->get instead, the shape of a cached transport.
    package Slim::Networking::SimpleAsyncHTTP;
    our $SYNC;
    sub new { my ($c, $ok, $err, $opt) = @_; bless { ok => $ok, err => $err, opt => $opt }, $c }
    sub get {
        my ($self, $url, @h) = @_;
        $self->{url} = $url; $self->{headers} = {@h};
        push @main::HTTP, $self;
        $self->answer($SYNC) if defined $SYNC;
        return 1;
    }
    sub answer { my ($s, $body) = @_; $s->{ok}->(T::Resp->new(content => $body)) }
    sub fail   { my ($s, %r) = @_; $s->{err}->(T::Resp->new(%r), $r{error}) }
    # LMS'S OWN SHAPE (9.1 SimpleAsyncHTTP::onError line 96): ->ecb($self, $error,
    # $http->response). The async object first, which carries ->error and NO code or
    # headers on this path; the HTTP::Response with the status and the headers
    # THIRD; no body (Async::HTTP stops at the headers on a non-2xx). A refusal
    # given only the first argument's shape would pass against a transport that
    # cannot exist (ledger notes, 2026-10-15 `X-RateLimit-Reset-In is NEVER READ`).
    sub error  { $_[0]{error} }
    sub refuse {
        my ($s, %r) = @_;
        $s->{error} = $r{error} // "$r{code} Service Unavailable";
        $s->{err}->($s, $s->{error}, T::Resp->new(code => $r{code}, h => $r{headers} || {}));
    }

    package T::Resp;
    sub new     { my ($c, %a) = @_; bless {%a}, $c }
    sub content { $_[0]{content} // '' }
    sub code    { $_[0]{code} }
    sub error   { $_[0]{error} }
    sub header  { my ($s, $k) = @_; my %h = map { (lc $_ => $s->{h}{$_}) } keys %{ $s->{h} || {} }; $h{lc $k} }
    sub headers { bless {}, 'T::Headers' }
    package T::Headers; sub header { undef }

    package T::Cache;
    sub new { bless { v => {}, ttl => {} }, shift }
    sub get { $_[0]{v}{$_[1]} }
    sub set { $_[0]{v}{$_[1]} = $_[2]; $_[0]{ttl}{$_[1]} = $_[3]; 1 }
}

sub advance {
    my ($to) = @_;
    my $n = 0;
    while (1) {
        @TIMERS = sort { $a->[1] <=> $b->[1] } grep { !$_->[4] } @TIMERS;
        last unless @TIMERS && $TIMERS[0][1] <= $to;
        die "timer spin\n" if ++$n > 10000;
        my $t = shift @TIMERS;
        $now = $t->[1] if $t->[1] > $now;
        $t->[2]->($t->[0], @{$t}[3 .. $#$t]);
    }
    $now = $to if $to > $now;
}
sub inflight { scalar grep { !$_->{done} } @HTTP }

# ---------------------------------------------------------------- the lift --
my $API = $ENV{LBF_API} || "$FindBin::Bin/../ListenBrainzFreshReleases/API.pm";
open my $fh, '<', $API or die "$API: $!";
my $SRC = do { local $/; <$fh> };
sub grab {
    my ($name) = @_;
    return $1 if $SRC =~ /^(sub \Q$name\E \{[^\n]*\}\n)/m;          # one-liner
    return $1 if $SRC =~ /^(sub \Q$name\E \{.*?^\})/ms;
    die "t_mbqueue: sub $name not found in $API\n";
}

require "$FindBin::Bin/../ListenBrainzFreshReleases/SingleFlight.pm";
$INC{'Plugins/ListenBrainzFreshReleases/SingleFlight.pm'} = 1;
{
    package Plugins::ListenBrainzFreshReleases::API::LostResponse;
    sub new { bless {}, shift } sub code { 0 } sub error { 'timed out' } sub content { '' }
    package Plugins::ListenBrainzFreshReleases::DB;
    sub kver { $_[0] . '1:' }
}

# The constants the lifted subs expect, read out of the real file so a change there
# is a change here. Installed BEFORE the lift compiles: under strict subs a bareword
# constant must already exist when the code naming it is compiled.
for my $c (qw(MB_GAP MB_WATCHDOG_PAD MB_BACKOFF_START MB_BACKOFF_MAX
              MB_SHED_RETRIES MB_SHED_WAIT MB_GLOBAL_WAIT_MAX
              HOSTED_BACKOFF_START HOSTED_BACKOFF_MAX HOSTED_RETRY_MAX HOSTED_WAIT_MAX
              HOSTED_WATCHDOG_PAD)) {
    my ($v) = $SRC =~ /^use constant \Q$c\E\s*=>\s*([\d.]+)/m or die "constant $c not found\n";
    no strict 'refs';
    *{"Q::$c"} = sub () { $v };
}

my $code = join "\n", map { grab($_) } qw(
    _mbWait _mbIsRateLimited _mbNoteLimit _mbNoteOk
    _mbIsShed _mbIsGlobalRetry _mbIsGlobal _mbRetryAfterRaw _mbRetryAfter
    _mbIsPublicUrl _mbGet _mbPump _mbSend
    _hostedWait _hostedIsRateLimited _hostedNoteLimit _hostedNoteOk
    _hostedGet _hostedPump _hostedSend
    _lbWait _lbNoteLimit _lbIsRateLimited
    _hasTracks _lbTracksKey peekTracklist getTracklist _fetchLbTracklist _parseLbTracklist
);
eval <<"EOF" or die $@;
package Q;
no strict 'vars';
use constant USER_AGENT => 'test/1';
use constant PLUGIN_PACKAGE => 'Plugins::ListenBrainzFreshReleases::Plugin';
use constant BASE_URL => 'https://api.listenbrainz.org';
use constant HOSTED_BASE_URL => 'https://api.lms-community.org/music/';
use constant HOSTED_TIMEOUT => 4;
use constant MB_FOUND_TTL => 30 * 86400;
use constant MB_EMPTY_TTL => 86400;
use constant LB_RETRY_MAX => 3;
use constant LB_BACKOFF_MIN => 2;
use constant LB_BACKOFF_CAP => 30;
our \$log = bless {}, 'T::Log';
our \$cache = T::Cache->new;
sub from_json { JSON::PP->new->utf8(0)->decode(\$_[0]) }
our (\@MBCALLS);
sub getReleaseDetails { my (\$c, \$mbid, \$ok, \$err) = \@_; push \@MBCALLS, \$mbid; \$ok->({ media => [ { position => 1, format => 'CD', tracks => [ { position => 1, title => 'from MB', length => 1 } ] } ] }) }
$code
1;
EOF

no warnings 'once';
sub reset_all {
    @HTTP = (); @TIMERS = (); $now = 100; @main::LOG = ();
    $Slim::Networking::SimpleAsyncHTTP::SYNC = undef;
    @Q::mbQueue = (); $Q::mbInFlight = 0; $Q::mbNextAt = 0; $Q::mbTimer = undef;
    $Q::mbBusyUntil = 0; $Q::mbDelay = 0;
    @Q::hostedQueue = (); $Q::hostedInFlight = 0; $Q::hostedTimer = undef;
    $Q::hostedBusyUntil = 0; $Q::hostedDelay = 0;
    $Q::_lbBusyUntil = 0; @Q::MBCALLS = ();
    $Q::cache = T::Cache->new;
}
sub mark { $_->{done} = 1 for @_ }

my $PUB = 'https://musicbrainz.org/ws/2/';

# ===========================================================================
section '1. MUSICBRAINZ: ONE REQUEST IN FLIGHT, EVER';
{
    reset_all();
    my @got;
    Q::_mbGet("${PUB}a", sub { push @got, 'a' }) for 1;
    Q::_mbGet("${PUB}b", sub { push @got, 'b' });
    Q::_mbGet("${PUB}c", sub { push @got, 'c' });
    is(scalar @HTTP, 1, 'three callers at once send ONE request');

    advance(105);                                 # far past the gap, first still out
    is(scalar @HTTP, 1, 'the gap passing does not release a second while one is in flight');

    $HTTP[0]->answer('{}'); mark($HTTP[0]);
    is($got[0], 'a', 'the first caller is answered');
    is(scalar @HTTP, 2, 'the moment it lands (gap already long past), the next goes');
    ok(scalar($HTTP[1]{url} =~ m{/b$}), '...in the order they were queued');
}

# ===========================================================================
section '2. MUSICBRAINZ: MB_GAP BETWEEN SENDS, AND NOTHING DURING A 503 BACKOFF';
{
    reset_all();
    Q::_mbGet("${PUB}a", sub {});
    Q::_mbGet("${PUB}b", sub {});
    $HTTP[0]->answer('{}');                       # answered at t=100, sent at t=100
    is(scalar @HTTP, 1, 'a fast answer does not let the next one out early');
    advance(100 + Q::MB_GAP() - 0.05);
    is(scalar @HTTP, 1, '...not even just before MB_GAP');
    advance(100 + Q::MB_GAP());
    is(scalar @HTTP, 2, '...and it goes exactly MB_GAP after the previous SEND');

    # A refusal: the queue notes it, the caller is told, and the next waits it out.
    reset_all();
    my @err;
    Q::_mbGet("${PUB}a", sub {}, sub { push @err, $_[1] // ($_[0] && $_[0]->error) });
    Q::_mbGet("${PUB}b", sub {});
    $HTTP[0]->fail(error => '503 Service Temporarily Unavailable');
    is(scalar @err, 1, 'the refused caller\'s error path runs once');
    ok(Q::_mbWait() > 0, 'the queue itself noted the limit on the shared backoff');
    advance(104.9);
    is(scalar @HTTP, 1, 'nothing is sent while the backoff is in force');
    advance(105.1);
    is(scalar @HTTP, 2, '...and the queue resumes when it ends');
    $HTTP[1]->answer('{}');
    is($Q::mbDelay, 0, 'a success clears the backoff curve');

    # ONE CLOCK (2026-11-24): a refusal at a fractional second holds the queue the
    # FULL back-off. Built from whole-second time() the deadline was 105, not
    # 105.75, and the next request went 0.75 s early.
    reset_all();
    Q::_mbGet("${PUB}a", sub {}, sub {});
    Q::_mbGet("${PUB}b", sub {});
    advance(100.75);
    $HTTP[0]->fail(error => '503 Service Temporarily Unavailable');
    advance(105.7);
    is(scalar @HTTP, 1, 'a refusal at 100.75 holds the queue past 105.7 (not cut to the whole second)');
    ok(abs(Q::_mbWait() - 0.05) < 0.001, '...and _mbWait reports what is left of it: 0.05 s, on the same clock');
    advance(105.75);
    is(scalar @HTTP, 2, '...and releases it at exactly 100.75 + MB_BACKOFF_START');
}

# ===========================================================================
section '3. MUSICBRAINZ: A MIRROR IS NOT QUEUED; THE PUBLIC FALLBACK IS';
{
    reset_all();
    Q::_mbGet("${PUB}a", sub {});
    Q::_mbGet('http://plex:5000/ws/2/artist/x', sub {});
    is(scalar @HTTP, 2, 'a request to a local mirror goes out beside a public one');
    Q::_mbGet("${PUB}artist?query=x", sub {});
    is(scalar @HTTP, 2, 'but the public-host retry a mirror search makes IS queued');
    ok(!$Q::mbInFlight || $HTTP[1]{url} =~ /plex/, 'the mirror request never held the public slot');
}

# ===========================================================================
section '4. MUSICBRAINZ: THE QUEUE CANNOT BE WEDGED';
{
    # A transport that never calls back: the watchdog frees the slot and ANSWERS.
    reset_all();
    my @err;
    Q::_mbGet("${PUB}lost", sub { push @err, 'late-ok' }, sub { push @err, ref $_[0] ? $_[0]->error : 'x' });
    Q::_mbGet("${PUB}next", sub {});
    advance(100 + 15 + Q::MB_WATCHDOG_PAD() + 0.1);
    is(scalar @HTTP, 2, 'a lost callback frees the slot after timeout + pad');
    is($err[0], 'timed out', '...answering the caller with a response-shaped object');
    $HTTP[0]->answer('{}');
    is(scalar @err, 1, 'and a late real answer does not call the caller a second time');

    # A caller whose callback dies must not leave the pump guard set.
    reset_all();
    Q::_mbGet("${PUB}dies", sub { die "boom\n" });
    Q::_mbGet("${PUB}after", sub {});
    eval { $HTTP[0]->answer('{}') };
    ok($@ =~ /boom/, '(the caller\'s callback died)');
    advance(102);
    is(scalar @HTTP, 2, 'the next request still goes out after a callback died');

    # A transport that answers synchronously, inside ->get.
    reset_all();
    $Slim::Networking::SimpleAsyncHTTP::SYNC = '{}';
    my $n = 0;
    Q::_mbGet("${PUB}s$_", sub { $n++ }) for 1 .. 3;
    advance(110);
    is($n, 3, 'synchronous answers drain the whole queue across the gap timers');
    is(scalar @HTTP, 3, '...one request each');
    ok($HTTP[1]{url} && $HTTP[2]{url}, '(all three sent)');
}

# ===========================================================================
section '4b. MUSICBRAINZ: A FRONT JOB (THE CONNECTION CHECK) JUMPS THE LINE, NOT THE RULES';
{
    # A warm has a, b, c waiting (a in flight); the connection check then asks for
    # the front twice. It must go ahead of b and c — and still never beside a,
    # never inside MB_GAP, never during a backoff.
    reset_all();
    Q::_mbGet("${PUB}$_", sub {}) for qw(a b c);
    Q::_mbGet("${PUB}f1", sub {}, undef, front => 1);
    Q::_mbGet("${PUB}f2", sub {}, undef, front => 1);
    is(scalar @HTTP, 1, 'a front job does not go out beside the request already in flight');

    $HTTP[0]->answer('{}'); mark($HTTP[0]);       # a lands at t=100, inside the gap
    is(scalar @HTTP, 1, '...nor before MB_GAP has passed');
    advance(100 + Q::MB_GAP());
    ok(scalar(($HTTP[1]{url} // '') =~ m{/f1$}), 'the first front job goes before the earlier-queued b and c');

    $HTTP[1]->answer('{}'); advance(100 + 2 * Q::MB_GAP());
    ok(scalar(($HTTP[2]{url} // '') =~ m{/f2$}), 'two front jobs keep their own order');

    $HTTP[2]->answer('{}'); advance(100 + 3 * Q::MB_GAP());
    ok(scalar(($HTTP[3]{url} // '') =~ m{/b$}), '...and the ordinary queue resumes where it left off');
    is(scalar @HTTP, 4, 'one request per turn throughout');

    # A 503 backoff holds a front job like anything else.
    reset_all();
    Q::_mbGet("${PUB}a", sub {}, sub {});
    Q::_mbGet("${PUB}f", sub {}, undef, front => 1);
    $HTTP[0]->fail(error => '503 Service Temporarily Unavailable');
    advance(104.9);
    is(scalar @HTTP, 1, 'a front job waits out a 503 backoff');
    advance(105.1);
    ok(@HTTP == 2 && scalar(($HTTP[1]{url} // '') =~ m{/f$}), '...and is the first thing sent after it');
}

# ===========================================================================
section '4c. MUSICBRAINZ: A SHED OR A SHORT GLOBAL REFUSAL IS RETRIED, NOT FAILED (2026-11-24)';
{
    # Every refusal here is in LMS's shape (refuse: the headers on the THIRD
    # argument only), so a retry happening at all proves the subs read that one.
    # Times are exact binary fractions (100.25, not 100.2): the queue compares
    # deadlines it adds up itself.
    my $GLOBAL = sub {
        my ($ra) = @_;
        return (code => 503, headers => { 'X-RateLimit-Who' => 'global', 'X-RateLimit-Zone' => 'global',
                                          'x-mb-rate-limiter' => 'lua', (defined $ra ? ('Retry-After' => $ra) : ()) });
    };
    my %SHED = (code => 503, headers => { 'X-RateLimit-Who' => 'search-shed', 'X-RateLimit-Zone' => 'search',
                                          'Retry-After' => '0' });
    my (@ok, @err);

    # (a) Retry-After: 1, exactly as MusicBrainz sends it today.
    reset_all();
    Q::_mbGet("${PUB}a", sub { push @ok, 'a' }, sub { push @err, 'a' });
    Q::_mbGet("${PUB}b", sub { push @ok, 'b' }, sub { push @err, 'b' });
    advance(100.25);
    $HTTP[0]->refuse($GLOBAL->(1)); mark($HTTP[0]);
    is(scalar @err, 0, 'a global refusal naming Retry-After: 1 is not reported to the caller');
    is(Q::_mbWait(), 0, '...it does not start the back-off');
    is($Q::mbDelay, 0, '...nor move the curve');
    advance(101.2);
    is(scalar @HTTP, 1, 'nothing goes before the wait it named has passed (refused at 100.25, + 1 s)');
    advance(101.25);
    is(scalar @HTTP, 2, 'the retry goes once it has');
    ok(scalar(($HTTP[1]{url} // '') =~ m{/a$}), '...and it is the refused request, ahead of b');
    $HTTP[1]->answer('{}'); mark($HTTP[1]);
    is(join(',', @ok), 'a', 'the caller is answered by the retry, once');
    advance(101.25 + Q::MB_GAP() - 0.05);
    is(scalar @HTTP, 2, 'the next caller still waits MB_GAP after the retry was SENT');
    advance(101.25 + Q::MB_GAP());
    ok(@HTTP == 3 && scalar(($HTTP[2]{url} // '') =~ m{/b$}), '...then goes');

    # (b) Retry-After: 0: the queue's own slot, never sooner.
    reset_all(); @ok = (); @err = ();
    Q::_mbGet("${PUB}a", sub { push @ok, 'a' }, sub { push @err, 'a' });
    advance(100.25);
    $HTTP[0]->refuse($GLOBAL->(0));
    advance(100 + Q::MB_GAP() - 0.05);
    is(scalar @HTTP, 1, 'Retry-After: 0 is never re-sent inside MB_GAP of the request it repeats');
    advance(100 + Q::MB_GAP());
    is(scalar @HTTP, 2, '...it goes at the queue\'s next slot');
    is(scalar @err, 0, '...and the caller was never told');

    # (c) Bounded: the refusal after the last retry is reported and backs off.
    reset_all(); @ok = (); @err = ();
    Q::_mbGet("${PUB}a", sub { push @ok, 'a' }, sub { push @err, 'a' });
    for (1 .. Q::MB_SHED_RETRIES()) { $HTTP[-1]->refuse($GLOBAL->(1)); advance($now + 5) }
    is(scalar @HTTP, 1 + Q::MB_SHED_RETRIES(), 'a global refusal is re-sent MB_SHED_RETRIES times');
    is(scalar @err, 0, '(none of them reported)');
    $HTTP[-1]->refuse($GLOBAL->(1));
    is(scalar @err, 1, 'the refusal after the last retry is reported, once');
    ok(Q::_mbWait() > 0, '...and that many in a row DO start the back-off');
    advance($now + 60);
    is(scalar @HTTP, 1 + Q::MB_SHED_RETRIES(), '...and the request is not sent again');

    # (d) A shed: retried at a floor of MB_SHED_WAIT; exhausted, it fails but never backs off.
    reset_all(); @err = ();
    Q::_mbGet("${PUB}s", sub {}, sub { push @err, 's' });
    advance(101);                                  # a slow refusal: the slot (101.1) is near
    $HTTP[0]->refuse(%SHED);
    advance(101 + Q::MB_SHED_WAIT() - 0.05);
    is(scalar @HTTP, 1, 'a shed naming Retry-After: 0 waits at least MB_SHED_WAIT');
    advance(101 + Q::MB_SHED_WAIT());
    is(scalar @HTTP, 2, '...and is then re-sent');
    for (2 .. Q::MB_SHED_RETRIES()) { $HTTP[-1]->refuse(%SHED); advance($now + 5) }
    $HTTP[-1]->refuse(%SHED);
    is(scalar @HTTP, 1 + Q::MB_SHED_RETRIES(), 'a shed is re-sent MB_SHED_RETRIES times');
    is(scalar @err, 1, 'a shed that exhausts its retries fails the request, once');
    is(Q::_mbWait(), 0, '...but does NOT start the back-off (their weather, not our limit)');
    is($Q::mbDelay, 0, '...nor move the curve');

    # NO CEILING, NO TRUE FLOOR (removed 1.0.52; Simon 2026-11-24: "it was added from a
    # review ... and should not have been"; the Discography session removed the same).
    # A shed waits the number it names, else MB_SHED_WAIT, whatever that is: every shed
    # measured names 0. Do not re-add a ceiling, a floor, a date rule or a back-off
    # that honours the named wait from a review without a case. Pinned as it stands.
    my $shedRA = sub { (code => 503, headers => { %{ $SHED{headers} }, 'Retry-After' => $_[0] }) };
    my %noRA = %{ $SHED{headers} }; delete $noRA{'Retry-After'};
    for my $case (
        [ 'a shed naming 8 s',    [ $shedRA->(8) ],     8 ],
        [ 'a shed naming 0.25 s', [ $shedRA->('0.25') ], 0.25 ],
        [ 'a shed naming 300 s',  [ $shedRA->(300) ],   300 ],
        [ 'a shed naming a date', [ $shedRA->('Wed, 25 Nov 2026 10:00:00 GMT') ], Q::MB_SHED_WAIT() ],
        [ 'a shed naming no wait', [ code => 503, headers => \%noRA ], Q::MB_SHED_WAIT() ],
    ) {
        my ($name, $r, $wait) = @$case;
        reset_all(); @err = ();
        Q::_mbGet("${PUB}s", sub {}, sub { push @err, 's' });
        advance(101);                              # a slow refusal: the slot (101.1) is near
        $HTTP[0]->refuse(@$r);
        advance(101 + $wait - 0.05);
        is(scalar @HTTP, 1, "$name is waited, not sooner");
        advance(101 + $wait);
        ok(@HTTP == 2 && !@err && Q::_mbWait() == 0, '...then re-sent, the caller untold, no back-off');
    }

    # (e) Everything else is exactly as before: fails at once and backs off.
    for my $case (
        [ 'a global refusal asking for more than MB_GLOBAL_WAIT_MAX', $GLOBAL->(Q::MB_GLOBAL_WAIT_MAX() + 1) ],
        [ 'a global refusal naming no wait',      $GLOBAL->(undef) ],
        [ 'a global refusal naming a date',       $GLOBAL->('Wed, 25 Nov 2026 10:00:00 GMT') ],
        [ 'a refusal naming an address',          code => 503, headers => { 'X-RateLimit-Who' => '203.0.113.9', 'Retry-After' => 1 } ],
        [ 'a plain 503',                          code => 503 ],
        [ 'a 429 from the global limiter',        code => 429, error => '429 Too Many Requests',
                                                  headers => { 'X-RateLimit-Who' => 'global', 'Retry-After' => 1 } ],
    ) {
        my ($name, %r) = @$case;
        reset_all(); @err = ();
        Q::_mbGet("${PUB}x", sub {}, sub { push @err, 'x' });
        $HTTP[0]->refuse(%r);
        ok(@err == 1 && Q::_mbWait() > 0, "$name fails the request and backs off, as before");
        advance(140);
        is(scalar @HTTP, 1, '...and is not re-sent');
    }
    # A global wait of exactly MB_GLOBAL_WAIT_MAX is still retried (the ceiling is inclusive).
    reset_all(); @err = ();
    Q::_mbGet("${PUB}x", sub {}, sub { push @err, 'x' });
    $HTTP[0]->refuse($GLOBAL->(Q::MB_GLOBAL_WAIT_MAX()));
    advance(100 + Q::MB_GLOBAL_WAIT_MAX() - 0.05);
    is(scalar @HTTP, 1, 'a global wait of exactly MB_GLOBAL_WAIT_MAX is waited in full');
    advance(100 + Q::MB_GLOBAL_WAIT_MAX());
    ok(@HTTP == 2 && !@err, '...then retried, the caller untold');

    # (e2) THE BACK-OFF IS THE CURVE, whatever wait the refusal names (the named wait
    # was removed 1.0.52 with the shed rules above), and the log says what refused.
    for my $case (
        [ 'a plain 503',                 [ code => 503 ], qr/rate limit/ ],
        [ 'an address naming 1 s',       [ code => 503, headers => { 'X-RateLimit-Who' => '203.0.113.9', 'Retry-After' => 1 } ],
          qr/rate limit \(Retry-After: 1\)/ ],
        [ 'a global refusal naming 8 s', [ $GLOBAL->(8) ], qr/global limit \(Retry-After: 8\)/ ],
        [ 'a global refusal naming a date', [ $GLOBAL->('Wed, 25 Nov 2026 10:00:00 GMT') ],
          qr/global limit \(Retry-After: Wed, 25 Nov 2026 10:00:00 GMT\)/ ],
    ) {
        my ($name, $r, $line) = @$case;
        reset_all();
        Q::_mbGet("${PUB}x", sub {}, sub {});
        $HTTP[0]->refuse(@$r);
        my $w = Q::_mbWait();
        ok(abs($w - Q::MB_BACKOFF_START()) < 0.01, "$name backs off the curve's 5 s (got $w)");
        my ($l) = grep { /backing off/ } @main::LOG;
        ok(defined $l && $l =~ $line && $l =~ /backing off 5s/, "... and says so: " . ($l // '(no line)'));
    }
    # The curve still moves as before: the second refusal holds 10 s.
    reset_all();
    Q::_mbGet("${PUB}x", sub {}, sub {});
    $HTTP[0]->refuse(code => 503);
    advance(200);
    Q::_mbGet("${PUB}y", sub {}, sub {});
    advance(300);
    $HTTP[-1]->refuse(code => 503);
    ok(abs(Q::_mbWait() - 10) < 0.01, 'the curve moves as before: a second refusal holds 10 s');
    # A retried shed's line names what it said and the wait.
    reset_all();
    Q::_mbGet("${PUB}x", sub {}, sub {});
    $HTTP[0]->refuse(%SHED);
    my ($rl) = grep { /retry 1\// } @main::LOG;
    ok(defined $rl && $rl =~ /shed \(Retry-After: 0\)/ && $rl =~ /in 0\.5s/, 'a retried shed logs what it said and its wait: ' . ($rl // '(no line)'));
    reset_all();
    Q::_mbGet("${PUB}x", sub {}, sub {});
    $HTTP[0]->refuse($shedRA->(8));
    ($rl) = grep { /retry 1\// } @main::LOG;
    ok(defined $rl && $rl =~ /shed \(Retry-After: 8\)/ && $rl =~ /in 8s/, '... whatever it names: ' . ($rl // '(no line)'));
    reset_all();
    Q::_mbGet("${PUB}x", sub {}, sub {});
    $HTTP[0]->refuse($GLOBAL->(0));
    ($rl) = grep { /retry 1\// } @main::LOG;
    ok(defined $rl && $rl =~ /global limit \(Retry-After: 0\)/ && $rl =~ /at the next slot/, 'a global "now" logs the next slot: ' . ($rl // '(no line)'));

    # (e3) A CALLER'S DEADLINE (1.0.53): the connection check answers at 12 s, so a retry
    # that could only be sent after it answers no one. The request fails then, and the
    # queue does not back off over a caller that stopped waiting.
    reset_all(); @err = ();
    Q::_mbGet("${PUB}d", sub {}, sub { push @err, 'd' }, deadline => 101.0);
    advance(100.25);
    $HTTP[0]->refuse($GLOBAL->(1));                # the retry would go at 101.25
    is(scalar @err, 1, "a retry past the caller's deadline is not made: the request fails at once");
    is(Q::_mbWait(), 0, '...and nothing backs off');
    is($Q::mbDelay, 0, '...nor moves the curve');
    advance(140);
    is(scalar @HTTP, 1, '...and is never re-sent');
    reset_all(); @err = ();
    Q::_mbGet("${PUB}d", sub {}, sub { push @err, 'd' }, deadline => 102.0);
    advance(100.25);
    $HTTP[0]->refuse($GLOBAL->(1));
    is(scalar @err, 0, 'a retry that fits the deadline is made, the caller untold');
    advance(101.25);
    is(scalar @HTTP, 2, '...at its time');
    reset_all(); @err = ();
    Q::_mbGet("${PUB}d", sub {}, sub { push @err, 'd' }, deadline => 101.0);
    advance(100.25);
    $HTTP[0]->refuse(%SHED);                        # due at 100.75 but the queue's slot is 101.1
    is(scalar @err, 1, "a shed is held to the deadline too (the queue's own slot counts)");
    is(Q::_mbWait(), 0, '...without a back-off');
    reset_all(); @err = ();
    Q::_mbGet("${PUB}d", sub {}, sub { push @err, 'd' }, deadline => 101.0);
    advance(100.25);
    $HTTP[0]->refuse(code => 503);
    is(scalar @err, 1, 'a real refusal fails whatever the deadline');
    ok(Q::_mbWait() > 0, '...and still backs off (it is not the deadline that refused)');

    # (e4) THE CALLER STOPPED WAITING (1.0.55): a job past `expires` is never sent. Queued
    # behind a slow request, it used to go out after the report that asked had closed,
    # ahead of the warm's own lookups.
    reset_all(); @err = (); my @ok2;
    Q::_mbGet("${PUB}slow", sub {}, sub {});
    Q::_mbGet("${PUB}late", sub { push @ok2, 'ok' }, sub { push @err, 'e' }, front => 1, expires => 102.0);
    Q::_mbGet("${PUB}warm", sub { push @ok2, 'warm' });
    advance(105);
    $HTTP[0]->answer;                                   # the slow one answers at 105, past it
    is(scalar(grep { $_->{url} =~ /late/ } @HTTP), 0, 'an unsent job past its expiry is never sent');
    ok(scalar(grep { $_->{url} =~ /warm/ } @HTTP), '...and what waited behind it goes out');
    is(scalar @err, 0, '...and its caller, gone, is not called');
    # Just inside its expiry it is sent as ever.
    reset_all(); @err = ();
    Q::_mbGet("${PUB}slow", sub {}, sub {});
    Q::_mbGet("${PUB}late", sub {}, sub {}, front => 1, expires => 103.0);
    advance(103.0);
    $HTTP[0]->answer;
    ok(scalar(grep { $_->{url} =~ /late/ } @HTTP), 'a job still inside its expiry is sent');
    # A RETRY past its expiry (the queue held it back) is not re-sent: it is answered with
    # the refusal it got, so a caller that still waits is not left hanging.
    reset_all(); @err = ();
    Q::_mbGet("${PUB}r", sub {}, sub { push @err, 'e' }, front => 1, expires => 103.0);
    advance(100.25);
    $HTTP[0]->refuse($GLOBAL->(1));                      # queued again, due about 101.25
    $Q::mbNextAt = 104;                                  # something pushed the queue out
    advance(110);
    is(scalar @HTTP, 1, 'a retry past its expiry is not re-sent');
    is(scalar @err, 1, '...and the caller is answered, once');
    # No expiry: nothing about a job changes.
    reset_all();
    Q::_mbGet("${PUB}slow", sub {}, sub {});
    Q::_mbGet("${PUB}late", sub {}, sub {});
    advance(200);
    $HTTP[0]->answer;
    ok(scalar(grep { $_->{url} =~ /late/ } @HTTP), 'a job with no expiry waits however long');

    # The connection check's back-off text reads the BACK-OFF, not the queue's wait.
    ok(scalar($SRC =~ /^sub mbBackoffWait \{ _mbWait\(\) \}/m), 'API::mbBackoffWait is the back-off alone (mbQueueWait also counts a retry wait)');

    # (f) The watchdog already answered the caller: a late refusal starts nothing.
    reset_all(); @err = ();
    Q::_mbGet("${PUB}w", sub {}, sub { push @err, 'w' });
    advance(100 + 15 + Q::MB_WATCHDOG_PAD() + 0.1);
    is(scalar @err, 1, '(the watchdog answered the caller)');
    $HTTP[0]->refuse($GLOBAL->(1));
    advance(160);
    is(scalar @HTTP, 1, 'a refusal landing after the watchdog answered is not retried');
    is(scalar @err, 1, '...and the caller is not told twice');
    # Nothing pumps after a settled job, so a job wrongly put back would sit unseen
    # until the NEXT request woke the queue: send one and see what goes.
    Q::_mbGet("${PUB}next", sub {});
    advance(200);
    is(scalar @HTTP, 2, '...a later request then goes out alone');
    ok(scalar(($HTTP[1]{url} // '') =~ m{/next$}), '...it is the later request, not the answered one left in the queue');

    # (g) A mirror is not the public queue's to retry.
    reset_all(); @err = ();
    Q::_mbGet('http://plex:5000/ws/2/artist/x', sub {}, sub { push @err, 'm' });
    $HTTP[0]->refuse($GLOBAL->(1));
    advance(110);
    ok(@HTTP == 1 && @err == 1, 'a mirror\'s refusal goes straight to its caller, not re-sent');

    # (h) The connection check's probe: retried ahead of the queue, so the report
    # reads the answer, not "HTTP 503" on a healthy install.
    reset_all();
    my @got;
    Q::_mbGet("${PUB}f", sub { push @got, 'f' }, sub { push @got, 'f-err' }, front => 1);
    Q::_mbGet("${PUB}b", sub { push @got, 'b' });
    advance(100.25);
    $HTTP[0]->refuse($GLOBAL->(1));
    advance(101.25);
    ok(scalar(($HTTP[1]{url} // '') =~ m{/f$}), 'a refused connection-check probe is retried ahead of the queue');
    $HTTP[1]->answer('{}');
    is(join(',', @got), 'f', '...and reads as an answer');
}

# ===========================================================================
section '5. COMMUNITY API: ONE REQUEST IN FLIGHT, 429 RETRIES AT THE FRONT';
{
    reset_all();
    my (@found, @miss);
    Q::_hostedGet('artist/a/mbid', sub { push @found, 'a' }, sub { push @miss, 'a' });
    Q::_hostedGet('artist/b/mbid', sub { push @found, 'b' }, sub { push @miss, 'b' });
    is(scalar @HTTP, 1, 'two callers send ONE request');
    is($HTTP[0]{headers}{'X-LMS-Plugin-ID'}, 'Plugins::ListenBrainzFreshReleases::Plugin',
       'the mandatory plugin-id header is sent');
    $HTTP[0]->answer('{"mbid":"x"}');
    is($found[0], 'a', 'the first is answered');
    is(scalar @HTTP, 2, 'and the next goes immediately — no gap, only one at a time');

    # A 429 on b: b goes back to the FRONT, c waits behind it, both wait out the deadline.
    Q::_hostedGet('artist/c/mbid', sub { push @found, 'c' }, sub { push @miss, 'c' });
    $HTTP[1]->fail(code => 429, error => '429 Too Many Requests');
    ok(Q::_hostedWait() > 0, 'a 429 sets the shared deadline');
    is(scalar @HTTP, 2, 'nothing is sent during it');
    advance(105.5);
    is(scalar @HTTP, 3, 'after the deadline one request goes');
    ok(scalar($HTTP[2]{url} =~ m{/b/}), '...and it is the RETRY, not the job queued behind it');
    is(scalar @miss, 0, 'a retried 429 is not reported as a miss');

    # The retry budget: b keeps getting 429 until HOSTED_RETRY_MAX is spent.
    my $t = 105.5;
    for (1 .. Q::HOSTED_RETRY_MAX()) {
        $HTTP[-1]->fail(code => 429, error => '429');
        $t += 31; advance($t);
    }
    ok(scalar(grep { $_ eq 'b' } @miss) == 1, 'past HOSTED_RETRY_MAX the retry becomes ONE miss');
    ok(scalar($HTTP[-1]{url} =~ m{/c/}), '...and the queue moves on to the next job');
}

# ===========================================================================
section '6. COMMUNITY API: A LOST CALLBACK AND A PERMANENT DEADLINE ARE NOT HANGS';
{
    reset_all();
    my @miss;
    Q::_hostedGet('artist/lost/mbid', sub {}, sub { push @miss, 'lost' });
    Q::_hostedGet('artist/next/mbid', sub {}, sub { push @miss, 'next' });
    advance(100 + 4 + Q::HOSTED_WATCHDOG_PAD() + 0.1);
    is($miss[0], 'lost', 'a callback that never arrives is reported as a miss');
    is(scalar @HTTP, 2, '...and frees the slot for the next job');

    reset_all();
    my @m2;
    # Someone else's deadline, pushed OUT again at every wake — a deadline only ever
    # moves outward in the real code (_hostedNoteLimit), so never set it far out and
    # then pull it in: the queue's timer is armed for the deadline it saw.
    $Q::hostedBusyUntil = int($now) + 5;
    Q::_hostedGet('artist/stuck/mbid', sub {}, sub { push @m2, 'stuck' });
    my $wakes = 0;
    while (!@m2 && $wakes++ < 50) {
        # Still held at every wake: pushed PAST the next wake-up (a deadline that
        # ends exactly when the queue wakes is a deadline that has ended).
        $Q::hostedBusyUntil = int($now) + 10;
        advance($now + 6);
    }
    is(scalar @m2, 1, 'a deadline that never clears ends in ONE miss, not a hang');
    ok($wakes <= Q::HOSTED_WAIT_MAX() + 2, "...within the wait budget ($wakes wakes)");
    is(scalar @HTTP, 0, 'and nothing was sent into the held deadline');
}

# ===========================================================================
section '7. TRACKLISTS: LISTENBRAINZ FIRST, MUSICBRAINZ ONLY WHEN IT HAS NONE';
{
    my $RG = 'f02f15c0-3dcd-4463-bcdf-c87838fd27d4';
    # Shape captured live 2026-09-14 (Sinister Grift, trimmed to two tracks).
    my $LB = '{"' . $RG . '":{"recording":{"release_mbid":"b15b950c","mediums":[{"format":"CD","position":1,"tracks":['
           . '{"name":"Praise","position":1,"length":211120},{"name":"Anywhere but Here","position":2,"length":200000}]}]},'
           . '"release_group":{"name":"Sinister Grift"}}}';

    # (a) ListenBrainz has it.
    reset_all();
    my @got;
    Q->getTracklist($RG, 'rel-1', sub { push @got, $_[0] }, sub { push @got, 'ERR' });
    is(scalar @HTTP, 1, 'one ListenBrainz request');
    ok(scalar($HTTP[0]{url} =~ m{^https://api\.listenbrainz\.org/1/metadata/release_group/\?inc=recording&release_group_mbids=\Q$RG\E$}),
       '...to the release-group metadata route with inc=recording');
    $HTTP[0]->answer($LB);
    my $p = $got[0];
    is(scalar @Q::MBCALLS, 0, 'MusicBrainz is NOT asked when ListenBrainz has a tracklist');
    is($p->{media}[0]{format}, 'CD', 'mediums -> media, format kept');
    is($p->{media}[0]{tracks}[1]{title}, 'Anywhere but Here', 'name -> title');
    is($p->{media}[0]{tracks}[0]{length}, 211120, 'length in ms, as the detail page expects');
    my ($k) = grep { /^lbf:lbtracks:/ } keys %{ $Q::cache->{v} };
    is($Q::cache->{ttl}{$k}, 30 * 86400, 'a found tracklist is cached for the long TTL');

    @got = ();
    Q->getTracklist($RG, 'rel-1', sub { push @got, $_[0] });
    is(scalar @HTTP, 1, 'the second open makes no request');
    ok(Q->peekTracklist($RG, 'rel-1'), 'and peekTracklist reports it answered');

    # (b) ListenBrainz has none -> the exact release from MusicBrainz.
    reset_all();
    @got = ();
    Q->getTracklist($RG, 'rel-2', sub { push @got, $_[0] });
    $HTTP[0]->answer('{}');
    is_deeply_ok(\@Q::MBCALLS, ['rel-2'], 'ListenBrainz "none" falls back to MusicBrainz for the exact release');
    is($got[0]{media}[0]{tracks}[0]{title}, 'from MB', '...and answers with it');
    ($k) = grep { /^lbf:lbtracks:/ } keys %{ $Q::cache->{v} };
    is($Q::cache->{ttl}{$k}, 86400, 'ListenBrainz "none" is cached short');
    @got = (); @Q::MBCALLS = ();
    Q->getTracklist($RG, 'rel-2', sub { push @got, $_[0] });
    is(scalar @HTTP, 1, 'a later open does not ask ListenBrainz again');

    # (c) the ListenBrainz request fails -> MusicBrainz, and "none" is NOT cached.
    reset_all();
    Q->getTracklist($RG, 'rel-3', sub {});
    $HTTP[0]->fail(code => 500, error => '500 Internal Server Error');
    is_deeply_ok(\@Q::MBCALLS, ['rel-3'], 'a failed ListenBrainz request falls back to MusicBrainz');
    ok(!scalar(grep { /^lbf:lbtracks:/ } keys %{ $Q::cache->{v} }), '...and caches nothing for ListenBrainz');

    # (d) no release id (a Trending or MuSpy row) and ListenBrainz has none.
    reset_all();
    @got = ();
    Q->getTracklist($RG, '', sub { push @got, $_[0] });
    $HTTP[0]->answer('{}');
    is(scalar @Q::MBCALLS, 0, 'with no release id there is nothing to ask MusicBrainz');
    ok(ref $got[0] eq 'HASH' && !@{ $got[0]{media} }, '...so the answer is an empty tracklist');
    ok(Q->peekTracklist($RG, ''), 'and that answer counts as answered');

    # (e) no group id -> MusicBrainz directly.
    reset_all();
    Q->getTracklist('', 'rel-4', sub {});
    is(scalar @HTTP, 0, 'no release group: ListenBrainz is not asked');
    is_deeply_ok(\@Q::MBCALLS, ['rel-4'], '...MusicBrainz is');

    # (f) an exact MusicBrainz answer already stored is served first.
    reset_all();
    $Q::cache->set('lbf:mb:rel-5', { media => [ { tracks => [ { title => 'stored' } ] } ] }, 1);
    @got = ();
    Q->getTracklist($RG, 'rel-5', sub { push @got, $_[0] });
    is(scalar @HTTP, 0, 'a stored exact MusicBrainz tracklist costs no request');
    is($got[0]{media}[0]{tracks}[0]{title}, 'stored', '...and is what is served');

    # (g) two callers for one album share one request; a 429 is retried, not MB.
    reset_all();
    my $n = 0;
    Q->getTracklist($RG, 'rel-6', sub { $n++ });
    Q->getTracklist($RG, 'rel-6', sub { $n++ });
    is(scalar @HTTP, 1, 'a detail open and the prewarm for the same album share ONE request');
    $HTTP[0]->fail(code => 429, error => '429 Too Many Requests');
    is(scalar @Q::MBCALLS, 0, 'a ListenBrainz 429 does not fall back to MusicBrainz');
    advance(110);
    is(scalar @HTTP, 2, '...it is retried after the backoff');
    $HTTP[1]->answer($LB);
    is($n, 2, 'and both callers are answered');
}

sub is_deeply_ok { my ($g, $w, $m) = @_; is(join(',', @$g), join(',', @$w), $m) }

printf "\n%s\n%d passed, %d failed.\n", '=' x 74, $pass, $fail;
exit($fail ? 1 : 0);
