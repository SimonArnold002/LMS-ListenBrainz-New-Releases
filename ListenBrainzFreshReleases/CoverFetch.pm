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
# from another), none for a 404 (the archive has no such cover); then every waiting
# request gets the proxy's placeholder, which it sends with no-cache, so the cover
# is asked again next time it is drawn. No request is ever left waiting.
#
# NOT PORTED from Discography, deliberately: its queue, page order and 05:00 run
# (LBF's own warm in Browse.pm decides what is fetched and when), its Discogs step,
# and its cap on device requests held (HOLD_MAX). The proxy held a device request
# for the whole of its own fetch before this module existed, so holding it for the
# download is no change in connection use.

use strict;
use warnings;

use Digest::MD5 qw(md5_hex);
use File::Spec ();
use Time::HiRes ();

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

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

# Downloads in flight: source url => { src, waiters => [ $cb, ... ], attempts }.
my %fetching;

sub _dbg {
    my $f = Plugins::ListenBrainzFreshReleases::Plugin->can('dbg') or return;
    $f->(@_);
    return;
}

# For the suite: the downloads in flight, { source url => waiters }.
sub _snapshot { return { map { ($_ => scalar @{ $fetching{$_}{waiters} }) } keys %fetching } }

# For the suite: forget everything.
sub _reset { %fetching = (); return }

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

# The image proxy's handler for coverartarchive.org, reached only when its cache
# does not hold the size asked. A `file:` url at once for a cover downloaded a
# moment ago; otherwise holds the request (undef: LMS 9.0+ waits for $cb) and joins
# or starts the download. $spec is not used: every size is cut from the one file.
sub handler {
    my ($url, $spec, $cb) = @_;
    my $src = sourceUrl($url);
    # Not an http(s) url: the proxy's own 404 placeholder.
    return '' unless $src =~ m{^https?://}i;

    if (my $path = _heldFile($src)) {
        my $file = _fileUrl($path);
        return $file if $file;
    }

    # Called without a callback (an LMS that cannot take an answer later): hand
    # the proxy the url and let it fetch the cover itself, as before 1.0.34.
    return $src unless ref $cb eq 'CODE';

    if (my $job = $fetching{$src}) {
        push @{ $job->{waiters} }, $cb;
        return undef;
    }

    my $job = $fetching{$src} = { src => $src, waiters => [ $cb ], attempts => 0 };
    _download($job);
    return undef;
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
        return _landed($job, $ref) if $ref;
        $why //= 'failed';
        if ($job->{attempts} < 2 && $why !~ /\b404\b/) {
            _dbg("cover $src: $why; once more");
            _later(RETRY_GAP, sub { _download($job) });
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
        )->get($src, 'Accept' => ACCEPT_TYPES);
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
    _answer($job, $file);
    _later(FILE_TTL, sub { unlink $path });
    return;
}

# Every waiting request answered once, and the download forgotten FIRST, so an
# answer that asks for the same cover again starts from a clean slate.
sub _answer {
    my ($job, $url) = @_;
    delete $fetching{ $job->{src} } if ($fetching{ $job->{src} } // 0) == $job;
    my @w = @{ $job->{waiters} };
    $job->{waiters} = [];
    for my $cb (@w) {
        eval { $cb->($url); 1 } or $log->warn("a cover request could not be answered: $@");
    }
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

# Written whole, then renamed, so the resizer never reads half a cover.
sub _saveFile {
    my ($src, $ref) = @_;
    my $dir = _dir(1) or return undef;
    my $path = File::Spec->catfile($dir, _fileName($src));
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
    unlink map { File::Spec->catfile($dir, $_) } grep { /^[0-9a-f]{32}\.jpg(?:\.part)?$/ } readdir $dh;
    closedir $dh;
    return;
}

1;
