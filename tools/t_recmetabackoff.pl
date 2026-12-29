#!/usr/bin/env perl
#
# t_recmetabackoff.pl — the Weekly Tracks recording lookup follows ListenBrainz's
# back-off, and every other caller of getRecordingMetadata is unchanged.
#
#   perl tools/t_recmetabackoff.pl
#
# THE GAP, seen live 2026-10-14 (ledger `getRecordingMetadata HAS NO 429 BACK-OFF`):
# the catch-up warm's Weekly Tracks map sent 5 chunks of 50 recording mbids into a
# window the follower fan-out had just spent, and logged
#
#   Recording metadata chunk failed: 429 TOO MANY REQUESTS   x5, inside 0.6 s
#
# Every refused chunk was lost, so those recordings ranked by track instead of album.
#
# THE SCOPE (Simon, 2026-10-15). A first fix put the SHARED function on the shared
# deadline, which made the playlists, the follow list and DSTM wait too: reverted.
# This one is the caller's: "fix the caller so it follows the back off correctly. We
# cannot change other behaviour ... Check this doesnt hit other callers or carriers".
#   - `wait_until` is opt-in. Only _resolveTrending's map and $fillMeta pass it; with
#     no window the function runs exactly the statements it always ran (§1, §2, §12).
#   - It READS the shared deadline and never WRITES it, so the genre fill, the stats
#     fan-outs and the album tracklist never wait on a refusal only this lookup met (§5).
#   - Every wait ends by the follower fan-out's own FANOUT_DEADLINE, so the longest the
#     build can run is unchanged: the building flag, the resolve and the warm chain
#     see nothing new (§6, §11).
#
# THE CALLBACK SHAPE (code review 2026-10-15). LMS calls an error callback with
# ($self, $error, HTTP::Response), and a 429's X-RateLimit-Reset-In is only on the
# third. 1.0.35 read it off $self, so the lookup always waited the 2 s floor; this
# suite's stub had the same mistake and passed. The stub now calls back as LMS does.
# The SHARED deadline (_lbNoteLimit) stays the floor by decision, Simon 2026-10-15
# "Weekly Tracks only": §13 pins every shared caller at 2 s then 4 s.
#
# A STATED RESET IS NOT GROWN (code review 2026-10-16). 1.0.36 multiplied it by the
# attempt, so a second 429 stating 4 s waited 8 s and a chunk with room for the real
# wait was dropped. Only the floor grows now: §6(e), §7 and §10.
#
# BEHAVIOURAL. The real API.pm runs against stub LMS modules, a suspending HTTP stub,
# recorded timers and a FAKE CLOCK (both Time::HiRes::time and CORE time). §11 lifts
# the real _resolveTrending, _fanFollowers and _activeFollowers out of Browse.pm and
# drives a whole Weekly Tracks build through the real getRecordingMetadata. Source is
# read only in §12, for "which other call sites pass a window".
#
# ANTI-TEST: point LBF_API / LBF_BROWSE at a mutated copy; each mutant must turn its
# own section red. Results are in the ledger entry.
#
# Exit 0 = the Weekly Tracks lookup backs off inside its window and nothing else
# changed. Exit 1 = it does not, or something else did.

use strict;
use warnings;

# THE CLOCK, part 1. Browse.pm's `time() + FANOUT_DEADLINE` and API.pm's `_factFresh`
# use CORE time; it must be faked BEFORE anything is compiled, or those reads keep the
# real clock while the timers run on the fake one.
our $NOW;
BEGIN { $NOW = 1_000_000; *CORE::GLOBAL::time = sub () { $main::NOW }; }

use File::Basename qw(dirname);
use File::Spec;
use File::Temp qw(tempdir);

my $ROOT   = File::Spec->rel2abs(File::Spec->catdir(dirname(__FILE__), File::Spec->updir));
my $API    = $ENV{LBF_API}    || "$ROOT/ListenBrainzFreshReleases/API.pm";
my $BROWSE = $ENV{LBF_BROWSE} || "$ROOT/ListenBrainzFreshReleases/Browse.pm";
my $DSTM   = "$ROOT/ListenBrainzFreshReleases/DSTM.pm";

my ($pass, $fail) = (0, 0);
sub ok {
    my ($cond, $msg) = @_;
    die "t_recmetabackoff: assertion called with no message — a bare m// or grep\n"
      . "has shifted the arguments. Wrap the condition in scalar().\n"
        unless defined $msg && length $msg;
    if ($cond) { $pass++; printf "  ok   %s\n", $msg }
    else       { $fail++; printf "  FAIL %s\n", $msg }
    return $cond ? 1 : 0;
}
sub is {
    my ($got, $want, $msg) = @_;
    $got  = defined $got  ? $got  : '(undef)';
    $want = defined $want ? $want : '(undef)';
    if ($got eq $want) { $pass++; printf "  ok   %s\n", $msg }
    else { $fail++; printf "  FAIL %s  ->  '%s'  (wanted '%s')\n", $msg, $got, $want }
}
sub section { printf "\n%s\n%s\n", $_[0], '-' x 74 }

# A die inside a section is a FAIL, never an abort: a suite that exits 255 part way
# through prints a SHORTER LIST, which reads like a pass (0.9.207, 1.0.31).
sub run_section {
    my ($name, $code) = @_;
    section($name);
    my $ok = eval { $code->(); 1 };
    unless ($ok) { $fail++; printf "  FAIL section died: %s", ($@ || "unknown\n") }
}

sub slurp {
    my ($f) = @_;
    open my $fh, '<:encoding(UTF-8)', $f or die "$f: $!";
    local $/; my $s = <$fh>; close $fh; return $s;
}
# Brace-matched verbatim extraction of a named sub (the t_spotifybackoff.pl helper).
sub grab {
    my ($src, $name) = @_;
    $src =~ /^sub \Q$name\E\b\s*\{/mg or die "no sub $name\n";
    my $start = $-[0];
    my $depth = 1;
    my $end   = length($src);
    while ($src =~ /([{}])/g) {
        $1 eq '{' ? $depth++ : $depth--;
        next if $depth;
        $end = pos($src);
        last;
    }
    pos($src) = undef;
    return substr($src, $start, $end - $start) . "\n";
}
# A constant's REAL value, lifted from the source: a hand-copied number drifts.
sub constant_of {
    my ($src, $name) = @_;
    my ($v) = $src =~ /use constant \Q$name\E\s*=>\s*([^;]+);/;
    die "no constant $name\n" unless defined $v;
    $v =~ s{#.*$}{};
    my $r = eval $v;
    die "constant $name: $@" if $@;
    return $r;
}

# ---------------------------------------------------------------------------
# A minimal LMS.
# ---------------------------------------------------------------------------
our %PREFS;
our @REQUESTS;   # { url, obj, answered, at }
our @TIMERS;     # { id, when, cb, obj, args } — pending
our @ARMED;      # every timer ever armed (never removed), to find a watchdog
our %REC_HAVE;   # what DB::recGet answers (lowercased mbid => row)
our @REC_PUTS;   # mbids DB::recPut was asked to write

my $stub = tempdir(CLEANUP => 1);
sub stubfile {
    my ($path, $body) = @_;
    my $full = "$stub/$path";
    system('mkdir', '-p', dirname($full)) == 0 or die "mkdir: $?";
    open my $fh, '>', $full or die "$full: $!";
    print $fh $body; close $fh;
}

stubfile('Slim/Utils/Log.pm', <<'EOF');
package Slim::Utils::Log;
use Exporter 'import'; our @EXPORT = qw(logger);
package Slim::Utils::Log::Obj;
our @WARN;
sub warn { push @WARN, $_[1]; 1 }
sub AUTOLOAD { my $n = our $AUTOLOAD; return if $n =~ /DESTROY/; return 1 }
package Slim::Utils::Log;
sub logger { bless {}, 'Slim::Utils::Log::Obj' }
sub addLogCategory { 1 }
1;
EOF

stubfile('Slim/Utils/Prefs.pm', <<'EOF');
package Slim::Utils::Prefs;
use Exporter 'import'; our @EXPORT = qw(preferences);
package Slim::Utils::Prefs::Obj;
sub get { my (undef, $k) = @_; return $main::PREFS{$k} }
sub set { my (undef, $k, $v) = @_; $main::PREFS{$k} = $v; 1 }
sub init { 1 } sub setChange { 1 } sub migrate { 1 }
package Slim::Utils::Prefs;
sub preferences { bless {}, 'Slim::Utils::Prefs::Obj' }
1;
EOF

stubfile('Slim/Utils/Cache.pm', <<'EOF');
package Slim::Utils::Cache;
package Slim::Utils::Cache::Obj;
sub get { undef } sub set { 1 } sub remove { 1 }
package Slim::Utils::Cache;
sub new { bless {}, 'Slim::Utils::Cache::Obj' }
1;
EOF

# Suspends every request; the test answers each one — 200 with a body, 429 with a
# Reset-In header, or a plain failure — THE WAY LMS 9.1 CALLS BACK, which this stub
# got wrong until the 2026-10-15 review: SimpleAsyncHTTP::onError sets ->error and
# calls ecb->($self, $error, $http->response). ->code and ->headers are set only in
# onBody, on a success, so on a 429 they are EMPTY on $self and the status and the
# X-RateLimit-Reset-In header ride on the HTTP::Response, the THIRD argument. The old
# stub put them on $self, a shape LMS never produces, and §3/§7 passed against a lookup
# that always waited the 2 s floor live.
stubfile('Slim/Networking/SimpleAsyncHTTP.pm', <<'EOF');
package Slim::Networking::SimpleAsyncHTTP;
sub new { my ($c, $ok, $err, $opt) = @_; bless { ok => $ok, err => $err }, $c }
sub content { $_[0]{_body} }
sub code    { $_[0]{_code} }
sub error   { $_[0]{_error} }
sub headers { $_[0]{_headers} }   # undef until a success, as in LMS
sub get {
    my ($self, $url, @h) = @_;
    push @main::REQUESTS, { url => $url, obj => $self, answered => 0, at => $main::NOW };
    return 1;
}
sub post { my $s = shift; $s->get(@_) }
1;
EOF

# Timers RECORD rather than fire; the test fires them on LMS's calling convention
# ($cb->($obj, @args)).
stubfile('Slim/Utils/Timers.pm', <<'EOF');
package Slim::Utils::Timers;
my $next = 0;
sub setTimer {
    my ($obj, $when, $cb, @args) = @_;
    my $id = ++$next;
    my $t = { id => $id, when => $when, cb => $cb, obj => $obj, args => \@args };
    push @main::TIMERS, $t;
    push @main::ARMED, { %$t };
    return $id;
}
sub killSpecific {
    my ($id) = @_;
    return 0 unless defined $id;
    @main::TIMERS = grep { $_->{id} ne $id } @main::TIMERS;
    return 1;
}
sub killTimers { 1 }
1;
EOF

for my $m (qw(Slim/Utils/Strings Slim/Utils/Misc
              Slim/Utils/OSDetect Slim/Utils/PluginManager Slim/Web/ImageProxy
              Slim/Control/Request Slim/Schema Slim/Music/Import)) {
    (my $pkg = $m) =~ s{/}{::}g;
    stubfile("$m.pm", <<"EOF");
package $pkg;
use Exporter 'import'; our \@EXPORT = qw(string cstring);
sub string { '' } sub cstring { '' }
sub AUTOLOAD { my \$n = our \$AUTOLOAD; return if \$n =~ /DESTROY/; return 1 }
1;
EOF
}

stubfile('JSON/XS/VersionOneAndTwo.pm', <<'EOF');
package JSON::XS::VersionOneAndTwo;
use JSON::PP ();
use Exporter 'import'; our @EXPORT = qw(to_json from_json encode_json decode_json);
my $J = JSON::PP->new->utf8->canonical;
sub from_json { $J->decode($_[0]) }
sub decode_json { $J->decode($_[0]) }
sub to_json { $J->encode($_[0]) }
sub encode_json { $J->encode($_[0]) }
1;
EOF

system('mkdir', '-p', "$stub/Plugins/ListenBrainzFreshReleases") == 0 or die;
system('cp', $API, "$stub/Plugins/ListenBrainzFreshReleases/API.pm") == 0 or die;
system('cp', "$ROOT/ListenBrainzFreshReleases/DB.pm",
             "$stub/Plugins/ListenBrainzFreshReleases/DB.pm") == 0 or die;
# getTracklist (§13) coalesces through the real SingleFlight.
system('cp', "$ROOT/ListenBrainzFreshReleases/SingleFlight.pm",
             "$stub/Plugins/ListenBrainzFreshReleases/SingleFlight.pm") == 0 or die;
unshift @INC, $stub;

require Plugins::ListenBrainzFreshReleases::DB;
{
    package T::Store;
    sub get { undef } sub set { 1 } sub remove { 1 }
}
{
    no warnings 'redefine', 'once';
    *Plugins::ListenBrainzFreshReleases::DB::store  = sub { bless {}, 'T::Store' };
    *Plugins::ListenBrainzFreshReleases::DB::recGet = sub {
        my ($keys) = @_;
        return { map { exists $main::REC_HAVE{$_} ? ($_ => $main::REC_HAVE{$_}) : () } @$keys };
    };
    *Plugins::ListenBrainzFreshReleases::DB::recPut = sub { push @main::REC_PUTS, $_[0]; 1 };
    *Plugins::ListenBrainzFreshReleases::DB::rgGet  = sub { {} };
    *Plugins::ListenBrainzFreshReleases::DB::rgPut  = sub { 1 };
}

require Plugins::ListenBrainzFreshReleases::API;
my $api = 'Plugins::ListenBrainzFreshReleases::API';

# THE CLOCK, part 2. API.pm calls Time::HiRes::time() fully qualified, so the glob is
# looked up at call time. Installed AFTER every require, so nothing loaded later can
# put the real one back (the SingleFlight trap in t_spotifybackoff.pl).
{
    no warnings 'redefine', 'once', 'prototype';
    *Time::HiRes::time = sub () { $main::NOW };
}

my $RETRY_MAX = $api->LB_RETRY_MAX;
my $CHUNK     = $api->METADATA_CHUNK;
my $lbWait    = \&Plugins::ListenBrainzFreshReleases::API::_lbWait;
my $lbNote    = \&Plugins::ListenBrainzFreshReleases::API::_lbNoteLimit;
my $lbResetIn = Plugins::ListenBrainzFreshReleases::API->can('_lbResetIn');

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
sub reset_world {
    @REQUESTS = (); @TIMERS = (); @ARMED = (); %REC_HAVE = (); @REC_PUTS = ();
    @Slim::Utils::Log::Obj::WARN = ();
    # The shared deadline is a file lexical in API.pm; the only way to clear it is to
    # let it lapse. LB_BACKOFF_CAP is 30 s, so two minutes is always enough.
    $NOW += 120;
}
sub mbids { my ($n, $p) = @_; $p //= 'm'; return [ map { sprintf('%s%03d', $p, $_) } 1 .. $n ] }
sub url_mbids {
    my ($url) = @_;
    my ($csv) = $url =~ /recording_mbids=([^&]+)/ or return ();
    return split /,/, $csv;
}
sub open_reqs { grep { !$_->{answered} } @REQUESTS }
sub sent      { scalar @REQUESTS }
sub sends_of  { my ($url) = @_; scalar grep { $_->{url} eq $url } @REQUESTS }
# The HTTP::Response a 429 arrives with (the error callback's third argument).
sub response_429 {
    my ($resetIn) = @_;
    require HTTP::Response;
    return HTTP::Response->new(429, 'TOO MANY REQUESTS',
        [ defined $resetIn ? ('X-RateLimit-Reset-In' => $resetIn) : () ]);
}
# A PRECONDITION, not a production input: "a shared deadline of N seconds is in
# force", set by handing _lbNoteLimit the response directly. Its real callers hand it
# the async object and so only ever set the floor, 2 s then 4 s (§13); the window logic
# these sections test does not care who set the deadline, or how long it is.
sub deadline_429 { return response_429(@_) }

sub answer_ok {
    my ($r) = @_;
    die "no such request to answer (it was never sent)\n" unless ref $r eq 'HASH' && $r->{obj};
    my %body = map { ($_ => {
        recording => { name => "T $_", first_release_date => '2026-01-02' },
        artist    => { name => "A $_" },
        release   => { release_group_mbid => "rg-$_", name => "Alb $_" },
    }) } url_mbids($r->{url});
    $r->{obj}{_body} = JSON::PP->new->utf8->canonical->encode(\%body);
    $r->{answered} = 1;
    $r->{obj}{ok}->($r->{obj});
}
sub answer_429 {
    my ($r, $resetIn) = @_;
    die "no such request to answer (it was never sent)\n" unless ref $r eq 'HASH' && $r->{obj};
    # Async::HTTP: a non-2xx is _http_error($response->status_line), so the error
    # string is the status line; $self->code and ->headers stay empty.
    my $res = response_429($resetIn);
    $r->{obj}{_error} = $res->status_line;
    $r->{answered} = 1;
    $r->{obj}{err}->($r->{obj}, $r->{obj}{_error}, $res);
}
sub answer_fail {
    my ($r, $err) = @_;
    die "no such request to answer (it was never sent)\n" unless ref $r eq 'HASH' && $r->{obj};
    $r->{obj}{_error} = $err;
    $r->{answered} = 1;
    # A timeout or a socket error: no headers were ever read, so no response.
    $r->{obj}{err}->($r->{obj}, $err, undef);
}

# Fire the EARLIEST timer, moving the clock to its due time first, as the LMS loop
# would. Returns how far the clock moved, or undef when none is armed. Never index
# @TIMERS unguarded: `$TIMERS[0]{when}` on an empty list AUTOVIVIFIES a timer with no
# callback (the 0.9.196 harness trap).
sub fire_next {
    @TIMERS = grep { ref $_->{cb} eq 'CODE' } @TIMERS;
    return undef unless @TIMERS;
    my ($t) = sort { $a->{when} <=> $b->{when} || $a->{id} <=> $b->{id} } @TIMERS;
    @TIMERS = grep { $_->{id} != $t->{id} } @TIMERS;
    my $moved = $t->{when} - $NOW;
    $NOW = $t->{when} if $t->{when} > $NOW;
    $t->{cb}->($t->{obj}, @{ $t->{args} });
    return $moved;
}
# Since the fourth code review (2026-10-23) every chunk in flight carries a WATCHDOG,
# owned by the API class; the wait_until wakeups are owned by nobody (undef). The window
# assertions below are about WAKEUPS, so they count those only; §14 counts the watchdogs.
sub wakeups   { grep { !defined $_->{obj} } @TIMERS }
sub watchdogs { grep {  defined $_->{obj} } @TIMERS }
sub next_due { return undef unless @TIMERS; my ($t) = sort { $a->{when} <=> $b->{when} } @TIMERS; $t->{when} - $NOW }
sub near { my ($got, $want) = @_; defined $got && defined $want && abs($got - $want) < 0.01 }

# ---------------------------------------------------------------------------
run_section '1. CONTROL — no window, a healthy pass: chunked, one at a time', sub {
    reset_world();
    my $ids = mbids(120);
    my ($done, $meta) = (0, undef);
    $api->getRecordingMetadata($ids, sub { $done++; $meta = shift });

    is(sent(), 1, 'one chunk in flight, not three');
    is(scalar(url_mbids(($REQUESTS[0] || {})->{url} // '')), $CHUNK, "the first chunk carries $CHUNK mbids");
    answer_ok($REQUESTS[0]);
    is(sent(), 2, 'the second chunk goes out when the first answers');
    answer_ok($REQUESTS[1]);
    is(sent(), 3, 'then the third');
    is($done, 0, 'onDone waits for the last chunk');
    answer_ok($REQUESTS[2]);
    is($done, 1, 'onDone fires exactly once');
    is(scalar(keys %{ $meta || {} }), 120, 'every mbid is in the answer');
    is(scalar(@REC_PUTS), 120, 'every answer is written to the store');
    is(scalar(@TIMERS), 0, 'no timer is left armed: every watchdog was killed by its answer');
};

# ---------------------------------------------------------------------------
run_section '2. NO WINDOW = THE OTHER CALLERS: exactly the behaviour they always had', sub {
    # (a) The playlists, the follow list and DSTM never looked at the deadline.
    reset_world();
    $lbNote->(deadline_429(9), 1);
    ok($lbWait->() > 8.99, 'precondition: another caller\'s deadline is in force');
    my $done = 0;
    $api->getRecordingMetadata(mbids(10), sub { $done++ });
    is(sent(), 1, 'with no window the chunk goes straight out INTO the deadline, as always');
    is(scalar(wakeups()), 0, 'and nothing waits');
    is(scalar(watchdogs()), 1, 'control: the chunk in flight has its watchdog, which wakeups() leaves out');
    answer_ok($REQUESTS[0]);
    is($done, 1, 'onDone fires once');

    # (b) A 429 is logged and skipped, the next chunk goes straight out.
    reset_world();
    my $meta;
    $done = 0;
    $api->getRecordingMetadata(mbids(120), sub { $done++; $meta = shift });
    my $refused = $REQUESTS[0]{url};
    answer_429($REQUESTS[0], 7);
    is(scalar(wakeups()), 0, 'a 429 arms no wakeup');
    is(sent(), 2, 'the next chunk goes straight out');
    ok(scalar(($REQUESTS[1] || {})->{url} ne $refused), 'and it is the NEXT chunk, not the refused one again');
    ok(scalar(grep { /Recording metadata chunk failed: 429/ } @Slim::Utils::Log::Obj::WARN),
       'the same warning as ever is logged');
    is($lbWait->(), 0, 'the 429 is NOT recorded in the shared deadline (it never was)');
    answer_ok($REQUESTS[1]); answer_ok($REQUESTS[2]);
    is($done, 1, 'onDone fires once');
    is(scalar(keys %{ $meta || {} }), 70, 'the refused chunk is missing, as it always was');
    is(sends_of($refused), 1, 'the refused chunk was sent once');
};

# ---------------------------------------------------------------------------
run_section '3. WINDOW: a refused chunk is waited out and sent again, not skipped', sub {
    reset_world();
    my ($done, $meta) = (0, undef);
    $api->getRecordingMetadata(mbids(120), sub { $done++; $meta = shift },
                               wait_until => $NOW + 30);
    answer_ok($REQUESTS[0]);
    my $refused = $REQUESTS[1]{url};
    answer_429($REQUESTS[1], 7);

    is(sent(), 2, 'the NEXT chunk is not sent into the wall the last one hit');
    is(scalar(wakeups()), 1, 'one wakeup is armed');
    ok(near(next_due(), 7), 'it honours X-RateLimit-Reset-In (7 s)');
    my $moved = fire_next();
    ok(near($moved, 7), 'the retry waits the stated reset');
    is(sent(), 3, 'one request goes out on the wakeup');
    is(($REQUESTS[2] || {})->{url}, $refused, 'and it is the REFUSED chunk, sent again');
    answer_ok($REQUESTS[2]);
    is(sent(), 4, 'the remaining chunk follows');
    answer_ok($REQUESTS[3]);
    is($done, 1, 'onDone fires exactly once');
    is(scalar(keys %{ $meta || {} }), 120, 'nothing is lost: all 120 mbids answered');
};

# ---------------------------------------------------------------------------
run_section '4. WINDOW: another caller\'s deadline holds the lookup back', sub {
    reset_world();
    $lbNote->(deadline_429(5), 1);
    my $done = 0;
    $api->getRecordingMetadata(mbids(10), sub { $done++ }, wait_until => $NOW + 30);
    is(sent(), 0, 'NO request goes out while the deadline stands');
    is(scalar(wakeups()), 1, 'a wakeup is armed instead');
    my $moved = fire_next();
    ok(near($moved, 5), 'it fires when the deadline lapses');
    is(sent(), 1, 'and only then does the chunk go out');
    answer_ok($REQUESTS[0]);
    is($done, 1, 'onDone fires once');
};

# ---------------------------------------------------------------------------
run_section '5. WINDOW: the lookup NEVER writes the shared deadline', sub {
    reset_world();
    $api->getRecordingMetadata(mbids(10), sub {}, wait_until => $NOW + 30);
    answer_429($REQUESTS[0], 6);
    is(scalar(wakeups()), 1, 'precondition: the lookup is backing off');
    is($lbWait->(), 0, 'but the shared deadline is untouched');

    # The callers that honour the deadline must not notice: drive the genre path.
    my $before = sent();
    $api->getReleaseGroupMetadata(['11111111-2222-3333-4444-555555555555'], sub {});
    is(sent(), $before + 1, 'getReleaseGroupMetadata sends at once: it does not wait on this refusal');
};

# ---------------------------------------------------------------------------
run_section '6. THE WINDOW BOUNDS EVERY WAIT; past it, behaviour is as without one', sub {
    # (a) A retry whose wait would end past the window is not taken.
    reset_world();
    my ($done, $meta) = (0, undef);
    $api->getRecordingMetadata(mbids(60), sub { $done++; $meta = shift }, wait_until => $NOW + 5);
    my $refused = $REQUESTS[0]{url};
    answer_429($REQUESTS[0], 7);
    is(scalar(wakeups()), 0, 'a 7 s wait against 5 s of window is not taken');
    is(sent(), 2, 'the next chunk goes straight out, as without a window');
    is(sends_of($refused), 1, 'and the refused chunk is not sent again');
    ok(scalar(grep { /Recording metadata chunk failed: 429/ } @Slim::Utils::Log::Obj::WARN),
       'it is logged as failed, as without a window');
    answer_ok($REQUESTS[1]);
    is($done, 1, 'onDone fires once');

    # (b) The first retry fits, the second (a longer stated reset) does not.
    reset_world();
    $done = 0;
    my $until = $NOW + 10;
    $api->getRecordingMetadata(mbids(10), sub { $done++ }, wait_until => $until);
    answer_429($REQUESTS[0], 4);
    is(scalar(wakeups()), 1, 'a 4 s wait inside a 10 s window is taken');
    fire_next();
    is(sent(), 2, 'the chunk is sent again');
    answer_429($REQUESTS[1], 7);            # attempt 2 states 7 s: 4 + 7 > 10
    is(scalar(wakeups()), 0, 'the 7 s second wait would end past the window: not taken');
    is($done, 1, 'onDone fires once');
    ok($NOW <= $until, 'the clock never passed the window');

    # (e) THE 2026-10-16 REVIEW CASE: a second refusal stating the same reset FITS, and
    # is taken. 1.0.36 grew the stated reset by the attempt (4 s became 8 s, 4 + 8 > 10)
    # and dropped a chunk the real wait had room for.
    reset_world();
    ($done, $meta) = (0, undef);
    $until = $NOW + 10;
    $api->getRecordingMetadata(mbids(10), sub { $done++; $meta = shift }, wait_until => $until);
    answer_429($REQUESTS[0], 4);
    fire_next();
    answer_429($REQUESTS[1], 4);
    is(scalar(wakeups()), 1, 'a second 429 stating 4 s at +4 s: 4 + 4 fits a 10 s window, so it is taken');
    ok(near(next_due(), 4), 'and it waits the stated 4 s, not 8 s');
    fire_next();
    is(sent(), 3, 'the chunk is sent a third time');
    answer_ok($REQUESTS[2]) if $REQUESTS[2];
    is($done, 1, 'onDone fires once');
    is(scalar(keys %{ $meta || {} }), 10, 'nothing is lost');
    ok($NOW <= $until, 'the clock never passed the window');

    # (c) Another caller's deadline that ends past the window: send, as without one.
    reset_world();
    $lbNote->(deadline_429(20), 1);
    $done = 0;
    $api->getRecordingMetadata(mbids(10), sub { $done++ }, wait_until => $NOW + 10);
    is(sent(), 1, 'a 20 s deadline against a 10 s window: the chunk goes out at once');
    is(scalar(wakeups()), 0, 'and nothing waits');
    answer_ok($REQUESTS[0]);
    is($done, 1, 'onDone fires once');

    # (d) A window already over is no window at all.
    reset_world();
    $lbNote->(deadline_429(5), 1);
    $done = 0;
    $api->getRecordingMetadata(mbids(60), sub { $done++ }, wait_until => $NOW - 1);
    is(sent(), 1, 'a spent window: the chunk goes out into the deadline, as without one');
    answer_429($REQUESTS[0], 5);
    is(scalar(wakeups()), 0, 'and a 429 arms nothing');
    is(sent(), 2, 'the next chunk goes straight out');
    answer_ok($REQUESTS[1]);
    is($done, 1, 'onDone fires once');
};

# ---------------------------------------------------------------------------
run_section '7. WINDOW: the retry is bounded, carries its attempt, and the next chunk still runs', sub {
    # Refused every time with a stated reset, then every time with none: the stated
    # reset is waited as it is on each attempt, the floor grows with the attempt.
    for my $case ([ 4, [ 4, 4 ], 'the stated reset again (4 s), not grown' ],
                  [ undef, [ 2, 4 ], 'the floor grown by the attempt (2 s, then 4 s)' ]) {
        my ($reset, $want, $what) = @$case;
        my $tag = defined $reset ? "Reset-In $reset" : 'no Reset-In';
        reset_world();
        my ($done, $meta) = (0, undef);
        $api->getRecordingMetadata(mbids(60), sub { $done++; $meta = shift }, wait_until => $NOW + 1000);
        my $first = $REQUESTS[0]{url};
        my @waits;
        for (1 .. 10) {    # a loop guard: the unbounded-retry mutant never stops
            my ($r) = open_reqs() or last;
            last unless $r->{url} eq $first;
            answer_429($r, $reset);
            last unless wakeups();
            push @waits, fire_next();
        }
        is(sends_of($first), $RETRY_MAX, "$tag: a chunk refused every time is sent LB_RETRY_MAX ($RETRY_MAX) times, then given up");
        ok(near($waits[0], $want->[0]), "$tag: first wait $want->[0] s");
        ok(near($waits[1], $want->[1]), "$tag: second wait is $what");
        my ($next) = open_reqs();
        ok(scalar(defined $next && $next->{url} ne $first), "$tag: the following chunk is sent after the give-up");
        answer_ok($next) if $next;
        is($done, 1, "$tag: onDone fires exactly once (onDone-always)");
        is(scalar(keys %{ $meta || {} }), 10, "$tag: the answered chunk is in the result, the abandoned one is not");
    }
};

# ---------------------------------------------------------------------------
run_section '8. WINDOW CONTROL: an ordinary failure is not a rate limit', sub {
    reset_world();
    my $done = 0;
    $api->getRecordingMetadata(mbids(60), sub { $done++ }, wait_until => $NOW + 30);
    answer_fail($REQUESTS[0], 'Timed out');
    is(scalar(wakeups()), 0, 'no wakeup is armed for a timeout');
    is(sent(), 2, 'the next chunk goes straight out');
    ok(scalar(($REQUESTS[1] || {})->{url} ne $REQUESTS[0]{url}), 'the timed-out chunk is not re-sent');
    answer_ok($REQUESTS[1]);
    is($done, 1, 'onDone fires once');
};

# ---------------------------------------------------------------------------
run_section '9. WINDOW: a given-up chunk writes nothing and keeps the old fallback', sub {
    reset_world();
    # A yearless row is a SOFT hit (0.9.113): served as the fallback, refetched.
    $REC_HAVE{m001} = { artist => 'Old', title => 'Old T', year => '', fetched_at => $NOW };
    my ($done, $meta) = (0, undef);
    $api->getRecordingMetadata(['m001'], sub { $done++; $meta = shift }, wait_until => $NOW + 1000);
    for (1 .. 10) {
        my ($r) = open_reqs() or last;
        answer_429($r, 2);
        defined fire_next() or last;
    }
    is($done, 1, 'onDone fires once the retries are spent');
    is(scalar(@REC_PUTS), 0, 'a refusal is never written to the store');
    is(($meta->{m001} || {})->{title}, 'Old T', 'the stored fallback is still served');
};

# ---------------------------------------------------------------------------
# Since the 2026-10-16 review: the FLOOR is still _lbNoteLimit's arithmetic, pinned
# equal on the same input; a STATED reset is taken as it is on every attempt (capped),
# where _lbNoteLimit, untouched by decision, still grows whatever it reads.
run_section '10. _lbResetIn: _lbNoteLimit\'s FLOOR, A STATED RESET AS IT IS, NOTHING WRITTEN', sub {
    ok(scalar(ref $lbResetIn eq 'CODE'), '_lbResetIn exists');
    return unless ref $lbResetIn eq 'CODE';
    my $cap = $api->LB_BACKOFF_CAP;
    for my $reset (undef, 'junk', 0) {
        for my $attempt (1, 2, 3) {
            reset_world();
            my $mine = $lbResetIn->(response_429($reset), $attempt);
            my $kept = $lbWait->();
            my $theirs = $lbNote->(response_429($reset), $attempt);
            my $label = 'Reset-In ' . ($reset // 'absent') . ", attempt $attempt";
            ok(scalar(defined $mine && near($mine, $theirs)), "$label: the floor, the same seconds as _lbNoteLimit ($theirs)");
            ok(scalar($kept == 0), "$label: and nothing recorded");
        }
    }
    for my $reset (1, 3, 7.5, 9999) {
        my $want = $reset > $cap ? $cap : $reset;
        for my $attempt (1, 2, 3) {
            reset_world();
            my $mine = $lbResetIn->(response_429($reset), $attempt);
            my $label = "Reset-In $reset, attempt $attempt";
            ok(near($mine, $want), "$label: $want s, the stated reset as it is" . ($reset > $cap ? ' (capped)' : ''));
            ok(scalar($lbWait->() == 0), "$label: and nothing recorded");
        }
    }
    # THE PARSE STAYS SHARED. The header read is still written out twice, once in each
    # sub, and at attempt 1 nothing grows, so the two must agree on EVERY header value,
    # messy ones included. Loosen the regex in one copy only and this goes red (review
    # of 1.0.37: the stated-value loop above uses clean values only).
    for my $reset (undef, 'junk', 0, 1, 3, 7.5, 9999, '4 ', ' 7', '+4', '-3', '1e3', '07', '4.', '.5', '') {
        reset_world();
        my $mine = $lbResetIn->(response_429($reset), 1);
        my $theirs = $lbNote->(response_429($reset), 1);
        ok(scalar(defined $mine && near($mine, $theirs)),
           "Reset-In '" . ($reset // 'absent') . "', attempt 1: read as _lbNoteLimit reads it ($theirs s)");
    }
    # CONTROL: the shared function was not touched. Its callers never reach this branch
    # (§13: they hand it no headers); the pin is that its arithmetic did not move.
    reset_world();
    ok(near($lbNote->(response_429(7), 2), 14), 'control: _lbNoteLimit still grows what it reads (7 s, attempt 2: 14 s)');
    # A timeout reaches the error callback with no response at all.
    reset_world();
    ok(near($lbResetIn->(undef, 1), 2), 'no response (a timeout): the floor, 2 s');
    ok(near($lbResetIn->(undef, 2), 4), 'no response, attempt 2: 4 s');
    is($lbWait->(), 0, 'and nothing recorded');
};

# ---------------------------------------------------------------------------
# §11 — THE WEEKLY TRACKS BUILD, END TO END. The real _resolveTrending, _fanFollowers
# and _activeFollowers, lifted verbatim, run a whole build through the real
# getRecordingMetadata. ListenBrainz's following, activity and stats calls are stubs;
# the follower stats answer after a chosen delay, so the fan-out's own watchdog and
# the lookup's window are the shipped ones.
# ---------------------------------------------------------------------------
my $bsrc = slurp($BROWSE);
our (@RM_CALLS, @RESOLVE_AT, @CAND_META, $FAN_START, $FAN_DELAY, $BUILD_DONE);
my %K;
{
    my @names = qw(BUILDING_MAX FANOUT_DEADLINE FOLLOWER_MAX FOLLOWER_FANOUT FOLLOWER_STALE_DAYS
                   PLAYLIST_INCONCLUSIVE_TTL PLAYLIST_RESOLVE_TIMEOUT TRENDING_CANDIDATES
                   TRENDING_MAX TRENDING_PER_USER TRENDING_RANGE TREND_MAP_CAP
                   TREND_RESOLVED_TTL TREND_RESOLVE_CONC);
    $K{$_} = constant_of($bsrc, $_) for @names;
    my $consts = join(', ', map {
        my $v = $K{$_}; $v =~ /^-?\d+(?:\.\d+)?$/ ? "$_ => $v" : "$_ => '$v'"
    } sort keys %K);
    eval "package TB; use constant { $consts }; 1" or die "TB constants: $@";

    package TB;
    our ($cache, $prefs, $log);
    our %BUILDING;
    $log   = Slim::Utils::Log::logger('t');
    $prefs = Slim::Utils::Prefs::preferences('t');
    $cache = bless {}, 'TB::Cache';
    { package TB::Cache; sub get { undef } sub set { 1 } sub remove { 1 } }
    sub _stage { 1 } sub _dbg { 1 } sub cstring { $_[1] }
    sub _trendingResolvedKey { 'lbf:trending:resolved:t' }
    sub _trendingResult { $_[1] }
    sub _buildingRow { {} }
    sub _isBuilding    { $BUILDING{ $_[0] // '' } ? 1 : 0 }
    sub _buildingStart { $BUILDING{ $_[0] // '' } = 7; 7 }
    sub _buildingEnd   { delete $BUILDING{ $_[0] // '' }; return }
    sub _blockedSet { {} }
    sub _trendBlocked { 0 }
    # One candidate per recording, carrying whatever the map found. The ranking is not
    # under test here; what the map DELIVERED is recorded, for §11b.
    sub _buildTrendingCandidates {
        my ($followers, $perFollower, $meta, $max) = @_;
        push @main::CAND_META, scalar grep { ($meta->{$_} || {})->{release_group_mbid} } keys %{ $meta || {} };
        my (%seen, @c);
        for my $fu (@$followers) {
            for my $r (@{ $perFollower->{$fu} || [] }) {
                my $m = $r->{recording_mbid} or next;
                next if $seen{$m}++;
                my $e = $meta->{ lc $m } || {};
                push @c, { recording_mbid => $m, artist => $r->{artist}, title => $r->{title},
                           year => $e->{year} || '', album => $e->{album} || '',
                           release_group_mbid => $e->{release_group_mbid} || '' };
            }
        }
        splice(@c, $max) if @c > $max;
        return \@c;
    }
    sub _resolveTracks {
        my ($client, $cands, $cb) = @_;
        push @main::RESOLVE_AT, $main::NOW;
        $cb->([ map { { name => $_->{title} } } @$cands ], 0, 0, 0, 0);
    }
}
$PREFS{username} = 'tester';
my $LIFTED = 0;
run_section '11. the Weekly Tracks build lifts out of Browse.pm', sub {
    for my $name (qw(_fanFollowers _activeFollowers _resolveTrending)) {
        my $body = grab($bsrc, $name);
        eval "package TB; use Time::HiRes (); our (\$cache, \$prefs, \$log); $body 1;" or die "lifting $name: $@";
    }
    ok(1, 'lifted _fanFollowers, _activeFollowers and _resolveTrending verbatim');
    $LIFTED = 1;
};

# One build. $policy answers each recording request; returns when the resolve ran.
sub run_build {
    my (%o) = @_;
    reset_world();
    @RM_CALLS = (); @RESOLVE_AT = (); @CAND_META = (); %TB::BUILDING = ();
    ($FAN_START, $BUILD_DONE) = (undef, 0);
    $FAN_DELAY = $o{fan_delay};
    die "the build could not be lifted (section 11)\n" unless $LIFTED;
    my $real = \&Plugins::ListenBrainzFreshReleases::API::getRecordingMetadata;
    no warnings 'redefine', 'once';
    local *Plugins::ListenBrainzFreshReleases::API::getRecordingMetadata = sub {
        my ($class, $ids, $cb, %opt) = @_;
        push @main::RM_CALLS, { n => scalar(@$ids), at => $main::NOW, %opt };
        $real->($class, $ids, $cb, %opt);
    };
    local *Plugins::ListenBrainzFreshReleases::API::getFollowing = sub {
        my (undef, %a) = @_; $a{onDone}->([ 'f1', 'f2' ]);
    };
    local *Plugins::ListenBrainzFreshReleases::API::getLatestListenTs = sub {
        my (undef, undef, $cb) = @_; $cb->($main::NOW);
    };
    # f1 played m001-m060, f2 m041-m100: 100 distinct recordings, 2 map chunks.
    local *Plugins::ListenBrainzFreshReleases::API::getUserTopRecordings = sub {
        my (undef, $u, %a) = @_;
        $main::FAN_START //= $main::NOW;
        my ($lo, $hi) = $u eq 'f1' ? (1, 60) : (41, 100);
        my @rows = map { { recording_mbid => sprintf('m%03d', $_), artist => "A$_", title => "T$_" } } $lo .. $hi;
        my $delay = ref $main::FAN_DELAY ? $main::FAN_DELAY->{$u} : $main::FAN_DELAY;
        Slim::Utils::Timers::setTimer(undef, $main::NOW + $delay, sub { $a{onDone}->(\@rows) });
    };
    local *Plugins::ListenBrainzFreshReleases::API::getReleaseGroupMetadata = sub {
        my (undef, undef, $cb) = @_; $cb->({});
    };
    local *Plugins::ListenBrainzFreshReleases::API::getReleaseGroupByName = sub {
        my (undef, undef, undef, $cb) = @_; $cb->(undef);
    };

    TB::_resolveTrending('client', undef, 0, undef, sub { $main::BUILD_DONE++ });
    for (1 .. 1000) {
        last if $BUILD_DONE;
        if (my ($r) = open_reqs()) { $o{policy}->($r); next; }
        defined fire_next() or last;
    }
    return;
}
sub window { defined $FAN_START ? $FAN_START + $K{FANOUT_DEADLINE} : undef }

run_section '11a. BUILD, ListenBrainz healthy: the window is the fan-out\'s own deadline, no time added', sub {
    run_build(fan_delay => 3, policy => sub { answer_ok($_[0]) });
    is($BUILD_DONE, 1, 'the build completes');
    is(scalar(@RM_CALLS), 1, 'one recording lookup (the map; every candidate came back with a year)');
    ok(scalar(@RM_CALLS && near($RM_CALLS[0]{wait_until}, window())),
       "the map's window is the fan-out start + FANOUT_DEADLINE ($K{FANOUT_DEADLINE} s)");
    ok(scalar(grep { near($_->{when}, window()) } @ARMED),
       'and the fan-out armed its own watchdog for that same moment');
    ok(scalar(@RESOLVE_AT && near($RESOLVE_AT[0], $FAN_START + 3)), 'the resolve starts the moment the fan-out ends: no time added');
    is(($CAND_META[0] // 0), 100, 'the map delivered all 100 albums');
    is(scalar(keys %TB::BUILDING), 0, 'the building flag is released');
};

run_section '11b. BUILD, the 2026-10-14 case: a spent window after a quick fan-out is WAITED OUT', sub {
    my $n = 0;
    run_build(fan_delay => 3, policy => sub { $n++ ? answer_ok($_[0]) : answer_429($_[0], 7) });
    is($BUILD_DONE, 1, 'the build completes');
    is(($CAND_META[0] // 0), 100, 'the map delivered all 100 albums: the refused chunk was sent again');
    ok(scalar(@RESOLVE_AT && near($RESOLVE_AT[0], $FAN_START + 3 + 7)), 'it cost the stated reset (7 s), once');
    ok(scalar(@RESOLVE_AT && $RESOLVE_AT[0] <= window()), 'and the resolve still starts inside the fan-out window');
};

run_section '11c. BUILD, ListenBrainz refusing everything: the map AND $fillMeta stop at the window', sub {
    run_build(fan_delay => 3, policy => sub { answer_429($_[0], 4) });
    is($BUILD_DONE, 1, 'the build still completes (onDone-always)');
    is(scalar(@RM_CALLS), 2, 'both lookups ran: the map, then $fillMeta for the unmapped candidates');
    ok(scalar(@RM_CALLS == 2 && near($RM_CALLS[1]{wait_until}, window())),
       '$fillMeta carries the SAME window as the map');
    ok(scalar(@RESOLVE_AT && $RESOLVE_AT[0] <= window()),
       'the resolve starts no later than the fan-out deadline: the build is no longer than it could already be');
    is(scalar(keys %TB::BUILDING), 0, 'the building flag is released');
};

run_section '11d. BUILD after a slow fan-out (28 s): no room, so exactly the old behaviour', sub {
    run_build(fan_delay => 28, policy => sub { answer_429($_[0], 7) });
    is($BUILD_DONE, 1, 'the build completes');
    my %per; $per{ $_->{url} }++ for @REQUESTS;
    ok(scalar(%per && !grep { $_ != 1 } values %per), 'every chunk was sent exactly once, as without a window');
    ok(scalar(@RESOLVE_AT && near($RESOLVE_AT[0], $FAN_START + 28)), 'and no time was added');
};

run_section '11e. BUILD whose fan-out hit its deadline: the window is spent, nothing waits', sub {
    # f1 answers in 3 s, f2 never inside the deadline: the watchdog cuts the fan-out.
    run_build(fan_delay => { f1 => 3, f2 => 40 }, policy => sub { answer_429($_[0], 2) });
    is($BUILD_DONE, 1, 'the build completes (partial fan-out)');
    ok(scalar(@RESOLVE_AT && near($RESOLVE_AT[0], window())), 'the resolve starts at the fan-out deadline, no later');
    my %per; $per{ $_->{url} }++ for @REQUESTS;
    ok(scalar(!grep { $_ != 1 } values %per), 'no chunk was sent twice');
};

# ---------------------------------------------------------------------------
run_section '12. NO OTHER CALLER PASSES A WINDOW', sub {
    # Behavioural for _enrichYears (playlist open, playlist warm, follow resolve).
    my @calls;
    {
        no warnings 'redefine';
        local *Plugins::ListenBrainzFreshReleases::API::getRecordingMetadata = sub {
            my ($class, $ids, $cb, %opt) = @_; push @calls, \%opt; $cb->({});
        };
        eval "package TE; " . grab($bsrc, '_enrichYears') . " 1;" or die "lifting _enrichYears: $@";
        TE::_enrichYears([{ recording_mbid => 'm1' }], sub {});
    }
    is(scalar(@calls), 1, '_enrichYears asks once');
    ok(scalar(@calls && !exists $calls[0]{wait_until}), '_enrichYears passes no window');

    # The rest from source: every call site, and which carry a window.
    my $rt = grab($bsrc, '_resolveTrending');
    my $inRt  = () = $rt   =~ /getRecordingMetadata\(/g;
    my $winRt = () = $rt   =~ /wait_until => \$mapBy/g;
    my $allB  = () = $bsrc =~ /->getRecordingMetadata\(/g;
    my $winB  = () = $bsrc =~ /wait_until\s*=>/g;
    is($inRt, 2, '_resolveTrending makes two lookups (the map, $fillMeta)');
    is($winRt, 2, 'both carry the window');
    is($winB, 2, 'and no other call in Browse.pm passes one (' . ($allB - $inRt) . ' other calls)');
    my $dstm = slurp($DSTM);
    ok(scalar($dstm =~ /getRecordingMetadata\(/ && $dstm !~ /wait_until/), 'DSTM\'s Recommended pool passes no window');
};

# ---------------------------------------------------------------------------
# THE SHARED CALLERS KEEP TODAY'S TIMING (Simon, 2026-10-15: Weekly Tracks only). They
# hand _lbNoteLimit the error callback's FIRST argument, which carries no headers on a
# 429, so the shared deadline is the floor, 2 s then 4 s, whatever the server states.
# Honouring the reset there would lengthen the wait of every ListenBrainz caller, the
# release detail page's tracklist (DETAIL_TIMEOUT 10 s) among them. Driven on the real
# LMS callback shape with a Reset-In of 7 s that the floor must IGNORE; the control at
# the end proves the same 429 does carry the 7 s to the one caller that reads it.
run_section '13. THE SHARED CALLERS KEEP THE FLOOR: 2 s then 4 s, whatever Reset-In says', sub {
    my $RG = '11111111-2222-3333-4444-555555555555';
    my @callers = (
        [ 'getReleaseGroupMetadata (genre fill)', qr{/metadata/release_group/\?inc=release_group%20tag},
          sub { $api->getReleaseGroupMetadata([$RG], $_[0]) } ],
        [ 'getUserTopRecordings (follower stats)', qr{/stats/user/},
          sub { my $cb = $_[0]; $api->getUserTopRecordings('someone', onDone => sub { $cb->() }) } ],
        [ 'getTracklist (album tracklist)', qr{/metadata/release_group/\?inc=recording},
          sub { my $cb = $_[0]; $api->getTracklist($RG, '', sub { $cb->() }, sub { $cb->() }) } ],
    );
    for my $c (@callers) {
        my ($name, $re, $start) = @$c;
        reset_world();
        my $done = 0;
        $start->(sub { $done++ });
        my @mine = grep { $_->{url} =~ $re } open_reqs();
        is(scalar(@mine), 1, "$name: one request out");
        next unless @mine;
        answer_429($mine[0], 7);
        ok(near($lbWait->(), 2), "$name: a 429 stating 7 s sets the shared deadline to the 2 s floor");
        ok(near(next_due(), 2), "$name: and its retry is armed 2 s out");
        fire_next();
        my @again = grep { $_->{url} =~ $re } open_reqs();
        is(scalar(@again), 1, "$name: the retry goes out");
        next unless @again;
        answer_429($again[0], 7);
        ok(near($lbWait->(), 4), "$name: a second 429 stating 7 s: 4 s (the floor grown by the attempt)");
        fire_next();
        my @third = grep { $_->{url} =~ $re } open_reqs();
        is(scalar(@third), 1, "$name: the third attempt goes out");
        answer_429($third[0], 7) if @third;
        is($done, 1, "$name: after LB_RETRY_MAX attempts it gives up and calls back once");
    }

    # CONTROL: the same 429, on the same shape, reaches the one caller that reads it.
    reset_world();
    $api->getRecordingMetadata(mbids(10), sub {}, wait_until => $NOW + 30);
    answer_429($REQUESTS[0], 7);
    ok(near(next_due(), 7), 'control: the Weekly Tracks lookup, on the same 429, waits the stated 7 s');
    is($lbWait->(), 0, 'control: and still writes no shared deadline');
};

# ---------------------------------------------------------------------------
run_section '14. A CHUNK THAT NEVER CALLS BACK is given up by its watchdog (fourth code review 2026-10-23)', sub {
    # LMS resolves the host before it arms the request timeout, so a hung DNS lookup
    # answers neither callback. The watchdog gives the chunk up like a failed one.
    my $wd = Plugins::ListenBrainzFreshReleases::API::RECMETA_TIMEOUT()
           + Plugins::ListenBrainzFreshReleases::API::RECMETA_WATCHDOG_PAD();
    reset_world();
    my ($done, $meta) = (0, undef);
    $api->getRecordingMetadata(mbids(120), sub { $done++; $meta = shift });
    is(scalar(watchdogs()), 1, 'one watchdog per chunk in flight');
    ok(near(next_due(), $wd), "it is due at the request timeout plus the pad ($wd s)");
    my $lost = $REQUESTS[0];
    ok(near(fire_next(), $wd), 'nothing answers: the watchdog fires');
    is(sent(), 2, 'the lost chunk is given up and the next chunk goes out');
    ok(scalar(grep { /no callback/ } @Slim::Utils::Log::Obj::WARN), 'and it is logged');
    answer_fail($lost, 'late socket error');   # MID-CHAIN, while chunk 2 is in flight
    is(sent(), 2, 'the lost chunk FAILING late, mid-chain, does not advance the chain a second time');
    answer_ok($REQUESTS[1]); answer_ok($REQUESTS[2]);
    is($done, 1, 'onDone fires exactly once');
    is(scalar(keys %{ $meta || {} }), 70, 'with what the answered chunks found');
    my $puts = scalar @REC_PUTS;
    answer_ok($lost);
    is($done, 1, 'the lost chunk answering LATE does not call back again');
    is(sent(), 3, 'nor send anything');
    is(scalar(keys %{ $meta || {} }), 70, 'nor write into the result the caller already holds');
    # Fifth code review 2026-10-23: the watchdog counts from the SEND, LMS's own timeout
    # only from the resolved host, so a slow-but-alive chunk can answer after it. Its
    # rows are good: keep them in the store, or the next build fetches them again.
    is(scalar(@REC_PUTS), $puts + 50, 'but its 50 rows ARE kept in the store (the next build reads them)');
    is(scalar(@TIMERS), 0, 'no timer is left armed');
    # Control: a lost chunk that FAILS late writes nothing, as any failure.
    reset_world();
    $api->getRecordingMetadata(mbids(10), sub {});
    my $failLate = $REQUESTS[0];
    fire_next();
    answer_fail($failLate, 'late socket error');
    is(scalar(@REC_PUTS), 0, 'control: a lost chunk failing late writes nothing to the store');
    # A late SUCCESS MID-CHAIN, while the next chunk is in flight: the one case where
    # $next is still defined, so only the settle gate stops a second advance.
    reset_world();
    ($done, $meta) = (0, undef);
    $api->getRecordingMetadata(mbids(120), sub { $done++; $meta = shift });
    my $midLost = $REQUESTS[0];
    fire_next();
    is(sent(), 2, 'MID-CHAIN: precondition: the lost chunk was given up, chunk 2 is in flight');
    answer_ok($midLost);
    is(sent(), 2, 'MID-CHAIN: the lost chunk ANSWERING late does not advance the chain a second time');
    is(scalar(@REC_PUTS), 50, 'MID-CHAIN: and its rows go to the store');
    answer_ok($REQUESTS[1]); answer_ok($REQUESTS[2]);
    is($done, 1, 'MID-CHAIN: onDone fires exactly once');
    is(scalar(keys %{ $meta || {} }), 70, 'MID-CHAIN: and the result holds only the chunks answered in time');

    # Inside a window the watchdog is a failure, not a 429: no retry.
    reset_world();
    $done = 0;
    $api->getRecordingMetadata(mbids(10), sub { $done++ }, wait_until => $NOW + 1000);
    my $first = $REQUESTS[0]{url};
    fire_next();
    is($done, 1, 'WINDOW: a lost chunk is given up, and onDone fires once');
    is(sends_of($first), 1, 'WINDOW: and it is not sent again (only a 429 is retried)');
};

printf "\n%s\nTALLY: %d passed, %d failed.\n", '=' x 74, $pass, $fail;
exit($fail ? 1 : 0);
