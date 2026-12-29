package Plugins::ListenBrainzFreshReleases::CoverFetch;

# THE COVER ART ARCHIVE DOWNLOADER (1.0.34). Every coverartarchive.org image the
# image proxy is asked for, and does not already hold, comes here (Plugin.pm
# registers `handler`). It downloads the cover ITSELF, over TLS 1.2, and hands the
# proxy a `file:` url, which the proxy cuts to the size asked and caches, exactly
# as it does for a local cover.
#
# WHY THE PROXY NO LONGER DOWNLOADS IT. LMS's HTTPS reader (Net::HTTPS::NB) waits
# inside a BLOCKING select when a read finds no data, and under TLS 1.3 the session
# tickets arrive before the answer, so the WHOLE SERVER waited out archive.org's
# think time on every cold cover: 0.4-14 s each (Discography's ledger §A3 `THE
# FREEZE IS TLS 1.3`, reproduced with LMS 9.1's own reader). A download forced to
# TLS 1.2 has nothing in front of its answer: the longest read 0.14 s, VERIFIED
# LIVE in Discography 0.56.44 (worst ping 0.22 s while 12 covers downloaded). The
# proxy's own fetch takes no socket options, so the only way to get TLS 1.2 is to
# fetch it here. That freeze is what hung Material on the Monday rollover of
# 2026-10-12, when hundreds of new-week covers were fetched cold at once.
#
# FRONT-500, NOT FRONT-1200 (Simon, 2026-10-14: "500 will suffice and take up less
# space ... happy to let material then resize"). Material asks a plugin row for the
# UNSIZED cover since 6.4.12, so the source size IS what a device downloads and what
# the proxy stores: 75.8 KB mean against 284.9 KB (14 live releases, 2026-09-23).
# Time is the same either way — the cost is archive.org's redirects and wait, not
# bytes (front-500 2.4-8.5 s, front-1200 2.0-5.7 s on the same releases).
#
# ONE DOWNLOAD PER COVER AT A TIME. getImage calls the handler once per device
# request, so two devices, a device and the warm, or the Default skin's two sizes
# (50 and its 2x 100) asking for one cover at once all join ONE download and are
# all answered from it. A file is kept FILE_TTL after it lands, so a size asked a
# moment later is cut from it with no second download.
#
# BOUNDED: every download has a timeout and a watchdog; one retry RETRY_GAP later
# (an archive.org datanode answers a passing 500, and the same cover then loads
# from another), none for a 404; then every waiting request gets the proxy's
# placeholder, which it sends with no-cache, so the cover is asked again next time
# it is drawn (LMS keeps no failure: Slim::Web::ImageProxy::_artworkError stores
# nothing). No request is ever left waiting.
#
# NO THUMBNAIL: THE ORIGINAL, CUT TO SOURCE_SIZE BY LMS (2026-11-24, Simon: "fall
# back to original and resize in LMS if need be"). A 404 for front-500 now asks for
# the cover's ORIGINAL (`/front`, no size) before giving up. archive.org makes the
# sized copies some time after an upload, and since about 2026-11-11 08:00 UTC it
# has made none: every cover uploaded since 404s at 250, 500 and 1200 while the
# original answers 200 (ledger notes `THE ARCHIVE HAS NO THUMBNAILS FOR COVERS
# UPLOADED SINCE 2026-11-11`; this week's feed, 10 of 12). The original (2.0 MB
# mean, 6.3 MB the largest of 12; 1400-3000 px) is cut to SOURCE_SIZE by LMS's own
# resizer, Slim::Utils::ImageResizer: its gdresized daemon when the server runs one
# (the rig does), else in this process. Measured on the rig: 92 ms of CPU for a
# 3000 px original, 53 ms for 1400 px; LMS's longest reply while its own proxy did
# the same, 49-115 ms (idle 26 ms). It MUST be cut here, not handed over whole: the
# proxy returns an unsized request's file UNTOUCHED (GDResizer::resize, "no
# width/height ... return original image"), and Material asks a plugin row for the
# unsized cover, so every tile would download the original. Cut once, the file is
# the SOURCE_SIZE cover the thumbnail would have been and everything after it is
# unchanged. FITTED AS THE ARCHIVE FITS IT, NEVER PADDED (code review 2026-11-24):
# the archive's front-500 fits the LONGER side to 500 and is never padded (1280x720
# -> 500x281, 1820x1836 -> 496x500, 697x700 -> 498x500, measured). So the
# original's size is read first (GDResizer->getSize) and it is cut by WIDTH (`_o`)
# to the width that fits it inside SOURCE_SIZE x SOURCE_SIZE: a portrait 3024x4032
# -> 375x500. Never `_m`: it resizes with Image::Scale's keep_aspect, which pads a
# non-square original out to the full square in BLACK (its default bgcolor; the
# `.jpg` keeps GDResizer's Bug 17140 PNG switch off); 4 of 40 originals uploaded
# since 2026-11-11 are not square (two 4:3 phone photos). Never a bare `500x500_o`
# either (1.0.50): `_o` fixes only the width, so a portrait came out taller than
# 500, and its no-upscale guard needs BOTH sides under the box, so a 400x800 one
# was enlarged to 500x1000. An original already inside the box keeps its size (cut
# to JPEG at that size); one whose size cannot be read is cut 500 wide.
# THE SIZE THAT IS FITTED IS THE ONE DISPLAYED: a JPEG whose EXIF says it is turned a
# quarter (orientation 5-8) is turned by the resizer while it is cut (Image::Scale), so
# its height is fitted, not its stored width (1.0.55). TOO LARGE TO CUT IS REFUSED
# (1.0.55): the original is whatever the uploader sent and the resizer decodes it
# whole, 4 bytes a pixel for anything but a JPEG (which is scaled down as it is
# decoded). Over MAX_PIXELS, or MAX_JPEG_PIXELS for a JPEG, the cover is the placeholder and
# is not asked for again for REFUSED_TTL, so a page that draws it does not download it
# each time. None of 76 no-thumbnail covers measured 2026-11-25 is over (largest 4096 px).
# The resizer's copy is written under a key of our own in the
# proxy's cache and removed as soon as it is read. A 404 for the ORIGINAL is the
# archive having no cover: the placeholder at once, no retry.
#
# A DEVICE NEVER WAITS FOR AN ORIGINAL, AND AT MOST HOLD_MAX DEVICES WAIT AT ALL
# (1.0.53, Simon 2026-11-24: "agreed" to both; the cap is Discography's HOLD_MAX,
# 0.56.67). A browser keeps about six connections to one server and Material's own
# requests (taps, Play, the status poll) share them: a held request is one of the
# six, and a cover that is slow or failing (live 2026-10-16: 37.2 s; a hang could
# be 150 s) held one on every draw. So a device request is held only while its
# THUMBNAIL is being tried, for at most HOLD_SECS (below), and at most HOLD_MAX of them
# across all covers; past
# that it gets the placeholder at once ('', which LMS never caches) while its cover
# still downloads, and the cover is put into the image proxy's own cache when it
# lands (_fillCache), so the next draw shows it. A thumbnail 404 answers the devices
# waiting on that cover the same way before the original is asked for (2.0 MB,
# ~4.5 s): they see the placeholder, then the real cover on the next draw.
# - THE PROXY'S KEY for a cover is the request path as it was asked: the url the
#   handler was given, then `/image<ext>` (proxiedImage; unsized, as Material asks).
#   So each request's own url is remembered (`ahead`), and the bytes are written
#   under the key that next draw will use (Slim::Web::ImageProxy::Cache, the cache
#   LMS's own proxy reads and writes; one entry, 30 days, as its own).
# - THE WARM IS NOT A DEVICE. Browse::_coverLaunch asks each cover through the
#   server's own proxy over 127.0.0.1, so its request looks exactly like a device's
#   here. Answered '' by the cap, its check finds no proxy entry and records a miss
#   for a day (`lbf:imgmiss:`). So the warm announces each request first (warmDue)
#   and the handler treats the next request for that cover as the warm's: never
#   capped, never answered early, always waiting for its cover. A token left over
#   (its request never came) expires in WARM_DUE_TTL; a device taking it is merely
#   waited for like the warm's, the old behaviour. The cover's warm request then
#   comes after it, with no token left: for WARM_GRACE after a token is spent ONE
#   more request for that cover is the warm's too (1.0.55), or the warm's own would be
#   refused and hold its cover a day.
# - BACKGROUND DOWNLOADS ARE BOUNDED: BG_MAX at once, the rest queued in order
#   (BG_QUEUE_MAX, newest dropped; a queued one not asked for again within BG_STALE
#   is not started). Without it, a page of cold covers answered at once would start
#   EVERY download together (up to the page's number of originals, 17.6 MB the
#   largest of 76). A download somebody is waiting on starts at once whatever the
#   queue; one whose devices were all answered early (a thumbnail 404, HOLD_SECS) is
#   nobody's, and its next request (its original, its retry) goes into the background
#   with the rest (_continue, 1.0.55): before, it stayed outside the limit, and a
#   scroll of no-thumbnail covers ran 20 at once.
# - NO DEVICE IS HELD LONGER THAN HOLD_SECS (1.0.56, Simon 2026-11-25: "yes"). A hung
#   cover kept both hold slots for its whole first try (33 s of the 37.2 s live
#   2026-10-16; FETCH_TIMEOUT 30 s, WATCHDOG 150 s at worst), so every other cold
#   cover was a placeholder meanwhile. At HOLD_SECS the device gets the placeholder,
#   the download carries on, and the cover is in the proxy's cache for the next draw
#   (_holdOver). Real covers have taken 2.0-2.5 s live, 8.5 s the worst of 14 measured.
#   The try in flight is then nobody's but still running ('released'): RELEASED_MAX
#   bounds those and the held ones together, or a stalled archive would gain two
#   downloads every HOLD_SECS; past it a device gets the placeholder at once, its
#   cover queued in the background. Nothing is released while the archive answers, so
#   browsing is not affected. The warm is never released.
#
# A SIZED REQUEST IS CUT FROM THE UNSIZED COVER THE PROXY ALREADY HOLDS (1.0.54,
# Simon 2026-11-24: "agreed"). The proxy's cache is keyed by the whole request path,
# size included, and the cover goes in only UNSIZED (the warm's, and _fillCache's,
# both as Material asks). A sized request (the Default web skin's `_100x100_o`) for
# a cover with no thumbnail therefore got the placeholder at its 404 on EVERY draw
# more than FILE_TTL after the last (live 2026-11-24: placeholder, again 150 s
# later, the cover only 30 s after that). So a sized request first looks for the
# unsized entry (_fromCache): found, it is kept as our file FILE_TTL as a download
# would be, and LMS cuts the size from that, with no download and no request held.
# An unsized request never looks: it is only handed to us when that very entry
# is missing.
#
# NOT PORTED from Discography: its queue, page order and 05:00 run (LBF's own warm
# in Browse.pm decides what is fetched and when), and its Discogs step.

use strict;
use warnings;

use Digest::MD5 qw(md5_hex);
use File::Spec ();
use Time::HiRes ();

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Scalar::Util ();

my $log = logger('plugin.listenbrainzfreshreleases');

# The archive size every cover is downloaded at, whatever size was asked.
use constant SOURCE_SIZE => 500;

# One download: TLS 1.2 (the header), the proxy's own 30 s timeout, one retry, and
# a watchdog for a download that never calls back.
use constant TLS_VERSION   => 'TLSv1_2';
use constant FETCH_TIMEOUT => 30;
use constant RETRY_GAP     => 2;
use constant WATCHDOG      => 150;
use constant ACCEPT_TYPES  => 'image/jpeg,image/png;q=0.9';

# The downloaded cover is kept FILE_TTL seconds in the server's cache folder, for
# the sizes cut from it and any device asking meanwhile, then deleted.
use constant FILE_DIR => 'ListenBrainzFreshReleasesCovers';
use constant FILE_TTL => 120;

# An original being cut to SOURCE_SIZE: its key in the proxy's cache (the daemon
# writes there for a key that starts `imageproxy`, gdresized.pl), and how long the
# resizer may take before the waiters get the placeholder (the daemon falls back to
# resizing in-process after its own socket timeout, so this is a last resort).
use constant SHRINK_KEY      => 'imageproxy/lbf-cover-shrink/';
use constant SHRINK_WATCHDOG => 60;
# The daemon may write its entry again after we removed it (its own socket timeout
# is 15 s, LMS's fallback answers us first); removed once more this much later.
use constant SHRINK_LATE     => 90;

# Device requests held at once (the header), background downloads at once and how
# many may queue behind them, how old a queued one may get, and how long an
# announced warm request is waited for.
use constant HOLD_MAX     => 2;
use constant BG_MAX       => 4;
use constant BG_QUEUE_MAX => 200;
use constant BG_STALE     => 600;
use constant WARM_DUE_TTL  => 60;
use constant WARM_GRACE    => 1;    # a second request counts as the warm's this long
# How long one device request is held, whatever its cover is doing (the header), and
# how many held and released downloads there may be together.
use constant HOLD_SECS     => 10;
use constant RELEASED_MAX  => 4;
# Largest original cut: pixels (4 bytes each decoded: 100 MB), and a JPEG's (scaled
# down while it is decoded); how long one refused is remembered and how many are.
use constant MAX_PIXELS      => 25_000_000;
use constant MAX_JPEG_PIXELS => 100_000_000;
use constant REFUSED_TTL     => 86400;
use constant REFUSED_KEYS    => 500;
use constant WARM_DUE_KEYS => 200;   # announcements kept before the expired are swept

# Downloads in flight or queued: source url => { src, waiters => [ [ $cb, kind, url ],
# ... ], attempts, ahead => { url => 1 }, started, queued, bg, ... }. kind = 'device'
# or 'warm'; ahead = urls answered with the placeholder whose cover we still owe the
# proxy's cache; bg = a background download (nobody waited when it started); released =
# its devices were answered while its try was in flight (HOLD_SECS), and nobody waits.
my %fetching;
my @bgQueue;            # [ job, queued at ] - background downloads not started yet
my $bgRunning = 0;      # background downloads in flight
my $bgPumping = 0;      # re-entrancy guard on _bgNext
my %warmDue;            # source url => [ expiry, ... ], announced warm requests
my %warmSpent;          # source url => until when one more request is the warm's too
my %refused;            # source url => until when its original is known too large

sub _dbg {
    my $f = Plugins::ListenBrainzFreshReleases::Plugin->can('dbg') or return;
    $f->(@_);
    return;
}

# For the suite: the downloads in flight, { source url => waiters }.
sub _snapshot { return { map { ($_ => scalar @{ $fetching{$_}{waiters} }) } keys %fetching } }

# For the suite: forget everything.
sub _reset { %fetching = (); @bgQueue = (); $bgRunning = 0; $bgPumping = 0; %warmDue = (); %warmSpent = (); %refused = (); return }

# For the suite: the state of the cap and the background queue.
sub _state {
    return { held => _heldDevices(), released => _releasedJobs(), running => $bgRunning, queued => scalar @bgQueue,
             due => scalar keys %warmDue, spent => scalar keys %warmSpent,
             refused => scalar keys %refused };
}

# ---------------------------------------------------------------------------
# What Plugin.pm calls.

# The url the cover is downloaded from: any archive size rewritten to SOURCE_SIZE.
# The extension is captured and put back, so `coverArtUrl`'s `/front-250.jpg` and
# an extensionless `/front-250` both work (an end-anchored pattern without it once
# silently stopped matching, 0.9.188). A path that is not `/front-<n>` is left as
# it is.
sub sourceUrl {
    my ($url) = @_;
    (my $u = $url // '') =~ s{/front-\d+(\.\w+)?$}{'/front-' . SOURCE_SIZE . ($1 // '')}e;
    return $u;
}

# The same cover's ORIGINAL: `/front-<n>[.ext]` -> `/front` (the archive redirects
# it to the uploaded file, whatever its type). Anything else is returned as it is,
# which the caller reads as "no original to ask for".
sub originalUrl {
    my ($url) = @_;
    (my $u = $url // '') =~ s{/front-\d+(?:\.\w+)?$}{/front};
    return $u;
}

# The image proxy's handler for coverartarchive.org, reached only when its cache
# does not hold the size asked. A `file:` url at once for a cover downloaded a
# moment ago, or (a sized request) for the unsized cover the proxy's cache holds;
# otherwise holds the request (undef: LMS 9.0+ waits for $cb) and joins or starts
# the download. Every size is cut from the one file; $spec only says whether a size
# was asked.
sub handler {
    my ($url, $spec, $cb) = @_;
    my $src = sourceUrl($url);
    # Not an http(s) url: the proxy's own 404 placeholder.
    return '' unless $src =~ m{^https?://}i;

    if (my $path = _heldFile($src)) {
        my $file = _fileUrl($path);
        return $file if $file;
    }

    # A size of a cover the proxy's cache holds unsized: cut from that (the header).
    if (_sized($spec)) {
        my $file = _fromCache($url, $src);
        return $file if $file;
    }

    # Its original was too large to cut, not asked for again this day.
    return '' if _refused($src);

    # Called without a callback (an LMS that cannot take an answer later): hand
    # the proxy the url and let it fetch the cover itself, as before 1.0.34.
    return $src unless ref $cb eq 'CODE';

    # THE WARM'S REQUEST IS NOT A DEVICE'S (the header): announced before it was sent.
    my $kind = _takeWarm($src) ? 'warm' : 'device';
    my $job  = $fetching{$src} ||= { src => $src, waiters => [], attempts => 0, ahead => {} };
    # A device past the cap, or whose cover has already gone to its original (the
    # original takes seconds and no device waits for one): the placeholder at once,
    # its cover still fetched and put in the proxy's cache when it lands.
    if ($kind eq 'device' && ($job->{orig} || _heldDevices() >= HOLD_MAX
                              || _heldDevices() + _releasedJobs() >= RELEASED_MAX)) {
        $job->{ahead}{$url} = 1;
        _start($job);
        return '';
    }
    my $w = [ $cb, $kind, $url ];
    push @{ $job->{waiters} }, $w;
    delete $job->{released};                       # somebody waits on it again
    _start($job);
    if ($kind eq 'device') {
        # Weak: the waiters list owns it, so an answered request is let go of at once.
        my ($wj, $ww) = ($job, $w);
        Scalar::Util::weaken($wj);
        Scalar::Util::weaken($ww);
        _later(HOLD_SECS, sub { _holdOver($wj, $ww) if $wj && $ww });
    }
    return undef;
}

# A device request has waited HOLD_SECS: the placeholder now, its cover still downloaded
# and owed to the proxy's cache (the header).
sub _holdOver {
    my ($job, $w) = @_;
    return unless grep { $_ == $w } @{ $job->{waiters} };     # already answered
    $job->{waiters} = [ grep { $_ != $w } @{ $job->{waiters} } ];
    $job->{ahead}{ $w->[2] } = 1;
    # Nobody waits any more and the background does not count it: a try in flight.
    $job->{released} = 1 unless $job->{bg} || @{ $job->{waiters} };
    eval { $w->[0]->(''); 1 } or $log->warn("a cover request could not be answered: $@");
    return;
}

# How many downloads are in flight that nobody waits on and the background does not count.
sub _releasedJobs { return scalar grep { $_->{released} } values %fetching }

# How many device requests are held right now (joined downloads count each).
sub _heldDevices {
    my $n = 0;
    for my $j (values %fetching) { $n += grep { $_->[1] eq 'device' } @{ $j->{waiters} } }
    return $n;
}

# The warm announces its request (Browse::_coverLaunch, before the loopback get):
# the next request for this cover is the warm's. $path is the proxy path it asks,
# '/imageproxy/<uri-escaped url>/image.jpg'.
sub warmDue {
    my ($class, $path) = @_;
    my $p = eval { require Slim::Utils::Misc; Slim::Utils::Misc::unescape($path // '') };
    $p = $path // '' unless defined $p;
    my ($u) = $p =~ m{^/?imageproxy/(.+)/[^/]*$} or return 0;
    push @{ $warmDue{ sourceUrl($u) } }, Time::HiRes::time() + WARM_DUE_TTL;
    # An announcement whose request never came (the proxy held it meanwhile) stays
    # until its cover is asked again: swept so a long uptime cannot grow the table.
    if (keys %warmDue > WARM_DUE_KEYS) {
        my $now = Time::HiRes::time();
        for my $k (keys %warmDue) {
            @{ $warmDue{$k} } = grep { $_ > $now } @{ $warmDue{$k} };
            delete $warmDue{$k} unless @{ $warmDue{$k} };
        }
    }
    if (keys %warmSpent > WARM_DUE_KEYS) {
        my $now = Time::HiRes::time();
        for my $k (keys %warmSpent) { delete $warmSpent{$k} if $warmSpent{$k} <= $now }
    }
    return 1;
}

# 1 when this request is one the warm announced (the oldest unexpired token is
# spent), or the one more allowed within WARM_GRACE of that (a device got in first).
sub _takeWarm {
    my ($src) = @_;
    my $now = Time::HiRes::time();
    if (my $list = $warmDue{$src}) {
        @$list = grep { $_ > $now } @$list;
        my $hit = shift @$list;
        delete $warmDue{$src} unless @$list;
        if ($hit) {
            $warmSpent{$src} = $now + WARM_GRACE;
            return 1;
        }
    }
    my $until = delete $warmSpent{$src} or return 0;
    return $until > $now ? 1 : 0;
}

# A cover whose original is too large to cut, until when (the header).
sub _refused {
    my ($src) = @_;
    my $until = $refused{$src} or return 0;
    return 1 if $until > Time::HiRes::time();
    delete $refused{$src};
    return 0;
}

sub _refuse {
    my ($src) = @_;
    my $now = Time::HiRes::time();
    if (keys %refused >= REFUSED_KEYS) {
        for my $k (keys %refused) { delete $refused{$k} if $refused{$k} <= $now }
        if (keys %refused >= REFUSED_KEYS) {             # still full: the oldest goes
            my ($old) = sort { $refused{$a} <=> $refused{$b} } keys %refused;
            delete $refused{$old};
        }
    }
    $refused{$src} = $now + REFUSED_TTL;
    return;
}

# Start a job: at once when somebody is waiting on it, else in the background
# queue (the header).
sub _start {
    my ($job) = @_;
    return if $job->{started};
    if (@{ $job->{waiters} }) {
        if ($job->{queued}) {
            @bgQueue = grep { $_->[0] != $job } @bgQueue;
            $job->{queued} = 0;
        }
        $job->{started} = 1;
        _download($job);
        return;
    }
    if ($job->{queued}) {                    # asked for again: not stale (BG_STALE)
        my $now = Time::HiRes::time();
        for my $e (@bgQueue) { $e->[1] = $now if $e->[0] == $job }
        return;
    }
    if ($bgRunning < BG_MAX) { _bgStart($job); return }
    if (@bgQueue >= BG_QUEUE_MAX) {
        # Full: the cover is simply not fetched this time (the next draw asks again).
        delete $fetching{ $job->{src} } if ($fetching{ $job->{src} } // 0) == $job;
        _dbg("cover $job->{src}: background queue full, not fetched");
        return;
    }
    $job->{queued} = 1;
    push @bgQueue, [ $job, Time::HiRes::time() ];
    return;
}

sub _bgStart {
    my ($job) = @_;
    $job->{started} = 1;
    $job->{queued}  = 0;
    $job->{bg}      = 1;
    $bgRunning++;
    _download($job);
    return;
}

# A job that goes on after a wait: its own requests' waiters (or a background slot it
# already holds), at once; one nobody waits on joins the background, where the limit
# counts it (the header). Called instead of _download wherever the devices may have
# been answered meanwhile.
sub _continue {
    my ($job) = @_;
    delete $job->{released};                # counted below, as a device's or the background's
    if (@{ $job->{waiters} } || $job->{bg}) { _download($job); return }
    $job->{started} = 0;
    _start($job);
    return;
}

# The background queue's next downloads, while there are slots. Guarded so a job
# that ends inside its own start (a request that cannot be built) cannot recurse.
sub _bgNext {
    return if $bgPumping;
    $bgPumping = 1;
    eval {
        while ($bgRunning < BG_MAX && @bgQueue) {
            my ($job, $at) = @{ shift @bgQueue };
            $job->{queued} = 0;
            next if $job->{started};
            if (Time::HiRes::time() - $at > BG_STALE) {
                # A page long gone asked for it: not worth the download now.
                delete $fetching{ $job->{src} } if ($fetching{ $job->{src} } // 0) == $job;
                next;
            }
            _bgStart($job);
        }
        1;
    } or $log->warn("cover queue: $@");
    $bgPumping = 0;
    return;
}

# Its thumbnail 404'd: the devices waiting on it get the placeholder now and its
# original is fetched for the proxy's cache; warm requests keep waiting.
sub _releaseDevices {
    my ($job) = @_;
    my (@keep, @go);
    for my $w (@{ $job->{waiters} }) { push @{ $w->[1] eq 'device' ? \@go : \@keep }, $w }
    $job->{waiters} = \@keep;
    for my $w (@go) {
        $job->{ahead}{ $w->[2] } = 1;
        eval { $w->[0]->(''); 1 } or $log->warn("a cover request could not be answered: $@");
    }
    return;
}

# The proxy's cache key for an unsized request of this url: what LMS's own
# proxiedImage makes of it and its HTTP server decodes ("imageproxy/<url>/image<ext>").
sub _proxyKey {
    my ($url) = @_;
    my $ext = '.png';
    if ($url =~ /(\.(?:jpg|jpeg|png|gif))/) {
        $ext = $1;
        $ext =~ s/jpeg/jpg/;
    }
    return "imageproxy/$url/image$ext";
}

# A request for a size, not the cover as it is: LMS's own test for "no resizing"
# (Slim::Web::ImageProxy: a spec starting `.png` / `.jpg` / `.jpeg` is unsized).
sub _sized {
    my ($spec) = @_;
    return defined $spec && length $spec && $spec !~ /^\.(?:png|jpe?g)/i ? 1 : 0;
}

# The unsized cover in the proxy's cache for this url, kept as our file FILE_TTL as
# a download is: its file: url, or undef (no entry, not an image, no folder). Read
# as LMS's getImage reads it: the key, and for a `.png` key that key without it.
sub _fromCache {
    my ($url, $src) = @_;
    my $cache = eval { require Slim::Web::ImageProxy; Slim::Web::ImageProxy::Cache->new() } or return undef;
    my $key = _proxyKey($url);
    my $hit = eval { $cache->get($key) };
    if (!$hit && $key =~ /^(.*)\.png$/) {
        my $bare = $1;
        $hit = eval { $cache->get($bare) };
    }
    my $ref = ref $hit eq 'HASH' ? $hit->{data_ref} : undef;
    return undef unless ref $ref eq 'SCALAR' && defined $$ref && $$ref =~ /^(?:\xFF\xD8|\x89PNG)/;
    my $path = _saveFile($src, $ref) or return undef;
    my $file = _fileUrl($path);
    unless ($file) { unlink $path; return undef }
    _later(FILE_TTL, sub { unlink $path });
    return $file;
}

# The cover landed for requests that were answered with the placeholder: put it in
# the image proxy's cache, under the key each will ask with, as LMS's own proxy
# does when it fetches an unsized cover (Slim::Web::ImageProxy::_resizeFromFile's
# "no resizing" branch).
sub _fillCache {
    my ($job, $ref) = @_;
    my @urls = keys %{ $job->{ahead} || {} };
    return unless @urls && ref $ref eq 'SCALAR' && length $$ref;
    my $type = $$ref =~ /^\xFF\xD8/ ? 'jpg' : $$ref =~ /^\x89PNG/ ? 'png' : undef;
    return unless $type;
    my $cache = eval { require Slim::Web::ImageProxy; Slim::Web::ImageProxy::Cache->new() } or return;
    for my $u (@urls) {
        my $data = $$ref;
        eval {
            $cache->set(_proxyKey($u), { content_type => $type, mtime => 0, original_path => undef, data_ref => \$data });
            1;
        } or $log->warn("a cover could not be put in the image cache: $@");
    }
    return;
}

# Startup: no download is out, so files left in our folder are leftovers.
sub init {
    _clearFiles();
    return;
}

# ---------------------------------------------------------------------------
# The download.

# One-off timers (a retry, a file's deletion). Run at once if no timer can be set.
sub _later {
    my ($in, $code) = @_;
    eval { Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + $in, $code); 1 }
        or eval { $code->(); 1 };
    return;
}

# The cover over TLS 1.2. Redirects are followed by LMS with the same socket
# options (Async::HTTP::new_socket; the 3xx path reuses the object). A 200 that is
# not an image is a failure (archive.org answers some misses with a short text body).
sub _download {
    my ($job) = @_;
    $job->{attempts}++;
    my $src = $job->{src};
    my $get = $job->{fetch} // $src;     # the original, once the thumbnail 404'd
    my ($ended, $watch) = (0);
    my $end = sub {
        my ($ref, $why) = @_;
        return if $ended++;
        eval { Slim::Utils::Timers::killSpecific($watch); 1 } if $watch;
        # $end holds the timer, the timer's callback holds $end: a cycle Perl never
        # collects, and killSpecific breaks only LMS's own reference, not ours. Let go
        # of it here, on every exit (the 0.9.95 self-capture class). EV keeps a
        # watcher alive through its own callback, so the watchdog path is safe too.
        undef $watch;
        return ($job->{orig} ? _fromOriginal($job, $ref) : _landed($job, $ref)) if $ref;
        $why //= 'failed';
        # The thumbnail 404'd: the original, at once and with its own retry.
        if ($why =~ /\b404\b/ && !$job->{orig}) {
            my $o = originalUrl($src);
            if ($o ne $src) {
                @$job{qw(orig fetch attempts)} = (1, $o, 0);
                _dbg("cover $src: no thumbnail ($why); asking for the original");
                _releaseDevices($job);
                _continue($job);
                return;
            }
        }
        # An ORIGINAL of a type that is not an image (a PDF upload) will not be one
        # 2 s later: final, like a 404, never a second multi-MB download (code review
        # 2026-11-24). Only such a type: a text/* page or an image/* answer with no
        # body can be a passing fault and keeps its one retry (second review).
        if ($job->{attempts} < 2 && $why !~ /\b404\b/ && !($job->{orig} && _finalType($why))) {
            _dbg("cover $get: $why; once more");
            _later(RETRY_GAP, sub { _continue($job) });
            return;
        }
        _dbg("cover $src not fetched: $why");
        _answer($job, '');
        return;
    };
    $watch = eval {
        Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + WATCHDOG,
            sub { $end->(undef, 'no answer') });
    };
    eval {
        require Slim::Networking::SimpleAsyncHTTP;
        Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                my ($http) = @_;
                my $type = eval { $http->headers->content_type } // '';
                my $ref  = eval { $http->contentRef };
                if ($type =~ m{^image/}i && ref $ref eq 'SCALAR' && length $$ref) { $end->($ref) }
                else { $end->(undef, 'not an image' . (length $type ? " ($type)" : '')) }
            },
            sub { my (undef, $error) = @_; $end->(undef, $error // 'failed') },
            { timeout => FETCH_TIMEOUT, options => { SSL_version => TLS_VERSION } },
        )->get($get, 'Accept' => ACCEPT_TYPES);
        1;
    } or $end->(undef, "could not ask: $@");
    return;
}

# Downloaded: kept as a file, every waiting request handed it, the file deleted
# FILE_TTL later. Our own folder failing is not the cover's fault: the placeholder.
sub _landed {
    my ($job, $ref) = @_;
    my $path = _saveFile($job->{src}, $ref);
    my $file = $path ? _fileUrl($path) : undef;
    unless ($file) {
        unlink $path if $path;
        $log->warn("could not keep a cover in the cache folder: $job->{src}");
        _answer($job, '');
        return;
    }
    _fillCache($job, $ref);
    _answer($job, $file);
    _later(FILE_TTL, sub { unlink $path });
    return;
}

# The original landed: kept as <md5>.orig.jpg only while LMS cuts it to
# SOURCE_SIZE, then deleted whatever happens; the cut cover lands as a thumbnail
# would have. Only the warm's request still waits: the devices were answered at the
# thumbnail's 404, and one that asks meanwhile is answered at once (handler) and
# owed the cover in the proxy's cache. One too large to cut is refused (the header).
sub _fromOriginal {
    my ($job, $ref) = @_;
    my $src  = $job->{src};
    my ($w, $h) = _origSize($ref);
    if ($w && $h && $w * $h > ($$ref =~ /^\xFF\xD8/ ? MAX_JPEG_PIXELS : MAX_PIXELS)) {
        _dbg("cover $src: the original is too large to cut (${w}x${h})");
        _refuse($src);
        _answer($job, '');
        return;
    }
    my $orig = _saveFile($src, $ref, 'orig');
    unless ($orig) {
        $log->warn("could not keep a cover in the cache folder: $src");
        _answer($job, '');
        return;
    }
    _shrink($orig, _cutSpec($ref), sub {
        my ($small, $why) = @_;
        unlink $orig;
        return _landed($job, $small) if $small;
        _dbg("cover $src: the original could not be resized: " . ($why // 'failed'));
        _answer($job, '');
    });
    return;
}

# 'not an image (<type>)' naming a type that is neither text/* nor image/*: a file
# that will not turn into an image (a PDF). No type, a text page, or an image/*
# answer with an empty body are not final.
sub _finalType {
    my ($why) = @_;
    my ($type) = ($why // '') =~ /^not an image \(([^)]+)\)/;
    return 0 unless defined $type && length $type;
    return $type =~ m{^\s*(?:text|image)/}i ? 0 : 1;
}

# An original's stored width and height; (0, 0) when it cannot be read.
sub _origSize {
    my ($ref) = @_;
    my ($w, $h) = eval { require Slim::Utils::GDResizer; Slim::Utils::GDResizer->getSize($ref) };
    return ($w // 0, $h // 0);
}

# A JPEG's EXIF orientation: 1-8, 1 = as stored (also without one, or one that
# cannot be read). 5-8 are turned a quarter, and LMS's resizer turns the picture as it
# resizes (Image::Scale), so the size to fit is the turned one.
sub _orientation {
    my ($ref) = @_;
    return 1 unless ref $ref eq 'SCALAR' && $$ref =~ /^\xFF\xD8/;
    my $len = length $$ref;
    my $pos = 2;
    while ($pos + 4 <= $len) {
        return 1 unless substr($$ref, $pos, 1) eq "\xFF";
        my $m = ord substr($$ref, $pos + 1, 1);
        return 1 if $m == 0xDA || $m == 0xD9;            # the picture itself
        if (($m >= 0xD0 && $m <= 0xD7) || $m == 0x01) { $pos += 2; next }
        my $n = unpack 'n', substr($$ref, $pos + 2, 2);
        return 1 if $n < 2;
        if ($m == 0xE1 && substr($$ref, $pos + 4, 6) eq "Exif\0\0") {
            my $t   = substr($$ref, $pos + 10, $n - 8);
            my $two = substr($t, 0, 2);
            my ($s16, $s32) = $two eq 'II' ? ('v', 'V') : $two eq 'MM' ? ('n', 'N') : ();
            return 1 unless $s16 && length $t >= 8;
            my $off = unpack $s32, substr($t, 4, 4);
            return 1 if $off + 2 > length $t;
            my $count = unpack $s16, substr($t, $off, 2);
            for my $k (0 .. $count - 1) {
                my $at = $off + 2 + 12 * $k;
                last if $at + 12 > length $t;
                next unless unpack($s16, substr($t, $at, 2)) == 0x0112;
                my $v = unpack $s16, substr($t, $at + 8, 2);
                return $v >= 1 && $v <= 8 ? $v : 1;
            }
            return 1;
        }
        $pos += 2 + $n;
    }
    return 1;
}

# The resize spec that fits an original inside SOURCE_SIZE x SOURCE_SIZE by its
# longer side, as the archive's thumbnail is (the header): `<w>x<h>_o.jpg`, cut by
# width (`_o` reads the width; <h> only keeps its no-upscale guard quiet). Never
# enlarged. A size that cannot be read: SOURCE_SIZE wide.
sub _cutSpec {
    my ($ref) = @_;
    my ($w, $h) = _origSize($ref);
    return SOURCE_SIZE . 'x' . SOURCE_SIZE . '_o.jpg' unless $w && $h && $w > 0 && $h > 0;
    ($w, $h) = ($h, $w) if _orientation($ref) >= 5;      # as displayed
    my $long  = $w > $h ? $w : $h;
    my $scale = $long > SOURCE_SIZE ? SOURCE_SIZE / $long : 1;
    my $tw = int($w * $scale + 0.5) || 1;
    my $th = int($h * $scale + 0.5) || 1;
    return "${tw}x${th}_o.jpg";
}

# $path cut by LMS's resizer to $spec (_cutSpec: fitted inside SOURCE_SIZE, the
# shape kept, never padded; JPEG); $done->(\$jpeg) or
# $done->(undef, $why), exactly once. The resizer answers in one of two ways: the
# data itself (in this process), or nothing, having written it into the cache it
# was handed under $key (the daemon). Either way the key is removed once read.
my $shrinkSeq = 0;
sub _shrink {
    my ($path, $spec, $done) = @_;
    # A key of its own each time, so the later removal below can never take the
    # entry of another cut of the same cover.
    my $key   = SHRINK_KEY . (++$shrinkSeq) . '-' . _fileName($path);
    my $cache = eval { require Slim::Web::ImageProxy; Slim::Web::ImageProxy::Cache->new() };
    my $called = 0;
    my $finish = sub {
        my ($body) = @_;
        return if $called++;
        unless (ref $body eq 'SCALAR' && length $$body) {
            my $c = $cache ? eval { $cache->get($key) } : undef;
            $body = ref $c eq 'HASH' ? $c->{data_ref} : undef;
        }
        eval { $cache->remove($key); 1 } if $cache;
        _later(SHRINK_LATE, sub { eval { $cache->remove($key); 1 } if $cache });
        return $done->($body) if ref $body eq 'SCALAR' && length $$body;
        return $done->(undef, 'resize failed');
    };
    _later(SHRINK_WATCHDOG, sub { $finish->() });
    eval {
        require Slim::Utils::ImageResizer;
        Slim::Utils::ImageResizer->resize($path, $key, $spec,
                                          sub { $finish->($_[0]) }, $cache);
        1;
    } or $finish->();
    return;
}

# Every waiting request answered once, and the download forgotten FIRST, so an
# answer that asks for the same cover again starts from a clean slate.
sub _answer {
    my ($job, $url) = @_;
    delete $fetching{ $job->{src} } if ($fetching{ $job->{src} } // 0) == $job;
    if ($job->{bg}) {                        # a background download ended: its slot
        $job->{bg} = 0;
        $bgRunning--;
    }
    my @w = @{ $job->{waiters} };
    $job->{waiters} = [];
    for my $w (@w) {
        eval { $w->[0]->($url); 1 } or $log->warn("a cover request could not be answered: $@");
    }
    _bgNext();
    return;
}

# ---------------------------------------------------------------------------
# The files: <cachedir>/ListenBrainzFreshReleasesCovers/<md5 of source url>.jpg.

sub _dir {
    my ($make) = @_;
    my $root = eval { preferences('server')->get('cachedir') };
    return undef unless defined $root && length $root;
    my $dir = File::Spec->catdir($root, FILE_DIR);
    mkdir $dir if $make && !-d $dir;
    return -d $dir ? $dir : undef;
}

# md5_hex dies on a wide character, so the url is hashed as octets.
sub _fileName {
    my ($src) = @_;
    my $o = $src;
    utf8::encode($o) if utf8::is_utf8($o);
    return md5_hex($o) . '.jpg';
}

# Written whole, then renamed, so the resizer never reads half a cover. $tag names
# a second file for the same cover (`orig`: <md5>.orig.jpg).
sub _saveFile {
    my ($src, $ref, $tag) = @_;
    my $dir = _dir(1) or return undef;
    my $name = _fileName($src);
    $name =~ s/\.jpg$/.$tag.jpg/ if $tag;
    my $path = File::Spec->catfile($dir, $name);
    my $part = "$path.part";
    open(my $fh, '>:raw', $part) or return undef;
    my $ok = print {$fh} $$ref;
    $ok = close($fh) && $ok;
    return $path if $ok && rename($part, $path);
    unlink $part;
    return undef;
}

sub _heldFile {
    my ($src) = @_;
    my $dir = _dir() or return undef;
    my $path = File::Spec->catfile($dir, _fileName($src));
    return -s $path ? $path : undef;
}

sub _fileUrl {
    my ($path) = @_;
    my $u = eval { require Slim::Utils::Misc; Slim::Utils::Misc::fileURLFromPath($path) };
    return $u && $u =~ /^file:/ ? $u : undef;
}

sub _clearFiles {
    my $dir = _dir() or return;
    opendir(my $dh, $dir) or return;
    unlink map { File::Spec->catfile($dir, $_) } grep { /^[0-9a-f]{32}(?:\.orig)?\.jpg(?:\.part)?$/ } readdir $dh;
    closedir $dh;
    return;
}

1;
