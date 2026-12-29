package Plugins::ListenBrainzFreshReleases::DSTM;

# Don't Stop The Music propagators backed by ListenBrainz. Registers TWO mixers
# (each appears separately in Lyrion's DSTM picker), loaded by
# Plugin::postinitPlugin (mirrors HomeExtras.pm — NOT a separate LMS plugin):
#
#   * ListenBrainz Radio          — seeds from the artist of the track you were
#                                   last playing, asks ListenBrainz's own LB
#                                   Radio for that artist, plays through the list it
#                                   sends, then EVOLVES: the next list is seeded from
#                                   where the music has drifted. This is the
#                                   "follow on from what's playing, then grow"
#                                   behaviour.
#   * ListenBrainz Recommended    — your personalised collaborative-filtering
#                                   recommendations (discovery pool), shuffled.
#
# NB: ListenBrainz's cf-recommendation `artist_type` (similar/raw/top) is ignored
# by the live API (all return the same list), so there's one Recommended mixer,
# not three. Tracks resolve library-FIRST (Browse::_resolveTracks 'first'): an
# owned copy is preferred, otherwise Qobuz/Tidal/Bandcamp. A per-player guard
# ensures no track repeats within a session.

use strict;
use warnings;

use List::Util qw(shuffle);

use Slim::Utils::Log;
use Slim::Utils::Prefs;

use Plugins::ListenBrainzFreshReleases::DB;

my $log   = logger('plugin.listenbrainzfreshreleases');
my $prefs = preferences('plugin.listenbrainzfreshreleases');

# THE STORE, NOT THE LMS CACHE — see the note in API.pm.
my $cache = Plugins::ListenBrainzFreshReleases::DB::store();

# CF recommendations regenerate ~weekly; cache the resolved name-pool a day.
use constant RECS_TTL => 24 * 3600;

# Diversity controls for Recommended: at most this many tracks from one artist per
# top-up, and don't reuse an artist until this many others have been served (a
# per-player FIFO cooldown), so successive top-ups rotate artists instead of repeating.
use constant MAX_PER_ARTIST => 1;
use constant ARTIST_COOLDOWN => 24;

# How many similar artists to give LB Radio in one request, when it has none of its own.
use constant RADIO_ARTISTS => 5;

# Cap simultaneous name->MBID lookups when resolving Last.fm artists. The lookup is
# the community API alone since 2026-09-14 (API::getArtistMbidByName — no MusicBrainz
# fallback), and API::_hostedGet sends to it one request at a time, so this no longer
# governs the request rate — it bounds how many lookups sit waiting at once, and
# stops one radio seed monopolising that queue. Cached after the first run.
use constant MBID_RESOLVE_CONCURRENCY => 4;

# Library-FIRST resolution: if the user owns the track, play their copy (better
# quality, free, instant); otherwise stream it. The selection is already varied
# (similar-artist driven), so preferring owned copies is desirable here.
use constant LIB_MODE => 'first';

# Upper bound on the per-session no-repeat set (played track URLs). The set is
# never reset for the life of the session (that's the no-repeat guarantee), so
# cap it FIFO so a very long auto-DJ session can't grow it without limit — evicting
# the OLDEST url first means only tracks played thousands ago can recur.
use constant PLAYED_MAX => 5000;

my $API   = 'Plugins::ListenBrainzFreshReleases::API';
my $DSTMP = 'Slim::Plugin::DontStopTheMusic::Plugin';

# Per-client radio state: { served => { recording_mbid => 1 }, next_seed => mbid,
# list => { tracks => [...], last => url } }.
# served keeps successive top-ups varied; next_seed lets the radio drift when the
# live queue offers no fresh MusicBrainz-tagged seed (e.g. our own streaming adds);
# list is what is left of LB Radio's last answer, and the last track added from it.
my %state;

# ---------------------------------------------------------------------------
# Register the two propagators with the core DSTM plugin (guarded so a disabled
# DSTM is a quiet no-op).
# ---------------------------------------------------------------------------
sub register {
    my ($class) = @_;

    eval { require Slim::Plugin::DontStopTheMusic::Plugin };
    unless ($DSTMP->can('registerHandler')) {
        $log->info("Don't Stop The Music not available; skipping propagator registration");
        return;
    }

    $DSTMP->registerHandler('PLUGIN_LBF_DSTM_RADIO',       \&radio);
    $DSTMP->registerHandler('PLUGIN_LBF_DSTM_RECOMMENDED', \&recommended);
    $log->info("Registered ListenBrainz DSTM propagators (Radio, Recommended)");
}

# ===========================================================================
# Mixer 1 — ListenBrainz Radio (seeded + evolving)
# ===========================================================================
sub radio {
    my ($client, $cb) = @_;
    unless ($client && length($prefs->get('username') // '')) {
        $cb->($client, []);
        return;
    }

    # LB Radio needs a ListenBrainz token; without one, play from Recommended.
    unless (length($prefs->get('token') // '')) {
        $log->info("DSTM radio: no token set, using recommendations");
        _recommendedFill($client, $cb);
        return;
    }

    my $ask = sub { _newRadio($client, $cb) };
    if (_listIsPlaying($client)) { _playFromList($client, $cb, $ask); }
    else                         { $ask->(); }
}

# Is the queue still ending with the last track we added from LB Radio's list?
# If not, something else has been put on.
sub _listIsPlaying {
    my ($client) = @_;
    my $last = ($state{$client->id}{list} || {})->{last};
    my $pl   = eval { Slim::Player::Playlist::playList($client) };
    return 0 unless defined $last && ref $pl eq 'ARRAY' && @$pl;
    return (_queueUrl($pl->[-1]) // '') eq $last ? 1 : 0;
}

# Start a new radio from the artist of the track playing.
sub _newRadio {
    my ($client, $cb) = @_;
    my $cid = $client->id;
    my ($seedMbid, $seedName) = _seedArtist($client);

    # Fallback used ONLY when the current track gives us no usable artist at all:
    # drift from the last batch's artist if we have one, else recommendations.
    # The current track must always take precedence over this (see below) so that
    # playing a brand-new album actually reseeds the radio.
    my $drift = sub {
        if (my $ns = $state{$cid}{next_seed}) {
            $log->info("DSTM radio: drifting from $ns");
            _radioFromArtist($client, $cb, $ns);
        }
        else {
            $log->info("DSTM radio: no seed, using recommendations");
            _recommendedFill($client, $cb);
        }
    };

    # 1. The current/last-played track has a MusicBrainz artist MBID → seed from it.
    if ($seedMbid) {
        _radioFromArtist($client, $cb, $seedMbid, $seedName);
        return;
    }

    # 2. It's a streaming track (no MBID) but we know its artist NAME → resolve the
    #    name to an MBID and seed from THAT. This MUST take precedence over the
    #    drift seed: otherwise playing a new streaming album never reseeds the radio
    #    — it'd keep following the leftover drift artist from a previous session
    #    (the "tracks didn't suit the seed" bug). Drift is only the fallback if the
    #    name can't be resolved.
    if (length($seedName // '')) {
        $log->info("DSTM radio: no seed MBID; resolving artist '$seedName'");
        $API->getArtistMbidByName($seedName,
            sub {
                my $mbid = shift;
                if ($mbid) { _radioFromArtist($client, $cb, $mbid, $seedName); }
                else {
                    $log->info("DSTM radio: '$seedName' unresolved; drift/recommendations");
                    $drift->();
                }
            },
            sub { $drift->() },
        );
        return;
    }

    # 3. No artist info on the current track at all → drift, else recommendations.
    $drift->();
}

# Radio for one artist. LB Radio first; when it knows nobody similar, take similar artists
# from the community API, then from Last.fm, and ask LB Radio for those. Recommended is last.
sub _radioFromArtist {
    my ($client, $cb, $seed, $seedName) = @_;

    $log->info("DSTM radio: seed artist $seed" . (length($seedName // '') ? " ($seedName)" : ''));
    my $viaNames = sub {
        _radioViaNames($client, $cb, $seedName,
            sub {
                _radioViaNames($client, $cb, $seedName,
                    sub { _recommendedFill($client, $cb) }, 'lastfm');
            }, 'hosted');
    };
    $API->getLbRadio([$seed],
        sub {
            my $tracks = shift;
            # Nothing but the artist's own tracks, joint ones included, is not a radio.
            my $others = grep { my $t = $_; !grep { $_ eq $seed } @{ $t->{artist_mbids} } } @$tracks;
            unless ($others) {
                $log->info("DSTM radio: LB Radio has no similar artists for $seed");
                $viaNames->();
                return;
            }
            _playLbRadio($client, $cb, $tracks);
        },
        $viaNames,
    );
}

# Keep LB Radio's list for this player, without the tracks it has already had, and start on it.
sub _playLbRadio {
    my ($client, $cb, $tracks) = @_;
    my $st = $state{$client->id} ||= {};
    $st->{list} = { tracks => [ grep { !$st->{served}{ $_->{recording_mbid} } } @$tracks ] };
    _playFromList($client, $cb, sub {
        $log->info("DSTM radio: nothing in the list can be played, using recommendations");
        _recommendedFill($client, $cb);
    });
}

# Add the next tracks of the kept list, in LB Radio's order. When none of them can be
# played, take the ones after. $usedUp is called when the list has no more.
sub _playFromList {
    my ($client, $cb, $usedUp) = @_;
    my $st   = $state{$client->id};
    my $list = $st->{list};
    my @next = splice(@{ $list->{tracks} }, 0, _batch());
    unless (@next) { $usedUp->(); return; }

    $st->{served}{ $_->{recording_mbid} } = 1 for @next;
    my @artists = grep { $_ } map { $_->{artist_mbids}[0] } @next;
    $st->{next_seed} = (shuffle @artists)[0] if @artists;

    _matchTracks($client, \@next, 'radio', sub {
        my ($urls, $timedOut) = @_;
        # Out of time means the services are not answering, so more tracks would not help.
        if (!@$urls && !$timedOut) { _playFromList($client, $cb, $usedUp); return; }
        $list->{last} = $urls->[-1] if @$urls;
        $log->info("DSTM radio: " . scalar(@{ $list->{tracks} }) . " track(s) left in the list");
        $cb->($client, $urls);
    });
}

# Name-based similar-artist fallback for the radio. Needs the seed's NAME;
# resolves the returned artist names to MBIDs (bounded, parallel) and asks LB Radio
# for the closest RADIO_ARTISTS of them. Nothing usable → $orig->().
#
# $src selects the source and is the whole difference between the two rungs:
#   'hosted' — the hosted LMS-community API. NO KEY NEEDED, and every entry it
#              returns carries an MBID, so _resolveArtistMbids below short-
#              circuits on the inline id and makes ZERO MusicBrainz lookups.
#   'lastfm' — Last.fm, gated on the built-in key being in use (API::lastfmKey;
#              off only if it has been stopped). Names with spotty mbids, so the
#              misses cost one throttled MB lookup each.
# Split out from the old Last.fm-only _radioViaLastfm; everything after the fetch
# is shared, because both sources deliberately return the same
# { name, artist_mbid, score } shape.
sub _radioViaNames {
    my ($client, $cb, $seedName, $orig, $src) = @_;
    $src ||= 'lastfm';

    unless (length($seedName // '')) { $orig->(); return; }
    if ($src eq 'lastfm' && !length($API->lastfmKey)) {
        $orig->();
        return;
    }

    my $fetch = $src eq 'hosted'
        ? sub { $API->getSimilarArtistsHosted(@_) }
        : sub { $API->getSimilarArtistsLastfm(@_) };

    $log->info("DSTM radio: trying $src similar artists for '$seedName'");
    $fetch->($seedName,
        sub {
            my $similar = shift // [];
            unless (@$similar) {
                $log->info("DSTM radio: $src had no similar artists for '$seedName'");
                $orig->();
                return;
            }

            my @ranked = sort { ($b->{score} // 0) <=> ($a->{score} // 0) } @$similar;
            @ranked = @ranked[0 .. RADIO_ARTISTS - 1] if @ranked > RADIO_ARTISTS;

            _resolveArtistMbids(\@ranked, sub {
                my $mbids = shift // [];
                unless (@$mbids) {
                    $log->info("DSTM radio: no $src artists resolved to MBIDs");
                    $orig->();
                    return;
                }
                $log->info("DSTM radio: $src gave " . scalar(@$mbids) . " artist MBID(s)");
                $API->getLbRadio($mbids, sub {
                    my $tracks = shift;
                    @$tracks ? _playLbRadio($client, $cb, $tracks) : $orig->();
                }, $orig);
            });
        },
        sub { $orig->() },
    );
}

# Resolve Last.fm similar entries ({ name, artist_mbid }) to artist MBIDs: use the
# inline MBID when present, else a MusicBrainz name→MBID lookup (cached). The MB
# lookups are bounded to MBID_RESOLVE_CONCURRENCY at a time (MB rate limit) via a
# pump; $done gets a de-duplicated arrayref of MBIDs.
sub _resolveArtistMbids {
    my ($list, $done) = @_;
    my @list = @$list;
    unless (@list) { $done->([]); return; }

    my @mbids;
    my $total     = scalar @list;
    my $next      = 0;
    my $active    = 0;
    my $completed = 0;
    my $finished  = 0;

    # The pump calls itself through $pump, so its closure holds its own variable: a
    # cycle Perl never collects, keeping every top-up's list alive. $finish lets go
    # (Browse::_resolveTracks has the full note); declared first so it can.
    my $pump;
    my $finish = sub {
        return if $finished; $finished = 1;
        undef $pump;
        my %seen;
        $done->([ grep { length && !$seen{$_}++ } @mbids ]);
    };

    $pump = sub {
        return if $finished;
        while ($active < MBID_RESOLVE_CONCURRENCY && $next < $total) {
            my $a = $list[$next++];
            $active++;
            my $one = sub {
                my $m = shift;
                push @mbids, lc $m if $m;
                $active--;
                $completed++;
                if ($completed >= $total) { $finish->() }
                elsif ($pump)             { $pump->() }
            };
            # Inline MBID needs no lookup — complete it immediately (still counts
            # against $active so the loop accounts for it before resolving).
            if ($a->{artist_mbid}) { $one->($a->{artist_mbid}); }
            else {
                $API->getArtistMbidByName($a->{name}, $one, sub { $one->(undef) });
            }
        }
    };

    $pump->();
}

# Inspect the currently-playing track (scanning a few back if it has no usable
# metadata) and return (artist_mbid_or_undef, artist_name_or_undef). DSTM only
# fires when the queue is nearly empty, so the current track is effectively the
# tail — this both follows what you're hearing and evolves the queue forward, and
# it's more responsive than tail-seeding if you skip or drop on a new album. Uses
# DSTM's extractor: ($artist, $title, $duration, $id, $mbid, $artist_mbid, $extid).
sub _seedArtist {
    my ($client) = @_;
    return (undef, undef) unless $DSTMP->can('getMixablePropertiesFromTrack');

    my $pl = eval { Slim::Player::Playlist::playList($client) };
    return (undef, undef) unless ref $pl eq 'ARRAY' && @$pl;

    my $idx = eval { Slim::Player::Source::playingSongIndex($client) };
    $idx = $#$pl unless defined $idx && $idx >= 0 && $idx <= $#$pl;

    for my $i (reverse 0 .. $idx) {
        last if $idx - $i > 3;                       # only look back a few tracks
        my $track = $pl->[$i] or next;
        my @p = eval { $DSTMP->getMixablePropertiesFromTrack($client, $track) };
        my ($artist, $artist_mbid) = ($p[0], $p[5]);
        my $haveName = defined $artist && length $artist;
        next unless $haveName || $artist_mbid;       # skip un-usable entries

        # First (most-recent) track with usable info wins — return its MBID (if a
        # valid UUID) and/or its name.
        return (
            ($artist_mbid && $artist_mbid =~ /^[0-9a-f-]{36}$/i) ? lc $artist_mbid : undef,
            $haveName ? $artist : undef,
        );
    }
    return (undef, undef);
}

# ===========================================================================
# Mixer 2 — ListenBrainz Recommended (personalised CF pool, shuffled)
# ===========================================================================
sub recommended {
    my ($client, $cb) = @_;
    unless ($client && length($prefs->get('username') // '')) {
        $cb->($client, []);
        return;
    }
    _recommendedFill($client, $cb);
}

# Build/return the CF recommendation name-pool, then resolve+return a batch.
sub _recommendedFill {
    my ($client, $cb) = @_;

    my $username = $prefs->get('username') // '';
    my $key = 'lbf:dstm:recs:' . $username;

    my $serve = sub {
        my $pool = shift // [];
        _resolveAndReturn($client, $cb, $pool);
    };

    if (my $cached = $cache->get($key)) {
        $serve->($cached);
        return;
    }

    $API->getRecommendations(
        count  => ($prefs->get('dstm_count') || 100),
        onDone => sub {
            my $ids = shift // [];
            unless (@$ids) { $cb->($client, []); return; }
            $API->getRecordingMetadata($ids, sub {
                my $meta = shift // {};
                my @pool;
                for my $mbid (@$ids) {
                    my $m = $meta->{$mbid} or next;
                    push @pool, { recording_mbid => $mbid, artist => $m->{artist}, title => $m->{title} };
                }
                # Only persist a NON-EMPTY pool. getRecordingMetadata is onDone-always
                # (best-effort — a transient metadata outage resolves onDone with {}),
                # so an empty @pool here can be a failure, not a genuine "no recs". Caching
                # it for RECS_TTL(1d) would pin DSTM to zero recommendations for a day (the
                # poisoned-cache class). Serve what we have; let an empty result retry.
                if (@pool) {
                    eval { $cache->set($key, \@pool, RECS_TTL); 1 }
                        or $log->warn("DSTM recs pool cache set failed: $@");
                }
                $log->info("DSTM recommended pool: " . scalar(@pool) . " of " . scalar(@$ids));
                $serve->(\@pool);
            });   # getRecordingMetadata is onDone-always (no onError arg)
        },
        onError => sub { $log->warn("DSTM recs fetch failed: " . (shift // '')); $cb->($client, []); },
    );
}

# Pick fresh candidates from the Recommended pool and return a batch of URLs.
sub _resolveAndReturn {
    my ($client, $cb, $cands) = @_;
    $cands ||= [];

    unless (@$cands) {
        $log->info("DSTM recommended: empty candidate pool");
        $cb->($client, []);
        return;
    }

    my $tryN = _batch() * 3;   # over-fetch: not every candidate resolves to a playable track

    my $cid    = $client->id;
    my $seen   = $state{$cid}{served} ||= {};        # recording_mbids served (variety window)
    my $recent = $state{$cid}{recent} ||= [];        # FIFO of recently-served artists

    my @candidates = _selectCandidates($cands, $seen, $recent, $tryN);
    if (!@candidates) {
        # Pool exhausted (everything served, or all artists on cooldown) → reset.
        %$seen = (); @$recent = ();
        @candidates = _selectCandidates($cands, $seen, $recent, $tryN);
    }

    # Mark attempted recordings + artists served (artists into the FIFO cooldown).
    my %servedArtists;
    for my $c (@candidates) {
        $seen->{ $c->{recording_mbid} } = 1;
        my $a = _artistKey($c);
        $servedArtists{$a} = 1 if $a;
    }
    push @$recent, keys %servedArtists;
    splice(@$recent, 0, scalar(@$recent) - ARTIST_COOLDOWN) if @$recent > ARTIST_COOLDOWN;

    _matchTracks($client, \@candidates, 'recommended', sub { $cb->($client, shift) });
}

# ===========================================================================
# Shared by both mixers
# ===========================================================================

# How many tracks to add per top-up.
sub _batch { return $prefs->get('dstm_batch') || 15 }   # match the init default in Plugin.pm

# The URL of one play queue entry, which LMS holds as a track object or a plain URL.
sub _queueUrl {
    my ($t) = @_;
    my $u = eval { (ref $t && $t->can('url')) ? $t->url : (!ref $t ? $t : undef) };
    return ref $u ? undef : $u;
}

# Match tracks to the library and the streaming services. Calls $done with the URLs
# to add, never one this session has had, and whether the matching ran out of time.
sub _matchTracks {
    my ($client, $tracks, $which, $done) = @_;
    my $batch   = _batch();
    my $cid     = $client->id;
    my $played  = $state{$cid}{played} ||= {};        # track URLs EVER queued this session — never reset
    my $playedQ = $state{$cid}{played_order} ||= [];  # same urls in insertion order, for the FIFO cap

    # Hard no-repeat guard: never return a track URL we've already played this
    # session, nor anything already sitting in the play queue right now.
    my %blocked = %$played;
    my $plist = eval { Slim::Player::Playlist::playList($client) };
    if (ref $plist eq 'ARRAY') {
        for my $t (@$plist) {
            my $u = _queueUrl($t);
            $blocked{$u} = 1 if defined $u;
        }
    }

    Plugins::ListenBrainzFreshReleases::Browse::_resolveTracks($client, $tracks, sub {
        my ($items, $timedOut) = @_[0, 4];
        my @urls;
        for my $it (@{ $items || [] }) {
            last if @urls >= $batch;
            my $u = $it->{url};
            next unless defined $u && !ref $u;
            next if $blocked{$u};        # already played this session or already queued
            $blocked{$u} = 1;            # de-dupe within this batch too
            $played->{$u} = 1;           # remember for the rest of the session
            push @$playedQ, $u;          # track insertion order for the FIFO cap
            push @urls, $u;
        }
        # Bound the never-reset played set FIFO — drop the oldest urls once over the
        # cap so a marathon session can't grow it without limit (an evicted url can
        # only recur after PLAYED_MAX others, so no practical repeat).
        while (@$playedQ > PLAYED_MAX) {
            my $old = shift @$playedQ;
            delete $played->{$old};
        }
        $log->info("DSTM $which: returning " . scalar(@urls) . " track(s) from "
            . scalar(@$tracks) . " candidate(s)");
        $done->(\@urls, $timedOut);
    }, LIB_MODE);
}

# Identity used for per-artist diversity: the normalised artist name (the
# Recommended pool carries no artist MBID).
sub _artistKey {
    my ($c) = @_;
    my $n = lc($c->{artist} // '');
    $n =~ s/^\s+|\s+$//g;
    return length $n ? "n:$n" : undef;
}

# Turn the raw candidate pool into a varied, ordered short-list: drop tracks whose
# recording was already served, prefer artists not on the cooldown FIFO, cap each
# artist to MAX_PER_ARTIST, then round-robin interleave across artists so the
# returned order alternates artists rather than clustering one.
sub _selectCandidates {
    my ($cands, $seen, $recent, $tryN) = @_;

    my %recentSet = map { $_ => 1 } @$recent;

    my %byArtist;
    for my $c (@$cands) {
        next if $seen->{ $c->{recording_mbid} };
        my $a = _artistKey($c) // $c->{recording_mbid};
        push @{ $byArtist{$a} }, $c;
    }
    return () unless %byArtist;

    # Prefer artists not used recently; only fall back to cooled-down ones if that
    # would leave too few artists to stay varied.
    my @artists = keys %byArtist;
    my @fresh   = grep { !$recentSet{$_} } @artists;
    @artists = @fresh if @fresh >= 3;

    # Cap per artist (shuffled within), then shuffle artist order.
    my %queue;
    for my $a (@artists) {
        my @t   = shuffle @{ $byArtist{$a} };
        my $cap = $#t < (MAX_PER_ARTIST - 1) ? $#t : (MAX_PER_ARTIST - 1);
        $queue{$a} = [ @t[0 .. $cap] ];
    }
    my @order = shuffle @artists;

    my @out;
    my $added = 1;
    while ($added && @out < $tryN) {
        $added = 0;
        for my $a (@order) {
            next unless @{ $queue{$a} };
            push @out, shift @{ $queue{$a} };
            $added = 1;
            last if @out >= $tryN;
        }
    }
    return @out;
}

1;
