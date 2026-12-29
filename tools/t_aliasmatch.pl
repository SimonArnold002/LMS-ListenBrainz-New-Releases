#!/usr/bin/env perl
#
# t_aliasmatch.pl — a streaming match for an artist credited under ANOTHER NAME, and
# the community-API-only artist lookup behind it and behind the radio.
#
#   perl tools/t_aliasmatch.pl
#
# WHY THIS EXISTS (2026-09-14). Two misses of the same shape:
#   * JOINT CREDITS. Qobuz credits several Dexys releases "Dexys, Kevin Rowland".
#     The shared matcher's artist rule is a word subset, and "kevin"/"rowland" are
#     not in "dexys midnight runners", so the whole credit is rejected although
#     "Dexys" alone passes. Simon reported Dexys' LOVE not matching in All Releases.
#   * RENAMED ARTISTS. Osees shares no word with Oh Sees; no word rule can join them.
# And the radio's name -> MBID lookup dropped its MusicBrainz fallback (Simon: the
# community API is built from MusicBrainz, so its miss is MusicBrainz's miss), which
# is only safe because the alias list now accepts a renamed artist.
#
# THE SHARED MATCHER IS NOT TOUCHED. _albumMatchesAlt CALLS _albumMatches; the sync
# rule (matcher_sync_check.py / t_matchersync.pl) keeps guarding the engine itself.
#
# Every sub is lifted VERBATIM from the shipped source and driven for real —
# _findPlayable included, with the real SingleFlight — over a fake clock, a fixture
# adapter and a stubbed community API. The adapter dies past 20 searches, so an
# alias pass that loops shows up as failed assertions, not as a hang.
#
# ANTI-TEST: point LBF_BROWSE / LBF_API at mutated copies.
#   * _albumMatchesAlt without the credit split            -> sections 1, 4
#   * the alias pass never runs (condition made false)     -> section 4
#   * the alias pass not limited to once (`!$alts` dropped) -> section 4
#   * a failed alias lookup treated as a clean miss        -> section 4
#   * getArtistAliases accepts on the fold alone (no alias) -> sections 2, 3, 4
#   * getArtistAliases without `length $mbid`              -> section 2
#   * a failed request cached                              -> section 2
#   * the per-service timeout drops the matches found      -> section 4b
#   * the MBID count ignored (`&& $credited != 1` dropped)  -> section 4c
#   * credit_mbids not parsed / aggregated / put on the rel -> section 4c
#   * a trending rel falling back to its ONE artist_mbid    -> section 4c
#     (the timer settling through `$settle->(undef)` or `$finish->(0)` instead of `$finish->(1)`)
#
# Exit 0 = all good. Exit 1 = at least one regressed.
use strict;
use warnings;
use utf8;
use FindBin;
use Time::HiRes ();
binmode(STDOUT, ':encoding(UTF-8)');

our $NOW = 1_000_000;
our @TIMERS;
BEGIN {
    $INC{'Slim/Utils/Timers.pm'} = 1;
    $INC{'Slim/Utils/Log.pm'}    = 1;
    *CORE::GLOBAL::time = sub { $main::NOW };
}
{ no warnings 'redefine'; *Time::HiRes::time = sub () { $main::NOW } }
{
    package Slim::Utils::Timers;
    sub setTimer     { my $t = [@_]; push @main::TIMERS, $t; $t }
    sub killSpecific { $_[0][4] = 1 if ref $_[0] eq 'ARRAY'; 1 }
    package Slim::Utils::Log;
    sub import { no strict 'refs'; *{ caller() . '::logger' } = sub { bless {}, 'T::Log' } }
    package T::Log;
    our @LINES;
    sub info { push @LINES, $_[1]; 1 } sub warn { push @LINES, $_[1]; 1 }
    sub error { push @LINES, $_[1]; 1 } sub is_info { 0 }
    package T::Cache;
    sub new    { bless { d => {}, ttl => {} }, shift }
    sub get    { $_[0]{d}{ $_[1] } }
    sub set    { $_[0]{d}{ $_[1] } = $_[2]; $_[0]{ttl}{ $_[1] } = $_[3]; 1 }
    sub remove { delete $_[0]{d}{ $_[1] } }
    package Plugins::ListenBrainzFreshReleases::DB;
    sub kver { $_[0] . '1:' }
}
require "$FindBin::Bin/../ListenBrainzFreshReleases/SingleFlight.pm";
$INC{'Plugins/ListenBrainzFreshReleases/SingleFlight.pm'} = 1;

my $BROWSE = $ENV{LBF_BROWSE} || "$FindBin::Bin/../ListenBrainzFreshReleases/Browse.pm";
my $APIF   = $ENV{LBF_API}    || "$FindBin::Bin/../ListenBrainzFreshReleases/API.pm";
sub slurp { open(my $fh, '<:encoding(UTF-8)', $_[0]) or die "$_[0]: $!"; local $/; <$fh> }
my $BSRC = slurp($BROWSE);
my $ASRC = slurp($APIF);

sub grabFrom {
    my ($src, $file, $n) = @_;
    $src =~ /\nsub \Q$n\E \{.*?\n\}\n/s or die "no sub $n in $file\n";
    return $&;
}
sub grabB { join '', map { grabFrom($BSRC, $BROWSE, $_) } @_ }
sub grabA { join '', map { grabFrom($ASRC, $APIF, $_) } @_ }
sub constant_line {
    my ($src, $file, $n) = @_;
    $src =~ /^(use constant \Q$n\E\s*=>.*?;)/m or die "no constant $n in $file\n";
    return "$1\n";
}

my $API = 'Plugins::ListenBrainzFreshReleases::API';
my $BR  = 'Plugins::ListenBrainzFreshReleases::Browse';

$BSRC =~ /(my \$HAVE_NFD = .*?^\);)/ms or die "no %FOLD block in $BROWSE\n";
my $FOLD = $1;

eval "package $BR;\nuse strict; use warnings; use utf8;\n"
   . "our \$cache = T::Cache->new; our \$log = bless {}, 'T::Log'; our \$albumDetailFlights;\n"
   . join('', map { constant_line($BSRC, $BROWSE, $_) }
                  qw(STREAM_FOUND_TTL STREAM_NOMATCH_TTL STREAM_SVC_TIMEOUT MISS_RETRY_SCHEDULE
                     SPOTIFY_FREE_PASSES VA_MBID CREDIT_PARTS_MAX))
   . "sub _spotifyBackingOff { 0 }\n"
   . $FOLD . "\n"
   . "our \@ADAPTERS; sub _orderedAdapters { \@ADAPTERS }\n"
   . "sub _bcMatchItems { () } sub _streamKey { 'stream:' . \$_[0] } sub _cid { 'player' }\n"
   . "sub _streamResult { \$_[1] } sub _rebuildStreamItems { \$_[0] } sub _attachFavUrl { }\n"
   . "sub _llRelType { undef }\n"
   . grabB(qw(_norm _stripFmt _asciiNorm _punctNorm _stripArtistPrefix _artistMatch _albumMatches
              _albumMatchesAlt _artistAltNames _streamId _cacheStream _stripStreamUrls
              _missRetryAt _creditMbids _spellQuery _findPlayable _aggregateAlbums _trendingAlbumRel
              _candTrackCount _tracklistTotal _sizeClass))
   . "1;" or die $@;

eval "package $API;\nuse strict; use warnings; use utf8;\n"
   . "our \$cache = T::Cache->new; our \$log = bless {}, 'T::Log';\n"
   . join('', map { constant_line($ASRC, $APIF, $_) } qw(MB_FOUND_TTL MB_EMPTY_TTL))
   . "our (\@HOSTED, %HOSTED);\n"
   . "sub peekTracklist { my (\$c, \$rg, \$id) = \@_; push \@main::PEEK, join('|', \$rg // '', \$id // ''); \$main::TRACKLIST }\n"
   . "sub _hostedGet { my (\$path, \$found, \$miss) = \@_; push \@HOSTED, \$path;\n"
   . "    my \$r = \$HOSTED{\$path}; return \$miss->() unless ref \$r eq 'HASH'; \$found->(\$r) }\n"
   . "sub from_json { require JSON::PP; JSON::PP::decode_json(\$_[0]) }\n"
   . grabA(qw(splitArtistCredits _hostedSeg _foldEq getArtistAliases getArtistMbidByName
              _primaryArtistMbid _parseTopReleaseGroups _parseMuSpy _padDate))
   . "1;" or die $@;

my ($p, $f) = (0, 0);
sub ok { my ($d, $c) = @_; my $b = $c ? 1 : 0; $b ? $p++ : $f++; printf "%s %s\n", ($b ? 'ok  ' : 'FAIL'), $d }
sub is { my ($d, $g, $w) = @_; my $c = (defined $g ? $g : '(undef)') eq (defined $w ? $w : '(undef)');
         $c ? $p++ : $f++;
         printf "%s %-60s got=%-24s want=%s\n", ($c ? 'ok  ' : 'FAIL'), $d,
                "'" . (defined $g ? $g : '(undef)') . "'", "'" . (defined $w ? $w : '(undef)') . "'" }
sub section { print "\n" . ('-' x 78) . "\n$_[0]\n" . ('-' x 78) . "\n" }

no strict 'refs';
my $N   = \&{"${BR}::_norm"};
my $AM  = \&{"${BR}::_albumMatches"};
my $AMA = \&{"${BR}::_albumMatchesAlt"};
use strict 'refs';

sub apiCache   { no strict 'refs'; ${"${API}::cache"} }
sub resetApi   { no strict 'refs'; ${"${API}::cache"} = T::Cache->new; @{"${API}::HOSTED"} = (); %{"${API}::HOSTED"} = () }
sub hosted     { no strict 'refs'; %{"${API}::HOSTED"} = (%{"${API}::HOSTED"}, @_) }
sub hostedLog  { no strict 'refs'; [ @{"${API}::HOSTED"} ] }

# ===========================================================================
section('1. _albumMatchesAlt — joint credits and other names, title always required');
{
    my ($dmr, $love) = ($N->('Dexys Midnight Runners'), $N->('LOVE'));

    ok('CONTROL: the shared matcher alone rejects "Dexys, Kevin Rowland"',
       !$AM->($dmr, $love, 'Dexys, Kevin Rowland', 'LOVE', 'LOVE'));
    ok('...and the helper accepts it on the "Dexys" part of the credit',
       $AMA->($dmr, $love, 'Dexys, Kevin Rowland', 'LOVE', 'LOVE', undef));
    ok('a plain "Dexys" credit still passes (the shared matcher answers first)',
       $AMA->($dmr, $love, 'Dexys', 'LOVE', 'LOVE', undef));
    ok('the right credit with the WRONG title is still rejected',
       !$AMA->($dmr, $love, 'Dexys, Kevin Rowland', 'Too-Rye-Ay', 'LOVE', undef));
    ok('a joint credit that does not contain our artist is still rejected',
       !$AMA->($dmr, $love, 'Kevin Rowland, Somebody Else', 'LOVE', 'LOVE', undef));

    my ($ohs, $pt) = ($N->('Oh Sees'), $N->('Protean Threat'));
    ok('CONTROL: a renamed artist fails with no other names', !$AMA->($ohs, $pt, 'Osees', 'Protean Threat', 'Protean Threat', []));
    ok('...and matches once its other name is supplied',
       $AMA->($ohs, $pt, 'Osees', 'Protean Threat', 'Protean Threat', [ $N->('Osees') ]));
    ok('...including when the service credits it jointly',
       $AMA->($ohs, $pt, 'Osees & Friends', 'Protean Threat', 'Protean Threat', [ $N->('Osees') ]));
    ok('another name never rescues a different title',
       !$AMA->($ohs, $pt, 'Osees', 'Carrion Crawler', 'Protean Threat', [ $N->('Osees') ]));
    ok('an empty artist on either side gets no extra leniency',
       !$AMA->('', $pt, 'Osees, Somebody', 'Other Title', 'Protean Threat', [ $N->('Osees') ]));

    # The spaced-slash guard (fleet sync, DSC 0.51.7) sits on the TITLES, so a retry
    # under a credit PART or another name must not route round it. The joint credit
    # fails step 1 on the artist, so it is step 2's "The B-52s" part that is asked.
    my $b52 = $N->('The B-52s');
    my $set = "The B\x{2010}52\x{2019}s / Cosmic Thing"; utf8::upgrade($set);
    ok('spaced slash: a credit PART does not let a two-fer claim the single album',
       !$AMA->($b52, $N->($set), 'The B-52s, Fred Schneider', 'Cosmic Thing', $set, undef));
    ok('...nor does another name',
       !$AMA->($N->('B52s'), $N->($set), 'The B-52s', 'Cosmic Thing', $set, [ $b52 ]));
    ok('CONTROL: the same credit part still matches the right album',
       $AMA->($b52, $N->('Cosmic Thing'), 'The B-52s, Fred Schneider', 'Cosmic Thing', 'Cosmic Thing', undef));
}

# ===========================================================================
section('2. getArtistAliases — the accept gate, the MBID override and the cache');
{
    my $call = sub {
        my ($name, $mbid) = @_;
        my $got = 'NOT CALLED BACK';
        $API->getArtistAliases($name, $mbid, sub { $got = shift });
        return $got;
    };
    my $FOUND = do { no strict 'refs'; &{"${API}::MB_FOUND_TTL"}() };
    my $EMPTY = do { no strict 'refs'; &{"${API}::MB_EMPTY_TTL"}() };

    resetApi();
    hosted('artist/Dexys/aliases' => { name => 'Dexys Midnight Runners', mbid => 'CCCE2053',
                                       aliases => [ 'Dexys', "Dexy's Midnight Runners" ] });
    my $e = $call->('Dexys');
    is('a name the artist is ALSO known by is accepted', $e->{mbid}, 'ccce2053');
    is('...with the canonical name', $e->{name}, 'Dexys Midnight Runners');
    is('...asked by name, with no ?mbid', hostedLog()->[0], 'artist/Dexys/aliases');
    is('...and cached for the found age', apiCache()->{ttl}{'lbf:aliases:1:n:dexys'}, $FOUND);
    $call->('Dexys');
    is('a second ask is a cache hit, no request', scalar(@{ hostedLog() }), 1);

    resetApi();
    # utf8::upgrade, because production strings are decoded from the service's JSON and
    # always carry the UTF-8 flag, and _norm folds diacritics only on a flagged string.
    # A literal below U+0100 is NOT flagged, so without this the fixture tests nothing
    # but the fixture (the harness trap t_matchersync.pl records).
    my $beyonce = "Beyonc\x{e9}"; utf8::upgrade($beyonce);
    hosted('artist/Beyonce/aliases' => { name => $beyonce, mbid => 'b1', aliases => [] });
    is('a diacritic correction is accepted on the fold', $call->('Beyonce')->{mbid}, 'b1');

    resetApi();
    hosted('artist/Nirvana%20Tribute/aliases' => { name => 'Nirvana', mbid => 'us-nirvana', aliases => [] });
    is('a popular namesake that is not about our name is rejected', $call->('Nirvana Tribute')->{mbid}, '');

    resetApi();
    hosted('artist/zzzqqq/aliases' => { name => 'zzzqqq' });
    my $u = $call->('zzzqqq');
    is('THE TRAP: an unknown artist echoes the name with no mbid — rejected', $u->{mbid}, '');
    is('...and that answer is cached for the empty age', apiCache()->{ttl}{'lbf:aliases:1:n:zzzqqq'}, $EMPTY);

    resetApi();
    hosted('artist/Nirvana/aliases?mbid=uk-nirvana' => { name => 'Nirvana', mbid => 'uk-nirvana', aliases => [] });
    is('with an MBID the request carries ?mbid= and the answer is accepted', $call->('Nirvana', 'UK-Nirvana')->{mbid}, 'uk-nirvana');
    is('...keyed by the MBID, not the name', exists apiCache()->{d}{'lbf:aliases:1:m:uk-nirvana'} ? 1 : 0, 1);

    resetApi();
    hosted('artist/Nirvana/aliases?mbid=uk-nirvana' => { name => 'Nirvana', mbid => 'us-nirvana', aliases => [] });
    is('...but a reply about a DIFFERENT MBID is rejected', $call->('Nirvana', 'uk-nirvana')->{mbid}, '');

    resetApi();
    is('a request that FAILS calls back undef', $call->('Down Band'), undef);
    ok('...caches nothing', !%{ apiCache()->{d} });
    $call->('Down Band');
    is('...so the next ask goes out again', scalar(@{ hostedLog() }), 2);

    resetApi();
    is('an empty name is answered without a request', $call->('   ')->{mbid}, '');
    is('...no request made', scalar(@{ hostedLog() }), 0);
}

# ===========================================================================
section('3. getArtistMbidByName — the radio lookup, community API only');
{
    resetApi();
    hosted('artist/Oh%20Sees/aliases' => { name => 'Osees', mbid => 'osees-1',
                                           aliases => [ 'OCS', 'Oh Sees', 'Thee Oh Sees' ] });
    my ($done, $err) = ('NOT CALLED', 'NOT CALLED');
    $API->getArtistMbidByName('Oh Sees', sub { $done = shift }, sub { $err = shift });
    is('a RENAMED artist resolves (the old fold gate threw this answer away)', $done, 'osees-1');

    resetApi();
    hosted('artist/zzzqqq/aliases' => { name => 'zzzqqq' });
    ($done, $err) = ('NOT CALLED', 'NOT CALLED');
    $API->getArtistMbidByName('zzzqqq', sub { $done = shift }, sub { $err = shift });
    is('an unknown artist resolves to undef', $done, undef);

    resetApi();
    ($done, $err) = ('NOT CALLED', 'NOT CALLED');
    $API->getArtistMbidByName('Down Band', sub { $done = shift }, sub { $err = shift });
    is('a failed request reaches the error callback', defined $err && $err ne 'NOT CALLED' ? 'error' : 'no error', 'error');
    is('...and not onDone', $done, 'NOT CALLED');

    my $body = grabA('getArtistMbidByName');
    ok('no MusicBrainz leg remains in the lookup', $body !~ /_mbGet|mbFallback|MB_DEFAULT_BASE_URL|musicbrainz/i);
}

# ===========================================================================
# The resolver. One fixture service; the catalogue decides what it returns, through
# the real _albumMatchesAlt, exactly as the shipped adapters do.
our (@SEARCHES, @CATALOGUE, $INCONCLUSIVE, %Q_FAIL, $ENC);
# A catalogue entry with `found_by` (normalised query strings) is returned ONLY to a
# search for one of them — the shape of the field case, where Qobuz's search for the
# joint credit never returns the album and a search for either artist does. With no
# `found_by` it is returned to every search, as before. %Q_FAIL makes the search for
# one normalised query answer undef (or undef + 'refused'); 'hang' never answers it,
# and resolve(fire => N) then moves the clock N seconds on and fires the timers due;
# 'defer' holds the answer back until resolve(release => 'order' | 'reverse') sends
# the held answers, in query order or the other way round.
our @DEFER; our (@PEEK, $TRACKLIST);
sub fixtureAnswer {
    my ($qn, $collect, $an, $aln, $albumRaw, $alts) = @_;
    my @hit = grep { $AMA->($an, $aln, $_->{artist}, $_->{title}, $albumRaw, $alts) }
              grep { !$_->{found_by} || grep { $_ eq $qn } @{ $_->{found_by} } } @main::CATALOGUE;
    $collect->([ map { +{ name => $_->{title}, _svctitle => $_->{title}, type => 'playlist',
                          (defined $_->{tracks} ? (_ctc => $_->{tracks}) : ()),
                          (defined $_->{id} ? (_albumid => $_->{id}) : ()) } } @hit ]);
}
sub adapter {
    my ($name) = @_;
    return { name => $name, icon => '', query_enc => ($main::ENC || 'chars'), run => sub {
        my ($client, $q, $an, $aln, $svc, $collect, $albumRaw, $alts) = @_;
        push @main::SEARCHES, { svc => $svc, alts => $alts, q => $q };
        die "alias pass looped\n" if @main::SEARCHES > 20;
        return $collect->(undef) if $main::INCONCLUSIVE;
        my $qn = $N->($q);
        if (my $why = $main::Q_FAIL{$qn}) {
            return if $why eq 'hang';
            if ($why eq 'defer') { push @main::DEFER, [ $qn, $collect, $an, $aln, $albumRaw, $alts ]; return }
            if ($why eq 'die_after') { $collect->([]); die "renderer blew up after answering\n" }
            return $collect->(undef, $why eq 'refused' ? 'refused' : undef);
        }
        fixtureAnswer($qn, $collect, $an, $aln, $albumRaw, $alts);
    } };
}
sub resolve {
    my (%o) = @_;
    $ENC = $o{enc};
    { no strict 'refs';
      ${"${BR}::cache"} = T::Cache->new; ${"${BR}::albumDetailFlights"} = undef;
      @{"${BR}::ADAPTERS"} = (adapter('Qobuz')); }
    resetApi() unless $o{keep_api};
    hosted(%{ $o{hosted} || {} });
    @SEARCHES = (); @TIMERS = (); @DEFER = (); @PEEK = ();
    $TRACKLIST = $o{tracks} ? { media => [ { tracks => [ map { +{ position => $_ } } 1 .. $o{tracks} ] } ] } : undef; @CATALOGUE = @{ $o{catalogue} || [] }; $INCONCLUSIVE = $o{inconclusive} ? 1 : 0;
    %Q_FAIL = %{ $o{q_fail} || {} };
    my $mbid = $o{mbid} // 'rel-1';
    my $got;
    no strict 'refs';
    &{"${BR}::_findPlayable"}('player', sub { $got = shift }, $o{artist}, $o{album}, $mbid,
                              undef, '2026', 'Album', $o{artist_mbid}, $o{credit_mbids}, $o{rg});
    my $answered = defined $got ? 1 : 0;   # before any timer fires
    if ($o{release}) { fixtureAnswer(@$_) for ($o{release} eq 'reverse' ? reverse @DEFER : @DEFER) }
    if ($o{fire}) {
        local $main::NOW = $main::NOW + $o{fire};
        for my $t (@TIMERS) { next if $t->[4] || $t->[1] > $main::NOW; $t->[4] = 1; $t->[2]->() }
    }
    my $c = ${"${BR}::cache"};
    return { answered => $answered,
             items    => (ref $got eq 'HASH' ? scalar(@{ $got->{items} || [] }) : -1),
             entry    => $c->{d}{"stream:$mbid"}, ttl => $c->{ttl}{"stream:$mbid"},
             order    => join(', ', map { $_->{_albumid} // '?' } @{ $c->{d}{"stream:$mbid"}{items} || [] }),
             searches => [ @SEARCHES ], lookups => scalar(@{ hostedLog() }) };
}

section('4. _findPlayable — the alias pass, once, and only on a clean miss');
{
    my ($FOUND, $NOMATCH) = do { no strict 'refs'; (&{"${BR}::STREAM_FOUND_TTL"}(), &{"${BR}::STREAM_NOMATCH_TTL"}()) };
    my %osees = ('artist/Oh%20Sees/aliases?mbid=osees-1' =>
                     { name => 'Osees', mbid => 'osees-1', aliases => [ 'Oh Sees', 'Thee Oh Sees', 'OCS' ] });

    my $r = resolve(artist => 'Oh Sees', album => 'Protean Threat', artist_mbid => 'osees-1',
                    catalogue => [ { artist => 'Osees', title => 'Protean Threat' } ], hosted => \%osees);
    is('a renamed artist is MATCHED', $r->{items}, 1);
    is('...on the second search', scalar(@{ $r->{searches} }), 2);
    ok('...the first searched with no other names, the second with them',
       !defined $r->{searches}[0]{alts} && grep { $_ eq 'osees' } @{ $r->{searches}[1]{alts} || [] });
    is('...one alias lookup, by the artist MBID', $r->{lookups}, 1);
    is('...and the match is cached for the found age', $r->{ttl}, $FOUND);

    $r = resolve(artist => 'Oh Sees', album => 'Protean Threat', artist_mbid => 'osees-1',
                 catalogue => [ { artist => 'Osees', title => 'Protean Threat' } ],
                 hosted => { 'artist/Oh%20Sees/aliases?mbid=osees-1' => { name => 'Oh Sees' } });
    is('CONTROL: with no other names known, the same album is a miss', $r->{items}, 0);

    $r = resolve(artist => 'Dexys Midnight Runners', album => 'LOVE',
                 catalogue => [ { artist => 'Dexys, Kevin Rowland', title => 'LOVE' } ]);
    is('a joint credit matches on the FIRST search', $r->{items}, 1);
    is('...with no second search', scalar(@{ $r->{searches} }), 1);
    is('...and no alias lookup at all', $r->{lookups}, 0);

    $r = resolve(artist => 'Dexys Midnight Runners', album => 'Not A Real Album',
                 catalogue => [ { artist => 'Dexys', title => 'LOVE' } ],
                 hosted => { 'artist/Dexys%20Midnight%20Runners/aliases' =>
                                 { name => 'Dexys Midnight Runners', mbid => 'ccce', aliases => [ 'Dexys' ] } });
    is('a genuine miss is still a miss', $r->{items}, 0);
    is('...after exactly TWO searches — the alias pass never triggers another', scalar(@{ $r->{searches} }), 2);
    ok('...and it is a clean, durable no-match', !$r->{entry}{retry_at} && ($r->{ttl} // 0) == $NOMATCH);

    $r = resolve(artist => 'Solo Name', album => 'Nothing',
                 hosted => { 'artist/Solo%20Name/aliases' => { name => 'Solo Name', mbid => 's1', aliases => [] } });
    is('an artist with no other names is searched ONCE', scalar(@{ $r->{searches} }), 1);
    is('...after one lookup', $r->{lookups}, 1);

    $r = resolve(artist => 'Down Band', album => 'Nothing');
    is('an alias lookup that FAILS: no second search', scalar(@{ $r->{searches} }), 1);
    ok('...and the miss is INCONCLUSIVE, so it is retried on the schedule',
       defined $r->{entry}{retry_at} && ($r->{entry}{tries} // 0) == 1);

    $r = resolve(artist => 'Anyone', album => 'Anything', inconclusive => 1);
    is('a service that could not be asked: no alias lookup', $r->{lookups}, 0);
    ok('...the miss keeps its own retry schedule', defined $r->{entry}{retry_at});

    $r = resolve(artist => 'Various Artists', album => 'A Compilation',
                 artist_mbid => '89ad4ac3-39f7-470e-963a-56509c546377');
    is('a Various Artists credit is never alias-searched', $r->{lookups}, 0);

    resolve(artist => 'Oh Sees', album => 'Protean Threat', artist_mbid => 'osees-1',
            catalogue => [ { artist => 'Osees', title => 'Protean Threat' } ], hosted => \%osees);
    $r = resolve(artist => 'Oh Sees', album => 'Carrion Crawler', artist_mbid => 'osees-1', mbid => 'rel-2',
                 keep_api => 1, catalogue => [ { artist => 'Osees', title => 'Carrion Crawler' } ]);
    is('a second album by the same artist matches', $r->{items}, 1);
    is('...using the CACHED aliases — still one lookup in total', $r->{lookups}, 1);
}

# ===========================================================================
section('4b. _findPlayable — the second pass also searches each name in a joint credit');
{
    # FIELD CASE (2026-10-16, Simon): "Andy Bell & Masal – Common Primitives". MusicBrainz
    # credits Andy Bell (5946e805) & Masal; Qobuz files it under EACH artist, and its
    # search for the joint string never returns it. Live log before the fix:
    #   play-via 'andy bell and masal': no match; retrying with 1 other name(s) for the artist
    #   play-via 'andy bell and masal': no match on any service [alias pass]
    my ($FOUND, $NOMATCH) = do { no strict 'refs'; (&{"${BR}::STREAM_FOUND_TTL"}(), &{"${BR}::STREAM_NOMATCH_TTL"}()) };
    my $CAP = do { no strict 'refs'; &{"${BR}::CREDIT_PARTS_MAX"}() };
    my $seg = do { no strict 'refs'; \&{"${API}::_hostedSeg"} };
    my $abm = 'Andy Bell & Masal';
    my $AB  = 'andy-1';
    my %abAliases = ('artist/' . $seg->($abm) . "/aliases?mbid=$AB" =>
                         { name => 'Andy Bell', mbid => $AB, aliases => [] });
    my @onQobuz = ({ artist => 'Andy Bell', title => 'Common Primitives', id => 'q-cp',
                     found_by => [ 'andy bell', 'masal' ] });
    my $qs = sub { join ' | ', map { $_->{q} } @{ $_[0]{searches} } };

    my $r = resolve(artist => $abm, album => 'Common Primitives', artist_mbid => $AB,
                    catalogue => \@onQobuz, hosted => \%abAliases);
    is('THE FIELD CASE is MATCHED', $r->{items}, 1);
    is('...first the credit, then the credit again (other names known) and each of its names',
       $qs->($r), 'Andy Bell & Masal | Andy Bell & Masal | Andy Bell | Masal');
    is('...the first search carries no names, every second-pass search carries THE other names',
       join(' / ', map { ref $_->{alts} eq 'ARRAY' ? join(',', @{ $_->{alts} }) : '(none)' } @{ $r->{searches} }),
       '(none) / andy bell / andy bell / andy bell');
    is('...one row although BOTH names found it (one row per album id)', $r->{items}, 1);
    is('...cached for the found age', $r->{ttl}, $FOUND);

    $r = resolve(artist => $abm, album => 'Common Primitives', artist_mbid => $AB, hosted => \%abAliases,
                 catalogue => [ { %{ $onQobuz[0] }, found_by => [ 'andy bell and masal', 'andy bell', 'masal' ] } ]);
    is('CONTROL: found by the joint string -> matched on the FIRST search', $r->{items}, 1);
    is('...one search, no lookup, no names searched', scalar(@{ $r->{searches} }) . '/' . $r->{lookups}, '1/0');

    $r = resolve(artist => $abm, album => 'Common Primitives', artist_mbid => $AB, catalogue => \@onQobuz,
                 hosted => { 'artist/' . $seg->($abm) . "/aliases?mbid=$AB" => { name => $abm } });
    is('no other names known: the names alone are searched, and match', $r->{items}, 1);
    is('...the credit is NOT re-sent (the first pass already had its answer)',
       $qs->($r), 'Andy Bell & Masal | Andy Bell | Masal');

    $r = resolve(artist => $abm, album => 'Common Primitives', artist_mbid => $AB, catalogue => \@onQobuz);
    is('the alias lookup FAILS: the names are still searched, and match', $r->{items}, 1);
    is('...cached for the found age', $r->{ttl}, $FOUND);

    $r = resolve(artist => $abm, album => 'Not On Any Service', artist_mbid => $AB, catalogue => \@onQobuz);
    is('lookup FAILS and the names find nothing: a miss', $r->{items}, 0);
    ok('...that stays INCONCLUSIVE (retried on the schedule), as before the change',
       defined $r->{entry}{retry_at} && ($r->{entry}{tries} // 0) == 1);

    $r = resolve(artist => $abm, album => 'Not On Any Service', artist_mbid => $AB, catalogue => \@onQobuz,
                 hosted => \%abAliases);
    is('a GENUINE miss stays a miss', $r->{items}, 0);
    is('...after one second pass only (1 + 3 searches, no third pass)', scalar(@{ $r->{searches} }), 4);
    ok('...a clean, durable no-match', !$r->{entry}{retry_at} && ($r->{ttl} // 0) == $NOMATCH);

    $r = resolve(artist => $abm, album => 'Common Primitives', artist_mbid => $AB, hosted => \%abAliases,
                 catalogue => [ { artist => 'Andy Bell', title => 'The View From Halfway Down', found_by => [ 'andy bell' ] } ]);
    is('a name search never rescues a different TITLE', $r->{items}, 0);

    $r = resolve(artist => $abm, album => 'Common Primitives', artist_mbid => $AB, hosted => \%abAliases,
                 catalogue => [ { artist => 'The Masal Orchestra', title => 'Common Primitives', found_by => [ 'masal' ] } ]);
    is('...nor another act that a name search turns up (gated on the FULL credit)', $r->{items}, 0);

    $r = resolve(artist => $abm, album => 'Common Primitives', artist_mbid => $AB, catalogue => \@onQobuz,
                 hosted => \%abAliases, q_fail => { 'masal' => 1 });
    is('one name\'s search fails, the other finds it: MATCHED', $r->{items}, 1);

    $r = resolve(artist => $abm, album => 'Not On Any Service', artist_mbid => $AB, catalogue => \@onQobuz,
                 hosted => \%abAliases, q_fail => { 'masal' => 1 });
    ok('one name\'s search fails, nothing found: INCONCLUSIVE, not a durable miss',
       defined $r->{entry}{retry_at} && ($r->{entry}{tries} // 0) == 1);

    $r = resolve(artist => $abm, album => 'Not On Any Service', artist_mbid => $AB, catalogue => \@onQobuz,
                 hosted => \%abAliases, q_fail => { 'masal' => 'refused' });
    is('a Spotify REFUSAL among the names keeps its tag (the attempt is given back)', $r->{entry}{free}, 1);

    # THE PER-SERVICE TIMEOUT (code review 2026-10-21): one name's search never answers
    # and the 8s timer settles the service. It used to settle it as inconclusive with
    # nothing, dropping the match the other name had already found.
    my $SVC_T = do { no strict 'refs'; &{"${BR}::STREAM_SVC_TIMEOUT"}() };
    my @byBell = ({ %{ $onQobuz[0] }, found_by => [ 'andy bell' ] });
    $r = resolve(artist => $abm, album => 'Common Primitives', artist_mbid => $AB, catalogue => \@byBell,
                 hosted => \%abAliases, q_fail => { 'masal' => 'hang' });
    is('CONTROL: one name\'s search hangs -> the service is still pending before its timer', $r->{answered}, 0);
    $r = resolve(artist => $abm, album => 'Common Primitives', artist_mbid => $AB, catalogue => \@byBell,
                 hosted => \%abAliases, q_fail => { 'masal' => 'hang' }, fire => $SVC_T + 1);
    is('...the TIMEOUT keeps the match the other name found: MATCHED', $r->{items}, 1);
    is('...cached for the found age, not as an inconclusive miss', $r->{ttl}, $FOUND);
    $r = resolve(artist => $abm, album => 'Not On Any Service', artist_mbid => $AB, catalogue => \@byBell,
                 hosted => \%abAliases, q_fail => { 'masal' => 'hang' }, fire => $SVC_T + 1);
    ok('a hang with nothing found: INCONCLUSIVE (the unanswered search), not a clean miss',
       $r->{items} == 0 && defined $r->{entry}{retry_at} && ($r->{entry}{tries} // 0) == 1);
    $r = resolve(artist => $abm, album => 'Not On Any Service', artist_mbid => $AB, catalogue => \@byBell,
                 hosted => \%abAliases, q_fail => { 'andy bell' => 'refused', 'masal' => 'hang' },
                 fire => $SVC_T + 1);
    is('a refusal then a hang: the timeout keeps the refused tag (the attempt is given back)',
       $r->{entry}{free}, 1);

    # THE UNION'S ORDER (code review 2026-10-21): two editions, each found by one name.
    # The first row is the primary and the cached one; it must follow the QUERY order,
    # not whichever answer happened to arrive first.
    my @editions = ({ artist => 'Andy Bell', title => 'Common Primitives', id => 'HIRES', found_by => [ 'andy bell' ] },
                    { artist => 'Andy Bell & Masal', title => 'Common Primitives', id => 'CD', found_by => [ 'masal' ] });
    my %held = ('andy bell' => 'defer', 'masal' => 'defer');
    $r = resolve(artist => $abm, album => 'Common Primitives', artist_mbid => $AB, catalogue => \@editions,
                 hosted => \%abAliases, q_fail => \%held, release => 'order');
    is('two editions, answers in query order: query order', $r->{order}, 'HIRES, CD');
    $r = resolve(artist => $abm, album => 'Common Primitives', artist_mbid => $AB, catalogue => \@editions,
                 hosted => \%abAliases, q_fail => \%held, release => 'reverse');
    is('...answers arriving the OTHER way round: still query order', $r->{order}, 'HIRES, CD');

    # THE OTHER NAMES REACH THE ADAPTERS in a pass of several queries: the credit's
    # renamed artist is only matched through them (the content check above, as behaviour).
    my $ohm = 'Oh Sees & Masal';
    my %ohAliases = ('artist/' . $seg->($ohm) . '/aliases?mbid=oh-1' => { name => 'Osees', mbid => 'oh-1', aliases => [] });
    $r = resolve(artist => $ohm, album => 'Protean Threat', artist_mbid => 'oh-1', hosted => \%ohAliases,
                 catalogue => [ { artist => 'Osees', title => 'Protean Threat', id => 'os', found_by => [ 'oh sees and masal' ] } ]);
    is('a renamed artist in a joint credit: MATCHED through the other names, in a pass with parts',
       $r->{items} . ' / ' . $qs->($r), '1 / Oh Sees & Masal | Oh Sees & Masal | Oh Sees | Masal');

    $r = resolve(artist => $abm, album => 'Common Primitives', artist_mbid => $AB, hosted => \%abAliases,
                 catalogue => [ { %{ $onQobuz[0] }, found_by => [ 'masal' ] } ],
                 q_fail => { 'andy bell and masal' => 'die_after' });
    is('a search that answers and THEN dies counts once (the last name still decides)', $r->{items}, 1);

    $r = resolve(artist => 'Alpha One & Bravo Two & Charlie Three & Delta Four & Echo Five', album => 'X Album',
                 hosted => {});
    is("at most $CAP names are searched (1 + $CAP searches)", scalar(@{ $r->{searches} }), 1 + $CAP);

    # Not "& X": the splitter reads a bare "x" as a separator ("A x B"), so that
    # credit never yields a one-letter part and would test nothing.
    $r = resolve(artist => 'Andy Bell & Q', album => 'Nothing Here', hosted => {});
    is('a one-letter part is not searched on its own', $qs->($r), 'Andy Bell & Q | Andy Bell');

    $r = resolve(artist => 'Belle and Sebastian', album => 'Nothing Here', hosted => {});
    is('a band name with a bare "and" is NOT split (one search, no second pass)', $qs->($r), 'Belle and Sebastian');

    $r = resolve(artist => 'Various Artists & Someone', album => 'A Compilation', hosted => {},
                 artist_mbid => '89ad4ac3-39f7-470e-963a-56509c546377');
    is('a Various Artists credit is never split', scalar(@{ $r->{searches} }), 1);

    my $bjork = "Bj\x{f6}rk"; utf8::upgrade($bjork);
    $r = resolve(artist => "$bjork & Masal", album => 'Nothing Here', hosted => {}, enc => 'bytes');
    my $bq = $r->{searches}[1]{q} // '';
    ok('a BYTES service gets each name as octets', !utf8::is_utf8($bq) && $bq eq "Bj\xc3\xb6rk");
    $r = resolve(artist => "$bjork & Masal", album => 'Nothing Here', hosted => {}, enc => 'chars');
    $bq = $r->{searches}[1]{q} // '';
    ok('...and a CHARS service as characters', utf8::is_utf8($bq) && $bq eq $bjork);
}

section('4c. a band is ONE artist: the credit\'s MBID count decides the split (code review 2026-10-21)');
{
    my $qs = sub { join ' | ', map { $_->{q} } @{ $_[0]{searches} } };
    my $r = resolve(artist => 'Mumford & Sons', album => 'Rushmere', hosted => {}, credit_mbids => [ 'mumford-1' ]);
    is('"Mumford & Sons", ONE MBID, clean miss: one search, nothing split', $qs->($r), 'Mumford & Sons');
    $r = resolve(artist => 'Earth, Wind & Fire', album => 'Rushmere', hosted => {}, credit_mbids => [ 'ewf-1' ],
                 catalogue => [ { artist => 'Fire', title => 'Rushmere', id => 'f1', found_by => [ 'fire' ] } ]);
    is('"Earth, Wind & Fire", ONE MBID: another act "Fire" is never searched, so never matched',
       $r->{items} . ' / ' . $qs->($r), '0 / Earth, Wind & Fire');
    $r = resolve(artist => 'Andy Bell & Masal', album => 'Common Primitives', hosted => {},
                 credit_mbids => [ 'andy-1', 'masal-1' ],
                 catalogue => [ { artist => 'Andy Bell', title => 'Common Primitives', id => 'q-cp', found_by => [ 'masal' ] } ]);
    is('"Andy Bell & Masal", TWO MBIDs: the names are searched and it MATCHES',
       $r->{items} . ' / ' . $qs->($r), '1 / Andy Bell & Masal | Andy Bell | Masal');
    $r = resolve(artist => 'Mumford & Sons', album => 'Rushmere', hosted => {});
    is('CONTROL: no MBID list passed -> the string split stands, as before', $qs->($r), 'Mumford & Sons | Mumford | Sons');
    $r = resolve(artist => 'Mumford & Sons', album => 'Rushmere', hosted => {}, credit_mbids => [ '', undef ]);
    is('...and a list with no real MBID in it reads as not known', $qs->($r), 'Mumford & Sons | Mumford | Sons');

    no strict 'refs';
    my $CM = \&{"${BR}::_creditMbids"};
    use strict 'refs';
    my $j = sub { my $l = $_[0]; ref $l eq 'ARRAY' ? join(',', @$l) : '(undef)' };
    is('_creditMbids: a For You / All Releases rel answers its own artist_mbids',
       $j->($CM->({ artist_mbids => [ 'a', 'b' ] })), 'a,b');
    is('...a Trending rel answers credit_mbids, not its one primary artist_mbids',
       $j->($CM->({ artist_mbids => [ 'a' ], credit_mbids => [ 'a', 'b' ] })), 'a,b');
    is('...a Trending rel whose credit is NOT known answers undef, never the primary MBID',
       $j->($CM->({ artist_mbids => [ 'a' ], credit_mbids => undef })), '(undef)');

    # The Trending / People You Follow chain: stats row -> aggregate -> rel.
    no strict 'refs';
    my $parse = \&{"${API}::_parseTopReleaseGroups"};
    my $agg   = \&{"${BR}::_aggregateAlbums"};
    my $tRel  = \&{"${BR}::_trendingAlbumRel"};
    use strict 'refs';
    my $rows = $parse->({ payload => { release_groups => [
        { release_group_name => 'Common Primitives', release_group_mbid => 'RG-1', artist_name => 'Andy Bell & Masal',
          artist_mbids => [ 'ANDY-1', 'MASAL-1' ], listen_count => 3 },
        { release_group_name => 'Wild Ones', release_group_mbid => 'RG-2', artist_name => 'Blank & Jones',
          artist_mbids => [ 'BJ-1' ], listen_count => 2 },
        { release_group_name => 'Unmapped', artist_name => 'X & Y', listen_count => 1 } ] } });
    is('the stats row keeps EVERY credited MBID (lower-cased)', $j->($rows->[0]{credit_mbids}), 'andy-1,masal-1');
    is('...and its primary artist_mbid is unchanged', $rows->[0]{artist_mbid}, 'andy-1');
    is('...a row with no MBIDs gets an empty list', $j->($rows->[2]{credit_mbids}), '');
    my $data = $agg->([ 'u1', 'u2' ], { u1 => [ $rows->[2] ], u2 => [ @$rows ] });
    my %by = map { ($_->{title} => $_) } @$data;
    is('the aggregate carries the credit', $j->($by{'Common Primitives'}{credit_mbids}), 'andy-1,masal-1');
    is('...an empty list is NOT carried (not known)', $j->($by{'Unmapped'}{credit_mbids}), '(undef)');
    my $rel = $tRel->($by{'Common Primitives'});
    is('the Trending rel: artist_mbids stays the ONE primary (the blocked-artist filter reads it)',
       $j->($rel->{artist_mbids}), 'andy-1');
    is('...and credit_mbids holds the whole credit', $j->($CM->($rel)), 'andy-1,masal-1');
    is('...Blank & Jones: one MBID, so one artist', scalar(@{ $CM->($tRel->($by{'Wild Ones'})) }), 1);
    is('...a credit not known stays not known on the rel', $j->($CM->($tRel->($by{'Unmapped'}))), '(undef)');

    # MuSpy rows name ONE artist, the one followed: one name, one MBID (code review
    # 2026-10-23: the _creditMbids comment said they carry the whole credit). One MBID
    # means no name search, which is right only while the name is that one artist's.
    no strict 'refs';
    my $muspy = \&{"${API}::_parseMuSpy"};
    use strict 'refs';
    my $mrows = $muspy->(bless { c => '[{"artist":{"name":"Andy Bell","mbid":"ANDY-1"},'
                                    . '"name":"Common Primitives","mbid":"RG-1","type":"Album",'
                                    . '"date":"2026-10-09"}]' }, 'T::Resp');
    is('a MuSpy row carries the followed artist\'s ONE MBID', $j->($CM->($mrows->[0])), 'ANDY-1');
    is('...under that one artist\'s name, not a joint credit', $mrows->[0]{artist_credit_name}, 'Andy Bell');
}
{ package T::Resp; sub content { $_[0]{c} } }

section('4d. a NAME search\'s match must be the release\'s size (2026-10-22, measured on the live feed)');
{
    my $qs = sub { join ' | ', map { $_->{q} } @{ $_[0]{searches} } };
    my %dls = (artist => 'De La Soul feat. Mos Def & Truth Enola', album => 'Stakes Is High (J Dilla remix)',
               hosted => {}, credit_mbids => [ 'dls', 'md', 'te' ], rg => 'RG-DLS', mbid => 'rel-dls');
    my $album18 = { artist => 'De La Soul', title => 'Stakes Is High', id => 'dz-1996', tracks => 18, found_by => [ 'de la soul' ] };

    my $r = resolve(%dls, tracks => 1, catalogue => [ $album18 ]);
    is('the field case: a 1-track remix single does NOT match the 18-track 1996 album',
       $r->{items} . ' / ' . $qs->($r), '0 / De La Soul feat. Mos Def & Truth Enola | De La Soul | Mos Def | Truth Enola');
    ok('...our count came from the release\'s own tracklist (release group + release)',
       grep { $_ eq 'RG-DLS|rel-dls' } @PEEK);
    $r = resolve(%dls, tracks => undef, catalogue => [ $album18 ]);
    is('CONTROL: the same search with the tracklist NOT known keeps it, as before', $r->{items}, 1);
    $r = resolve(%dls, tracks => 1, catalogue => [ { %$album18, tracks => undef } ]);
    is('...and a candidate whose service gave no count is kept', $r->{items}, 1);
    $r = resolve(%dls, tracks => 1, catalogue => [ { %$album18, tracks => 2 } ]);
    is('...a 2-track single (an extended mix beside the edit) is the same size, kept', $r->{items}, 1);
    $r = resolve(%dls, tracks => 1, catalogue => [ $album18, { %$album18, id => 'dz-rmx', tracks => 1 } ]);
    is('...beside the album, the remix single itself is kept and the album dropped',
       $r->{items} . ' / ' . $r->{order}, '1 / dz-rmx');
    $r = resolve(%dls, tracks => 1, catalogue => [ { %$album18, found_by => undef } ]);
    is('the WHOLE CREDIT\'s own search is never checked: an 18-track answer to it still matches',
       $r->{items} . ' / ' . $qs->($r), '1 / De La Soul feat. Mos Def & Truth Enola');
    $r = resolve(%dls, tracks => 5, catalogue => [ { %$album18, tracks => 4 } ]);
    is('sizes: 5 and 4 are both an EP', $r->{items}, 1);
    $r = resolve(%dls, tracks => 7, catalogue => [ { %$album18, tracks => 6 } ]);
    is('...7 (album) and 6 (EP) are not', $r->{items}, 0);
    $r = resolve(%dls, tracks => 1, catalogue => [ { %$album18, tracks => 18 } ]);
    is('...and a size miss is a clean miss, cached for the no-match age',
       $r->{ttl}, do { no strict 'refs'; &{"${BR}::STREAM_NOMATCH_TTL"}() });

    # One name left, no other names: the second pass is ONE query (once its own @q == 1 path).
    my %one = (artist => 'Andy Bell & Q', album => 'Common Primitives', hosted => {},
               credit_mbids => [ 'andy-1', 'q-1' ], rg => 'RG-CP', mbid => 'rel-cp');
    $r = resolve(%one, tracks => 5,
                 catalogue => [ { artist => 'Andy Bell', title => 'Common Primitives', id => 'q-a', tracks => 12, found_by => [ 'andy bell' ] } ]);
    is('a second pass of ONE name search is checked too (the single-query path)',
       $r->{items} . ' / ' . $qs->($r), '0 / Andy Bell & Q | Andy Bell');
    $r = resolve(%one, tracks => 5,
                 catalogue => [ { artist => 'Andy Bell', title => 'Common Primitives', id => 'q-a', tracks => 5, found_by => [ 'andy bell' ] } ]);
    is('CONTROL: ...and the right size matches there', $r->{items}, 1);
    $r = resolve(artist => 'Andy Bell & Masal', album => 'Common Primitives', hosted => {}, credit_mbids => [ 'a', 'm' ],
                 tracks => 9, catalogue => [ { artist => 'Andy Bell', title => 'Common Primitives', id => 'q-cp', tracks => 9, found_by => [ 'masal' ] } ]);
    is('the field case it was built for still matches (same size)', $r->{items}, 1);

    no strict 'refs';
    my ($cc, $tt, $sc) = map { \&{"${BR}::$_"} } qw(_candTrackCount _tracklistTotal _sizeClass);
    use strict 'refs';
    is('_candTrackCount reads Qobuz tracks_count', $cc->({ tracks_count => 11 }), 11);
    is('...Deezer nb_tracks', $cc->({ nb_tracks => '3' }), 3);
    is('...TIDAL numberOfTracks', $cc->({ numberOfTracks => 7 }), 7);
    is('...Spotify total_tracks', $cc->({ total_tracks => 2 }), 2);
    is('...nothing usable is undef', join(',', map { $cc->($_) // 'u' } ({}, { nb_tracks => 0 }, { tracks_count => 'x' }, undef)), 'u,u,u,u');
    is('_tracklistTotal sums every medium', $tt->({ media => [ { tracks => [1, 2] }, { tracks => [3] } ] }), 3);
    is('...no tracklist is undef', join(',', map { $tt->($_) // 'u' } (undef, {}, { media => [] }, { media => [ { tracks => [] } ] })), 'u,u,u,u');
    is('_sizeClass: 1-3 single, 4-6 EP, 7+ album, none undef',
       join(',', map { $sc->($_) // 'u' } (1, 3, 4, 6, 7, 40, 0, undef)), 'single,single,ep,ep,album,album,u,u');
}

section('4e. ONE answer path: a one-search pass behaves as the old one-query path did (code review 2026-10-22, finding 6)');
{
    my ($FOUND, $NOMATCH, $SVC_T) = do { no strict 'refs';
        (&{"${BR}::STREAM_FOUND_TTL"}(), &{"${BR}::STREAM_NOMATCH_TTL"}(), &{"${BR}::STREAM_SVC_TIMEOUT"}()) };
    # The alias lookup ANSWERS (no other names), so a clean first-pass miss stays clean.
    my %solo = (artist => 'Solo Artist', album => 'Zenith', credit_mbids => [ 'solo-1' ],
                hosted => { 'artist/Solo%20Artist/aliases' => { name => 'Solo Artist', mbid => 'solo-1', aliases => [] } });
    my $r = resolve(%solo, catalogue => [ { artist => 'Solo Artist', title => 'Zenith', id => 'z1' },
                                          { artist => 'Solo Artist', title => 'Zenith', id => 'z1' } ]);
    is('a first pass hands on its answer as the service sent it (a repeated album id kept)',
       $r->{items} . ' / ' . $r->{order}, '2 / z1, z1');
    is('...cached for the found age', $r->{ttl}, $FOUND);
    $r = resolve(%solo, q_fail => { 'solo artist' => 'refused' });
    ok('a first-pass REFUSAL is inconclusive and keeps its tag (the attempt is given back)',
       $r->{items} == 0 && ($r->{entry}{free} // 0) == 1 && scalar(@{ $r->{searches} }) == 1);
    $r = resolve(%solo, q_fail => { 'solo artist' => 'hang' });
    is('a first pass that hangs is still pending before its timer', $r->{answered}, 0);
    $r = resolve(%solo, q_fail => { 'solo artist' => 'hang' }, fire => $SVC_T + 1);
    ok('...and its timeout settles it INCONCLUSIVE, retried on the schedule',
       $r->{items} == 0 && defined $r->{entry}{retry_at} && ($r->{entry}{tries} // 0) == 1);
    $r = resolve(%solo, q_fail => { 'solo artist' => 'die_after' });
    ok('a first pass that answers empty and THEN dies is a clean miss (the answer counts, once)',
       $r->{items} == 0 && !$r->{entry}{retry_at} && ($r->{ttl} // 0) == $NOMATCH);
    $r = resolve(%solo, q_fail => { 'solo artist' => 'undef' });
    ok('a first pass that cannot be asked (undef) is inconclusive',
       $r->{items} == 0 && defined $r->{entry}{retry_at});

    my $fp = grabB('_findPlayable');
    ok('_findPlayable has no separate one-query path any more', $fp !~ /\@q\s*==\s*1/);
    is('...so the size check is applied in ONE place', scalar(() = $fp =~ /\$sizeKeep->\(/g), 1);
}

section('5. the wiring — the halves a driven resolver cannot see');
{
    for my $svc (qw(_searchQobuz _searchBandcamp _searchTidal _searchDeezer _searchSpotify)) {
        my $body = grabB($svc);
        ok("$svc takes the other names and matches through _albumMatchesAlt",
           $body =~ /\$albumRaw, \$alts\) = \@_;/ && $body =~ /_albumMatchesAlt\([^;]*\$alts\)/
           && $body !~ /\b_albumMatches\(/);
    }
    my $fp = grabB('_findPlayable');
    ok('_findPlayable hands the names to every service', $fp =~ /->\{run\}->\([^;]*\$album, \$alts\)/);
    # The chars/octets rule has ONE copy (code review 2026-10-23: it was written out three
    # times). Section 4b drives the album path; these two are not driven, so pin the call.
    my $ft = grabB('_findPlayableTrack');
    my $bc = grabB('_searchBandcampOnly');
    ok('the album, track and Bandcamp searches all spell through _spellQuery, by their adapter\'s query_enc',
       $fp =~ /_spellQuery\(\$_, \$a->\{query_enc\}\)/
       && $ft =~ /_spellQuery\(\$qRaw, \$a->\{query_enc\}\)/
       && $bc =~ /_spellQuery\(\$q, \$bc->\{query_enc\}\)/);
    # "None inline" means ANY utf8 en/decode in these three bodies, whatever the variable is
    # called (code review 2026-10-23: the check used to see only `$q...`, so the old `$spell`
    # closure on `$s` passed). The one legitimate call is the track path encoding its cache
    # key for md5, which is not a query spelling.
    my @inline;
    for my $site (['_findPlayable', $fp], ['_findPlayableTrack', $ft], ['_searchBandcampOnly', $bc]) {
        my ($name, $body) = @$site;
        for my $var ($body =~ /utf8::(?:en|de)code\(\s*(\$\w+)/g) {
            push @inline, "$name $var" unless $name eq '_findPlayableTrack' && $var eq '$key';
        }
    }
    ok('...and none of them spells a string inline' . (@inline ? ' — found: ' . join(', ', @inline) : ''),
       !@inline);
    my @calls = $BSRC =~ /(_findPlayable\(\$client, sub \{.*?\n\s*\}, [^;]*;)/sg;
    is('three _findPlayable call sites', scalar(@calls), 3);
    is('...and every one passes the artist MBID', scalar(grep { /artist_mbid/ } @calls), 3);
    is('...and every one passes the credit\'s MBIDs', scalar(grep { /_creditMbids\(\$rel\)|\{credit_mbids\}[,)]/ } @calls), 3);
    is('...and every one passes the release group, for the size check\'s tracklist',
       scalar(grep { /\{credit_mbids\}\s*,\s*\$a->\{release_group_mbid\}\)|_creditMbids\(\$rel\),\s*\$rel->\{release_group_mbid\}\)/ } @calls), 3);
    my @tags = $BSRC =~ /^\s*\$item->\{_ctype\}[^\n]*\n\s*\$item->\{_ctc\}\s*= _candTrackCount\(\$album\);/mg;
    my @types = $BSRC =~ /^\s*\$item->\{_ctype\}\s*= _candReleaseType\(\$album\);/mg;
    ok('every adapter that tags a type tags the track count beside it (' . scalar(@tags) . ' of ' . scalar(@types) . ')',
       @types >= 4 && @tags == @types);
}

# ===========================================================================
print "\n" . ('=' x 78) . "\n$p passed, $f failed.\n";
exit($f ? 1 : 0);
