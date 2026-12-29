#!/usr/bin/env perl
#
# t_coverfetch.pl — the Cover Art Archive downloader (CoverFetch.pm, 1.0.34).
#
#   perl tools/t_coverfetch.pl
#
# WHAT THIS EXISTS FOR. LMS's image proxy used to download every cold
# coverartarchive.org cover itself, through Net::HTTPS::NB, whose read blocks the
# whole server under TLS 1.3 while archive.org thinks (Discography's ledger §A3
# `THE FREEZE IS TLS 1.3`). CoverFetch downloads the cover over TLS 1.2 and hands
# the proxy a `file:` url. The properties that matter, each pinned below:
#
#   1. sourceUrl   — every `/front-<n>` becomes front-500, extension kept.
#   2. handler     — a non-http url gets '' (the proxy's placeholder); no callback
#                    (an LMS that cannot answer later) gets the source url back.
#   3. one download — several requests for one cover (two devices, or a device and
#                    the warm) join ONE GET and are all answered from it.
#   4. the GET     — the source url, TLS 1.2, the proxy's 30 s timeout, an image
#                    Accept header.
#   5. the file    — written whole (no .part left), named by the url's md5, handed
#                    to every waiter as a file: url, deleted FILE_TTL later; a
#                    request in between is answered at once with no download.
#   6. failures    — not an image = a failure; one retry RETRY_GAP later; NONE for
#                    a 404; then '' to every waiter, exactly once each; the watchdog
#                    ends a download that never answers, and a late answer after it
#                    is ignored; a waiter that dies does not stop the others.
#   7. clean slate — after any answer the download is forgotten FIRST, so a waiter
#                    asking again starts afresh; init deletes leftover files only.
#   8. octets      — a url with a wide character hashes without dying.
#  10. the original — a 404 for front-500 fetches it; cut by LMS to fit 500; a
#                    device is answered at the 404, the warm waits for it.
#  11. devices     — at most HOLD_MAX device requests held, the rest answered at
#                    once and their covers put in the image proxy's cache when they
#                    land; the warm (announced by warmDue) is never capped; the
#                    background downloads are bounded, queued, pumped and dropped
#                    when stale; the resizer's entry removed again later.
#
# The REAL CoverFetch.pm is loaded against stub LMS modules; the HTTP client and
# the timers are fakes the test drives by hand, so nothing touches the network.
#
# ANTI-TEST: point LBF_COVERFETCH at a mutated copy; each property above fails.
#
# Exit 0 = all good. Exit 1 = at least one regressed.
use strict;
use warnings;
$| = 1;

use File::Spec;
use Scalar::Util ();
use File::Temp qw(tempdir);
use Digest::MD5 qw(md5_hex);

my $ROOT = File::Spec->rel2abs(File::Spec->catdir((File::Spec->splitpath($0))[1], File::Spec->updir));
my $SRC  = $ENV{LBF_COVERFETCH}
        || File::Spec->catfile($ROOT, 'ListenBrainzFreshReleases', 'CoverFetch.pm');

my ($pass, $fail) = (0, 0);
sub ok {
    my ($cond, $msg) = @_;
    unless (defined $msg && length $msg) {
        $fail++;
        print "  FAIL  ok() called with no message — a bare m// or grep in the "
            . "condition slot? wrap it in scalar().\n";
        return;
    }
    if ($cond) { $pass++; print "  PASS  $msg\n" }
    else       { $fail++; print "  FAIL  $msg\n" }
    return;
}
sub is_count {
    my ($got, $want, $what) = @_;
    return ok(defined $got && $got == $want, "$what (got " . ($got // 'undef') . ")");
}
sub section { print "\n" . uc($_[0]) . "\n" . ('-' x 74) . "\n" }
# A SECTION THAT DIES MUST FAIL, NOT ABORT. A die (a mutant that lets a waiter's
# die escape, say) would otherwise end the file with no FAIL line, which reads like
# a pass, and hide every section after it.
sub guard {
    my ($code) = @_;
    return if eval { $code->(); 1 };
    (my $e = $@ // '') =~ s/\n.*//s;
    ok(0, "the section DIED: $e");
}

# ---------------------------------------------------------------------------
# Stub LMS. Every module CoverFetch `use`s or `require`s is marked loaded first.

my $CACHEDIR;
my @WARN;
my @DBG;

BEGIN {
    $INC{$_} = __FILE__ for qw(
        Slim/Utils/Log.pm Slim/Utils/Prefs.pm Slim/Utils/Timers.pm
        Slim/Networking/SimpleAsyncHTTP.pm Slim/Utils/Misc.pm
        Slim/Utils/ImageResizer.pm Slim/Web/ImageProxy.pm Slim/Utils/GDResizer.pm
    );
}

# LMS's resizer and the proxy's cache, LMS-shaped (9.1 ImageResizer::resize and
# gdresized.pl): ->resize($file, $cachekey, $spec, $cb, $cache) answers EITHER the
# data (in-process: sync_resize -> $cb->(\$data, $format), the data also written
# under the key) OR nothing (the daemon: written under the key, then
# $cb->(undef, undef, 1)). Each call is recorded with the file's bytes at that
# moment; the test answers it by hand.
our @SETS;
my (@RESIZE, %PCACHE, @REMOVED);
{
    package Slim::Utils::ImageResizer;
    sub resize {
        my ($class, $file, $key, $spec, $cb, $cache) = @_;
        my $bytes;
        if (defined $file && open(my $fh, '<:raw', $file)) { local $/; $bytes = <$fh>; close $fh }
        push @RESIZE, { file => $file, key => $key, spec => $spec, cb => $cb, cache => $cache, bytes => $bytes };
        return;
    }

    package Slim::Web::ImageProxy::Cache;
    my $one;
    sub new    { $one ||= bless {}, shift }
    sub get    { my ($s, $k) = @_; return $PCACHE{$k} }
    sub set    { my ($s, $k, $v) = @_; push @main::SETS, [ $k, $v ]; $PCACHE{$k} = $v; return 1 }
    sub remove { my ($s, $k) = @_; push @REMOVED, $k; delete $PCACHE{$k}; return 1 }
}
# LMS's size reader (GDResizer::getSize(\$data) -> (width, height), (0, 0) when
# Image::Scale cannot read it): sizes by the original's bytes, set by a test.
our %SIZE;
{
    package Slim::Utils::GDResizer;
    sub getSize { my ($c, $ref) = @_; my $s = ref $ref eq 'SCALAR' ? $main::SIZE{$$ref} : undef; return $s ? @$s : (0, 0) }
}
sub shrink_inproc { my ($r, $b) = @_; $PCACHE{ $r->{key} } = { data_ref => \$b, content_type => 'jpg' }; $r->{cb}->(\$b, 'jpg') }
sub shrink_daemon { my ($r, $b) = @_; $PCACHE{ $r->{key} } = { data_ref => \$b, content_type => 'jpg' }; $r->{cb}->(undef, undef, 1) }
sub shrink_fail   { my ($r) = @_; $r->{cb}->(undef, undef) }

{
    package Slim::Utils::Log::L;
    sub new   { bless {}, shift }
    sub warn  { shift; push @WARN, join '', @_; return }
    sub error { shift; push @WARN, join '', @_; return }
    sub info  { return }
    sub debug { return }
    sub is_debug { 0 }

    package Slim::Utils::Log;
    sub import { no strict 'refs'; *{ caller() . '::logger' } = sub { Slim::Utils::Log::L->new } }

    package Slim::Utils::Prefs::P;
    sub get { my ($s, $k) = @_; return $k eq 'cachedir' ? $CACHEDIR : undef }

    package Slim::Utils::Prefs;
    sub import { no strict 'refs'; *{ caller() . '::preferences' } = sub { bless {}, 'Slim::Utils::Prefs::P' } }

    package Plugins::ListenBrainzFreshReleases::Plugin;
    sub dbg { push @DBG, join '', @_; return }
}

# Timers: recorded with the delay they were set for, fired by hand. A killed
# timer is marked dead and never fires.
my @TIMERS;
{
    package Slim::Utils::Timers;
    sub import {}
    sub setTimer {
        my ($obj, $when, $code, @args) = @_;
        my $t = { in => $when - Time::HiRes::time(), code => $code, args => \@args, live => 1 };
        push @TIMERS, $t;
        return $t;
    }
    sub killSpecific { my ($t) = @_; $t->{live} = 0 if ref $t; return 1 }
}
sub live_timers { grep { $_->{live} } @TIMERS }
# Fire every live timer whose delay is about $in seconds (LMS hands $obj back first).
sub fire {
    my ($in) = @_;
    my @due = grep { $_->{live} && abs($_->{in} - $in) < 0.5 } @TIMERS;
    for my $t (@due) { $t->{live} = 0; $t->{code}->(undef, @{ $t->{args} }) }
    return scalar @due;
}
sub count_timers { my ($in) = @_; return scalar grep { $_->{live} && abs($_->{in} - $in) < 0.5 } @TIMERS }

# The HTTP client: each ->get is recorded; the test answers or fails it.
my @REQS;
my $DIE_ON_GET = 0;
{
    package Slim::Networking::SimpleAsyncHTTP;
    sub new {
        my ($class, $ok, $err, $params) = @_;
        return bless { ok => $ok, err => $err, params => $params }, $class;
    }
    sub get {
        my ($self, $url, @headers) = @_;
        die "simulated failure to build a request\n" if $DIE_ON_GET && $DIE_ON_GET--;
        $self->{url} = $url;
        $self->{headers} = { @headers };
        push @REQS, $self;
        return;
    }

    package T::Headers;
    sub new { my ($c, $t) = @_; bless { t => $t }, $c }
    sub content_type { $_[0]{t} }

    package T::Response;
    sub new { my ($c, %a) = @_; bless {%a}, $c }
    sub headers    { T::Headers->new($_[0]{type}) }
    sub contentRef { my $b = $_[0]{body}; return \$b }

    package Slim::Utils::Misc;
    sub fileURLFromPath { my ($p) = @_; return "file://$p" }
    sub unescape { my ($p) = @_; $p =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge; return $p }
}

sub answer {
    my ($req, %a) = @_;
    $req->{ok}->(T::Response->new(type => $a{type} // 'image/jpeg', body => $a{body} // 'JPEGDATA'));
}
sub refuse {
    my ($req, $error) = @_;
    $req->{err}->($req, $error);
}

$CACHEDIR = tempdir(CLEANUP => 1);
do $SRC or die "could not load $SRC: " . ($@ || $!) . "\n";
my $CF = 'Plugins::ListenBrainzFreshReleases::CoverFetch';

sub reset_all {
    $CF->can('_reset')->();
    @REQS = (); @TIMERS = (); @WARN = (); @DBG = ();
    @RESIZE = (); %PCACHE = (); @REMOVED = (); @main::SETS = ();
    $DIE_ON_GET = 0; $main::TOFF = 0;
    my $dir = File::Spec->catdir($CACHEDIR, 'ListenBrainzFreshReleasesCovers');
    if (opendir(my $dh, $dir)) { unlink map { File::Spec->catfile($dir, $_) } grep { !/^\./ } readdir $dh; closedir $dh }
}
# The warm's request, announced as Browse::_coverLaunch does (its proxy path with the
# url escaped): never capped, always held until its cover (1.0.53). The pipeline
# sections below ask through it; section 11 covers device requests.
sub wask {
    my ($url, $spec, $cb) = @_;
    (my $e = $url) =~ s/([^A-Za-z0-9\-_.~])/sprintf '%%%02X', ord $1/ge;
    $CF->can('warmDue')->($CF, "/imageproxy/$e/image.jpg");
    return $CF->can('handler')->($url, $spec, $cb);
}
# The wall clock the module reads, moved by a test (WARM_DUE_TTL, BG_STALE).
our $TOFF = 0;
{
    no warnings 'redefine';
    my $real = \&Time::HiRes::time;
    *Time::HiRes::time = sub () { $real->() + $main::TOFF };
}

sub coverdir { File::Spec->catdir($CACHEDIR, 'ListenBrainzFreshReleasesCovers') }
sub files_in {
    opendir(my $dh, coverdir()) or return ();
    my @f = sort grep { !/^\./ } readdir $dh;
    closedir $dh;
    return @f;
}

my $REL  = 'https://coverartarchive.org/release/0b1b6a8c-7a4b-4c33-9d8e-1f9c2c5b3a11/front-250.jpg';
my $SRCU = 'https://coverartarchive.org/release/0b1b6a8c-7a4b-4c33-9d8e-1f9c2c5b3a11/front-500.jpg';

# ---------------------------------------------------------------------------
section('1. sourceUrl — every archive size becomes front-500, extension kept');
guard(sub {
    my $s = $CF->can('sourceUrl');
    ok($s->($REL) eq $SRCU, 'front-250.jpg -> front-500.jpg');
    ok($s->('https://coverartarchive.org/release/x/front-1200') eq
           'https://coverartarchive.org/release/x/front-500', 'extensionless front-1200 -> front-500');
    ok($s->('https://coverartarchive.org/release-group/y/front-250.jpg') eq
           'https://coverartarchive.org/release-group/y/front-500.jpg', 'a release-group url too');
    ok($s->('https://coverartarchive.org/release/x/back-250.jpg') eq
           'https://coverartarchive.org/release/x/back-250.jpg', 'a path that is not /front-<n> is left alone');
    ok($s->(undef) eq '', 'undef -> empty string, no warning');
});

# ---------------------------------------------------------------------------
section('2. handler — not http, and no callback');
guard(sub {
    reset_all();
    my $h = $CF->can('handler');
    my $r = $h->('', '', sub {});
    ok(defined $r && $r eq '', "an empty url is answered '' (the proxy's placeholder)");
    $r = $h->('file:///tmp/x.jpg', '', sub {});
    ok(defined $r && $r eq '', "a non-http url is answered ''");
    is_count(scalar(@REQS), 0, 'neither started a download');

    $r = $h->($REL, '_300x300_f', undef);
    ok(defined $r && $r eq $SRCU, 'no callback (pre-9.0 LMS): the source url is handed back for the proxy to fetch');
    is_count(scalar(@REQS), 0, '... and nothing is downloaded here');
});

# ---------------------------------------------------------------------------
section('3+4. one download for every request of a cover, over TLS 1.2');
guard(sub {
    reset_all();
    my $h = \&wask;
    my (@got1, @got2, @got3);
    my $r1 = $h->($REL, '', sub { push @got1, $_[0] });
    my $r2 = $h->($REL, '_150x150_f', sub { push @got2, $_[0] });
    my $r3 = $h->('https://coverartarchive.org/release/0b1b6a8c-7a4b-4c33-9d8e-1f9c2c5b3a11/front-1200.jpg',
                  '_600x600_f', sub { push @got3, $_[0] });
    ok(!defined $r1 && !defined $r2 && !defined $r3, 'every request is held (undef: LMS waits for the callback)');
    is_count(scalar(@REQS), 1, 'three requests (one at another archive size) make ONE download');
    my $snap = $CF->can('_snapshot')->();
    ok(exists $snap->{$SRCU}, 'the download is keyed by the SOURCE url');
    is_count($snap->{$SRCU}, 3, 'with all three requests waiting on it');

    my $q = $REQS[0];
    ok($q->{url} eq $SRCU, 'the GET is for front-500');
    ok(($q->{params}{options}{SSL_version} // '') eq 'TLSv1_2', 'the socket is forced to TLS 1.2 (the freeze fix)');
    is_count($q->{params}{timeout}, 30, "the proxy's own 30 s timeout");
    ok(($q->{headers}{Accept} // '') =~ m{^image/}, 'an image Accept header');
    is_count(count_timers(150), 1, 'a watchdog is armed for the download');

    answer($q, body => 'COVERBYTES');
    is_count(scalar(@got1) + scalar(@got2) + scalar(@got3), 3, 'all three are answered');
    ok($got1[0] && $got1[0] =~ m{^file://}, 'with a file: url');
    ok($got1[0] eq ($got2[0] // '') && $got1[0] eq ($got3[0] // ''), 'the SAME file for every waiter');
    is_count(count_timers(150), 0, 'the watchdog is killed once it lands');
    is_count(scalar(keys %{ $CF->can('_snapshot')->() }), 0, 'the download is forgotten');
});

# ---------------------------------------------------------------------------
section('5. the file — whole, by md5, held FILE_TTL, then gone');
guard(sub {
    my @f = files_in();
    my $want = md5_hex($SRCU) . '.jpg';
    ok(@f == 1 && $f[0] eq $want, "one file, named by the source url's md5 ($want)");
    ok(!grep({ /\.part$/ } @f), 'no .part left behind');
    my $path = File::Spec->catfile(coverdir(), $want);
    open(my $fh, '<:raw', $path) or die $!;
    my $body = do { local $/; <$fh> };
    close $fh;
    ok($body eq 'COVERBYTES', 'it holds exactly the downloaded bytes');

    my $h = $CF->can('handler');
    my $before = @REQS;
    my $r = $h->($REL, '_300x300_f', sub {});
    ok(defined $r && $r eq "file://$path", 'a request while the file is held is answered AT ONCE with it');
    is_count(scalar(@REQS) - $before, 0, '... with no second download');

    is_count(count_timers(120), 1, 'the file is due for deletion FILE_TTL (120 s) later');
    fire(120);
    ok(!-e $path, 'and is deleted when that timer fires');

    my $r2 = $h->($REL, '', sub {});
    ok(!defined $r2, 'after that, a request is held again ...');
    is_count(scalar(@REQS) - $before, 1, '... and starts a new download');
});

# ---------------------------------------------------------------------------
section('6a. a failure is retried once, RETRY_GAP later, then answered');
guard(sub {
    reset_all();
    my $h = $CF->can('handler');
    my @got;
    $h->($REL, '', sub { push @got, $_[0] });
    refuse($REQS[0], '500 Internal Server Error');
    is_count(scalar(@got), 0, 'a 500 answers no one yet');
    is_count(count_timers(2), 1, 'a retry is armed RETRY_GAP (2 s) later');
    is_count(scalar(@REQS), 1, 'and not sent until then');
    fire(2);
    is_count(scalar(@REQS), 2, 'the retry goes out');
    ok($REQS[1]{url} eq $SRCU, 'for the same source url');
    refuse($REQS[1], '500 Internal Server Error');
    is_count(scalar(@got), 1, 'a second failure answers the waiter');
    ok(defined $got[0] && $got[0] eq '', "with '' (the proxy's no-cache placeholder)");
    is_count(count_timers(2), 0, 'and no third attempt is armed');
    is_count(scalar(@REQS), 2, 'two downloads in all');
});

section('6b. a 404 is not retried (the thumbnail\'s goes to the original, §10; the original\'s ends it)');
guard(sub {
    reset_all();
    my $h = \&wask;
    my @got;
    $h->($REL, '', sub { push @got, $_[0] });
    refuse($REQS[0], '404 Not Found');
    is_count(count_timers(2), 0, 'a 404 arms no RETRY_GAP retry');
    refuse($REQS[1], '404 Not Found') if @REQS > 1;
    is_count(scalar(@got), 1, 'a 404 for the original answers at once');
    ok(defined $got[0] && $got[0] eq '', "with ''");
    is_count(count_timers(2), 0, 'no retry is armed');
});

section('6c. a 200 that is not an image is a failure');
guard(sub {
    reset_all();
    my $h = $CF->can('handler');
    my @got;
    $h->($REL, '', sub { push @got, $_[0] });
    answer($REQS[0], type => 'text/html', body => '<html>not found</html>');
    is_count(scalar(@got), 0, 'a text/html 200 answers no one');
    is_count(count_timers(2), 1, 'it is retried like any failure');
    fire(2);
    answer($REQS[1], type => 'image/jpeg', body => '');
    is_count(scalar(@got), 1, 'an EMPTY image body is a failure too, and ends it');
    ok(defined $got[0] && $got[0] eq '', "with ''");
    is_count(scalar(files_in()), 0, 'and nothing is kept');
});

section('6d. the watchdog ends a download that never answers');
guard(sub {
    reset_all();
    my $h = $CF->can('handler');
    my @got;
    $h->($REL, '', sub { push @got, $_[0] });
    is_count(fire(150), 1, 'the watchdog fires');
    is_count(count_timers(2), 1, 'and the download is retried');
    my $late = $REQS[0];
    answer($late, body => 'LATE');
    is_count(scalar(@got), 0, 'a late answer to the timed-out request is ignored');
    fire(2);
    is_count(scalar(@REQS), 2, 'the retry goes out');
    fire(150);
    is_count(scalar(@got), 1, 'a second silence answers the waiter');
    ok(defined $got[0] && $got[0] eq '', "with ''");
    answer($REQS[1], body => 'LATER');
    is_count(scalar(@got), 1, 'exactly once, even if the retry answers afterwards');
    is_count(scalar(files_in()), 0, 'and no file is kept from the ignored answers');
});

section('6e. a request that cannot even be built is a failure, not a die');
guard(sub {
    reset_all();
    my $h = $CF->can('handler');
    my @got;
    $DIE_ON_GET = 2;
    my $r = eval { $h->($REL, '', sub { push @got, $_[0] }); 1 };
    ok($r, 'the handler does not die');
    is_count(scalar(@got), 0, 'the first failure answers no one');
    fire(2);
    is_count(scalar(@got), 1, 'the retry failing too answers the waiter');
    ok(defined $got[0] && $got[0] eq '', "with ''");
});

section('6f. a waiter that dies does not stop the others');
guard(sub {
    reset_all();
    my $h = $CF->can('handler');
    my @got;
    $h->($REL, '', sub { die "a broken waiter\n" });
    $h->($REL, '', sub { push @got, $_[0] });
    answer($REQS[0]);
    is_count(scalar(@got), 1, 'the second waiter is still answered');
    ok(scalar(grep { /could not be answered/ } @WARN), 'and the die is logged');
});

# A finished download must not keep its watchdog. $end held the timer and the timer's
# callback held $end, so every download leaked both (code review 2026-10-15). The stubs
# here keep every request and timer, so each case drops them the way LMS does once a
# download is over (the request object goes, cleanupTimers sweeps a dead timer), then
# asks whether anything ELSE still holds each watchdog. Only $end could.
section('6g. every way a download ends lets go of its watchdog (no reference cycle)');
sub watchdogs { grep { abs($_->{in} - 150) < 0.5 } @TIMERS }
sub held_after_drop {
    require Scalar::Util;
    my @weak = watchdogs();
    Scalar::Util::weaken($_) for @weak;
    @REQS = (); @TIMERS = ();
    return scalar grep { defined } @weak;
}
guard(sub {
    reset_all();
    my $h = $CF->can('handler');
    my @got;
    $h->($REL, '', sub { push @got, $_[0] });
    is_count(scalar(watchdogs()), 1, 'precondition: a download arms one watchdog');
    answer($REQS[0]);
    is_count(scalar(@got), 1, 'precondition: the cover is answered');
    is_count(held_after_drop(), 0, 'an answered download: nothing holds its watchdog');

    reset_all();
    @got = ();
    $h->($REL, '', sub { push @got, $_[0] });
    refuse($REQS[0], '500 Internal Server Error');
    fire(2);
    refuse($REQS[1], '500 Internal Server Error');
    is_count(scalar(@got), 1, 'precondition: two failures answer the waiter');
    is_count(scalar(watchdogs()), 2, 'precondition: one watchdog per attempt');
    is_count(held_after_drop(), 0, 'a failed download and its retry: nothing holds either watchdog');

    reset_all();
    @got = ();
    $h->($REL, '', sub { push @got, $_[0] });
    fire(150);
    fire(2);
    fire(150);
    is_count(scalar(@got), 1, 'precondition: two silences answer the waiter');
    is_count(held_after_drop(), 0, 'a download ended by its watchdog: nothing holds it');
});

# ---------------------------------------------------------------------------
section('7. a clean slate after an answer; init clears leftovers only');
guard(sub {
    reset_all();
    my $h = \&wask;
    my @got;
    my $again;
    $h->($REL, '', sub {
        push @got, $_[0];
        # Asking again from inside the answer: the download was forgotten first.
        $again = $h->($REL, '', sub { push @got, $_[0] });
    });
    refuse($REQS[0], '404 Not Found');
    refuse($REQS[1], '404 Not Found');            # the original too: the archive has none
    is_count(scalar(@REQS), 3, 'a waiter asking again after a failure starts a NEW download');
    ok(!defined $again, '... and is held for it');
    ok(($REQS[2]{url} // '') eq $SRCU, '... from the thumbnail again, not the original');
    answer($REQS[2]);
    is_count(scalar(@got), 2, 'and is answered from it');

    reset_all();
    my $dir = coverdir();
    mkdir $dir unless -d $dir;
    my $left = md5_hex('x') . '.jpg';
    my $part = md5_hex('y') . '.jpg.part';
    for my $f ($left, $part, 'keep-me.txt') {
        open(my $fh, '>', File::Spec->catfile($dir, $f)) or die $!; print $fh 'x'; close $fh;
    }
    $CF->can('init')->();
    my @f = files_in();
    ok(!grep({ $_ eq $left } @f), 'init deletes a leftover cover');
    ok(!grep({ $_ eq $part } @f), 'and a leftover .part');
    ok(scalar(grep { $_ eq 'keep-me.txt' } @f), 'and nothing that is not ours');
});

# ---------------------------------------------------------------------------
section('8. a wide character in the url hashes as octets');
guard(sub {
    reset_all();
    my $h = $CF->can('handler');
    my $wide = "https://coverartarchive.org/release/\x{263a}/front-250.jpg";
    my @got;
    my $r = eval { $h->($wide, '', sub { push @got, $_[0] }); 1 };
    ok($r, 'the handler does not die on a wide character');
    answer($REQS[0]) if @REQS;
    ok(@got && $got[0] =~ m{^file://}, 'and the cover is kept and handed over');
    my $o = "https://coverartarchive.org/release/\x{263a}/front-500.jpg";
    utf8::encode($o);
    ok(scalar(grep { $_ eq md5_hex($o) . '.jpg' } files_in()), 'under the md5 of its UTF-8 octets');
});

section('9. our own folder failing gives the placeholder and says so');
guard(sub {
    reset_all();
    my $saved = $CACHEDIR;
    $CACHEDIR = undef;
    my $h = $CF->can('handler');
    my @got;
    $h->($REL, '', sub { push @got, $_[0] });
    answer($REQS[0]);
    $CACHEDIR = $saved;
    is_count(scalar(@got), 1, 'the waiter is answered');
    ok(defined $got[0] && $got[0] eq '', "with '' (no folder, no file)");
    ok(scalar(grep { /could not keep a cover/ } @WARN), 'and a warning names it');
    is_count(count_timers(2), 0, 'and it is not retried (not the cover\'s fault)');
});

# ---------------------------------------------------------------------------
# 10. NO THUMBNAIL: THE ORIGINAL, CUT TO SOURCE_SIZE BY LMS (2026-11-24). archive.org
# has made no sized copies for covers uploaded since 2026-11-11 (front-500 404s, the
# original answers 200). A thumbnail 404 asks for `/front`; LMS's resizer cuts it to
# 500 px (an unsized request would otherwise get the whole original, GDResizer); the
# cut cover lands as the thumbnail would have; the original's file and the
# resizer's cache entry are gone either way.
my $ORIG = 'https://coverartarchive.org/release/0b1b6a8c-7a4b-4c33-9d8e-1f9c2c5b3a11/front';
sub read_file { my ($p) = @_; open(my $fh, '<:raw', $p) or return undef; local $/; my $b = <$fh>; close $fh; $b }

section('10a. originalUrl — /front-<n>[.ext] becomes /front');
guard(sub {
    my $o = $CF->can('originalUrl');
    ok($o->($REL) eq $ORIG, 'front-250.jpg -> front');
    ok($o->($SRCU) eq $ORIG, 'front-500.jpg -> front');
    ok($o->('https://coverartarchive.org/release/x/front-1200') eq 'https://coverartarchive.org/release/x/front',
       'extensionless front-1200 -> front');
    ok($o->('https://coverartarchive.org/release-group/y/front-500.jpg') eq 'https://coverartarchive.org/release-group/y/front',
       'a release-group url too');
    ok($o->('https://coverartarchive.org/release/x/back-250.jpg') eq 'https://coverartarchive.org/release/x/back-250.jpg',
       'a path that is not /front-<n> is left alone');
    ok($o->(undef) eq '', 'undef -> empty string, no warning');
});

section('10b. a thumbnail 404 asks for the original AT ONCE, over TLS 1.2');
guard(sub {
    reset_all();
    my $h = \&wask;
    my (@got1, @got2);
    $h->($REL, '', sub { push @got1, $_[0] });
    $h->($REL, '_300x300_f', sub { push @got2, $_[0] });
    refuse($REQS[0], '404 Not Found');
    is_count(scalar(@REQS), 2, 'a 404 for front-500 sends a second download at once');
    ok(($REQS[1]{url} // '') eq $ORIG, '... for the original (/front)');
    ok(($REQS[1]{params}{options}{SSL_version} // '') eq 'TLSv1_2', '... over TLS 1.2');
    is_count($REQS[1]{params}{timeout}, 30, '... with the same 30 s timeout');
    ok(scalar(($REQS[1]{headers}{Accept} // '') =~ m{^image/}), '... and an image Accept header');
    is_count(count_timers(2), 0, 'no RETRY_GAP retry of the thumbnail');
    is_count(scalar(@got1) + scalar(@got2), 0, 'no waiter is answered yet');
    my $snap = $CF->can('_snapshot')->();
    is_count($snap->{$SRCU}, 2, 'both waiters still wait, on the SOURCE url\'s one job');
    is_count(count_timers(150), 1, 'one live watchdog: the original\'s (the thumbnail\'s was killed)');
});

section('10c. the original is cut to SOURCE_SIZE by LMS and lands as the thumbnail would have');
guard(sub {
    my $h = \&wask;
    my (@got1, @got3);
    # Continues 10b: two waiters on $SRCU, the original's GET out.
    answer($REQS[1], body => 'ORIGINAL-6MB');
    is_count(scalar(@RESIZE), 1, "LMS's resizer is asked once");
    my $r = $RESIZE[0] // {};
    # Its size cannot be read (no entry in %SIZE): SOURCE_SIZE wide, by width (`_o`),
    # never `_m`/`_p`/`_F`, which pad a non-square original in black. Sizes: 10i.
    ok(($r->{spec} // '') eq '500x500_o.jpg', 'a size that cannot be read: SOURCE_SIZE wide (_o, never padded), as JPEG');
    ok(scalar(($r->{key} // '') =~ m{^imageproxy/}), 'under a key starting imageproxy (the daemon then writes the proxy cache)');
    ok(ref($r->{cache} // '') eq 'Slim::Web::ImageProxy::Cache', "the proxy's cache is handed over");
    ok(scalar(($r->{file} // '') =~ /\.orig\.jpg$/), 'from a file of its own (<md5>.orig.jpg)');
    ok(($r->{bytes} // '') eq 'ORIGINAL-6MB', 'holding exactly the original');
    is_count(count_timers(60), 1, 'a SHRINK_WATCHDOG (60 s) is armed');

    my $late = $h->($REL, '_100x100_f', sub { push @got3, $_[0] });
    ok(!defined $late, 'a request arriving while it is cut is held ...');
    is_count(scalar(@REQS), 2, '... and joins: no third download');

    shrink_inproc($r, 'SMALL-500');
    is_count(scalar(@got3), 1, 'it is answered with the rest');
    my $want = File::Spec->catfile(coverdir(), md5_hex($SRCU) . '.jpg');
    ok(($got3[0] // '') eq "file://$want", 'with the SOURCE url\'s file, as a thumbnail would be');
    ok((read_file($want) // '') eq 'SMALL-500', 'which holds the CUT cover, not the original');
    ok(!-e $r->{file}, 'the original\'s file is deleted');
    ok(scalar(grep { $_ eq $r->{key} } @REMOVED), "the resizer's entry is removed from the proxy cache");
    is_count(scalar(keys %PCACHE), 0, '... and nothing of ours is left in it');
    is_count(count_timers(120), 1, 'the cut cover is due for deletion FILE_TTL later, as any');
    is_count(scalar(keys %{ $CF->can('_snapshot')->() }), 0, 'the download is forgotten');
    my $r2 = $h->($REL, '', sub {});
    ok(defined $r2 && $r2 eq "file://$want", 'a request meanwhile is answered at once from the cut file');
});

section('10d. through the daemon: read back from the proxy cache, then removed');
guard(sub {
    reset_all();
    my $h = \&wask;
    my @got;
    $h->($REL, '', sub { push @got, $_[0] });
    refuse($REQS[0], '404 Not Found');
    answer($REQS[1], body => 'ORIGINAL');
    shrink_daemon($RESIZE[0], 'SMALL-DAEMON');
    is_count(scalar(@got), 1, 'the waiter is answered');
    ok(scalar(($got[0] // '') =~ m{^file://}), 'with a file');
    ok((read_file(substr($got[0] // 'file://', 7)) // '') eq 'SMALL-DAEMON', 'holding what the daemon wrote');
    is_count(scalar(keys %PCACHE), 0, "the daemon's entry is removed from the proxy cache");
    ok(!grep({ /\.orig\.jpg$/ } files_in()), 'no original left on disk');
});

section('10e. a resize that fails, or never answers, gives the placeholder; nothing is kept');
guard(sub {
    reset_all();
    my $h = \&wask;
    my @got;
    $h->($REL, '', sub { push @got, $_[0] });
    refuse($REQS[0], '404 Not Found');
    answer($REQS[1], body => 'ORIGINAL');
    shrink_fail($RESIZE[0]);
    is_count(scalar(@got), 1, 'a failed resize answers the waiter');
    ok(defined $got[0] && $got[0] eq '', "with ''");
    is_count(scalar(files_in()), 0, 'and no file is kept');
    is_count(count_timers(2), 0, 'and it is not retried (the archive answered)');

    reset_all();
    @got = ();
    $h->($REL, '', sub { push @got, $_[0] });
    refuse($REQS[0], '404 Not Found');
    answer($REQS[1], body => 'ORIGINAL');
    is_count(fire(60), 1, 'a resizer that never answers: SHRINK_WATCHDOG fires');
    is_count(scalar(@got), 1, 'and answers the waiter');
    ok(defined $got[0] && $got[0] eq '', "with ''");
    is_count(scalar(files_in()), 0, 'no file is kept');
    shrink_inproc($RESIZE[0], 'TOO-LATE');
    is_count(scalar(@got), 1, 'a late answer from the resizer is ignored');
    is_count(scalar(files_in()), 0, '... and keeps nothing');
});

section('10f. a 404 for the original ends it; a 500 for it is retried once; a non-front url has no original');
guard(sub {
    reset_all();
    my $h = \&wask;
    my @got;
    $h->($REL, '', sub { push @got, $_[0] });
    refuse($REQS[0], '404 Not Found');
    refuse($REQS[1], '404 Not Found');
    is_count(scalar(@got), 1, 'a 404 for the original answers at once');
    is_count(count_timers(2), 0, 'with no retry');
    is_count(scalar(@REQS), 2, 'two downloads in all, never a third');

    reset_all();
    @got = ();
    $h->($REL, '', sub { push @got, $_[0] });
    refuse($REQS[0], '404 Not Found');
    refuse($REQS[1], '500 Internal Server Error');
    is_count(count_timers(2), 1, 'a 500 for the original is retried RETRY_GAP later');
    fire(2);
    ok(($REQS[2]{url} // '') eq $ORIG, '... for the original again');
    refuse($REQS[2], '500 Internal Server Error');
    is_count(scalar(@got), 1, 'a second failure answers the waiter');
    is_count(scalar(@REQS), 3, 'three downloads in all');

    reset_all();
    @got = ();
    my $back = 'https://coverartarchive.org/release/0b1b6a8c-7a4b-4c33-9d8e-1f9c2c5b3a11/back-250.jpg';
    $h->($back, '', sub { push @got, $_[0] });
    refuse($REQS[0], '404 Not Found');
    is_count(scalar(@REQS), 1, 'a 404 for a url that is not /front-<n> asks for nothing more');
    is_count(scalar(@got), 1, '... and answers at once');
});

section('10g. an original that is not an image (a PDF upload) is final: never resized, never downloaded twice');
guard(sub {
    reset_all();
    my $h = \&wask;
    my @got;
    $h->($REL, '', sub { push @got, $_[0] });
    refuse($REQS[0], '404 Not Found');
    answer($REQS[1], type => 'application/pdf', body => '%PDF');
    # Code review 2026-11-24: it took the ordinary retry, a second multi-MB download
    # of a file whose type cannot change in 2 s.
    is_count(count_timers(2), 0, 'no retry is scheduled for it');
    is_count(scalar(@got), 1, 'the waiter is answered at once');
    ok(defined $got[0] && $got[0] eq '', "with ''");
    fire(2);
    is_count(scalar(@REQS), 2, 'two downloads in all: the thumbnail and the original, once');
    is_count(scalar(@RESIZE), 0, 'the resizer is never asked');
    # The control: the THUMBNAIL answering a non-image is still retried once (as before).
    reset_all();
    $h->($REL, '', sub {});
    answer($REQS[0], type => 'text/html', body => '<html>busy</html>');
    is_count(count_timers(2), 1, 'a thumbnail that is not an image is still retried once');
    # ONLY a type that cannot become an image is final (second review 2026-11-24): an
    # error page or an image/* answer with no body can be a passing fault.
    for my $case ([ 'a text/html page', 'text/html', '<html>busy</html>' ],
                  [ 'an image/jpeg answer with no body', 'image/jpeg', '' ]) {
        my ($name, $type, $body) = @$case;
        reset_all();
        my @g;
        $h->($REL, '', sub { push @g, $_[0] });
        refuse($REQS[0], '404 Not Found');
        answer($REQS[1], type => $type, body => $body);
        is_count(count_timers(2), 1, "the original answering $name keeps its one retry");
        is_count(scalar(@g), 0, '... the waiter still held');
        fire(2);
        ok(scalar(@REQS) == 3 && ($REQS[2]{url} // '') =~ m{/front$}, '... the original asked again');
    }
    my $ft = $CF->can('_finalType');
    ok($ft->('not an image (application/pdf)') && $ft->('not an image (application/octet-stream)'),
       '_finalType: a PDF or any other non-text, non-image type is final');
    ok(!$ft->('not an image (text/html)') && !$ft->('not an image (image/jpeg)') && !$ft->('not an image')
       && !$ft->('404 Not Found') && !$ft->(undef),
       '_finalType: a text page, an empty image, no type, any other failure are not');
});

section('10i. the cut fits the original inside SOURCE_SIZE by its LONGER side, as the archive does, never enlarged');
guard(sub {
    # Measured 2026-11-24: the archive's front-500 fits the longer side (1280x720 ->
    # 500x281, 1820x1836 -> 496x500, 697x700 -> 498x500). 1.0.50's bare 500x500_o made
    # a portrait 500 wide (3024x4032 -> 500x667) and enlarged a narrow one (400x800
    # -> 500x1000, LMS's `_o` no-upscale guard needs both sides under the box).
    my $cs = $CF->can('_cutSpec');
    my %want = ('3000x3000' => '500x500_o.jpg', '1280x720' => '500x281_o.jpg', '3264x2448' => '500x375_o.jpg',
                '3024x4032' => '375x500_o.jpg', '1820x1836' => '496x500_o.jpg', '697x700' => '498x500_o.jpg',
                '400x800'   => '250x500_o.jpg', '300x400' => '300x400_o.jpg', '400x400' => '400x400_o.jpg',
                '500x500'   => '500x500_o.jpg');
    for my $wh (sort keys %want) {
        my $body = "IMG-$wh";
        local $main::SIZE{$body} = [ split /x/, $wh ];
        my $got = $cs->(\$body);
        ok($got eq $want{$wh}, "$wh -> $want{$wh}" . ($got eq $want{$wh} ? '' : " (got $got)"));
        my ($tw, $th) = $got =~ /^(\d+)x(\d+)_o\.jpg$/;
        my ($w, $h) = split /x/, $wh;
        ok(defined $tw && $tw <= $w && $th <= $h && $tw <= 500 && $th <= 500,
           "... never enlarged, never past 500 on either side");
    }
    my $none = 'UNREADABLE';
    ok($cs->(\$none) eq '500x500_o.jpg', 'a size LMS cannot read: 500 wide, as 1.0.50');
    # End to end: a portrait original reaches the resizer with its fitted spec.
    reset_all();
    my $h = \&wask;
    $h->($REL, '', sub {});
    refuse($REQS[0], '404 Not Found');
    local $main::SIZE{'PORTRAIT-PHOTO'} = [ 3024, 4032 ];
    answer($REQS[1], body => 'PORTRAIT-PHOTO');
    ok(($RESIZE[0]{spec} // '') eq '375x500_o.jpg', 'a 3024x4032 original is cut 375x500, as the archive would');
});

section('10h. init clears a leftover original too');
guard(sub {
    reset_all();
    my $dir = coverdir();
    mkdir $dir unless -d $dir;
    my $orig = md5_hex('z') . '.orig.jpg';
    my $part = md5_hex('z') . '.orig.jpg.part';
    for my $f ($orig, $part, 'keep.orig.jpg') {
        open(my $fh, '>', File::Spec->catfile($dir, $f)) or die $!; print $fh 'x'; close $fh;
    }
    $CF->can('init')->();
    my @f = files_in();
    ok(!grep({ $_ eq $orig } @f), 'init deletes a leftover <md5>.orig.jpg');
    ok(!grep({ $_ eq $part } @f), 'and its .part');
    ok(scalar(grep { $_ eq 'keep.orig.jpg' } @f), 'and nothing that is not ours');
});

# ---------------------------------------------------------------------------
# DEVICES NEVER WAIT FOR AN ORIGINAL, AND AT MOST HOLD_MAX OF THEM WAIT AT ALL
# (1.0.53, Simon 2026-11-24: "agreed"; the cap is Discography's HOLD_MAX). Every
# request past the cap, and every device whose cover's thumbnail 404s, gets the
# placeholder at once; its cover still downloads and is put in the image proxy's
# cache, under the key the next draw asks with. The warm (announced) is never
# capped, never answered early. Background downloads are bounded.
sub U    { my ($n, $size) = @_; sprintf('https://coverartarchive.org/release/%08x-0000-4000-8000-000000000000/front-%d.jpg', $n, $size // 250) }
sub SRC  { my ($n) = @_; sprintf('https://coverartarchive.org/release/%08x-0000-4000-8000-000000000000/front-500.jpg', $n) }
sub OR   { my ($n) = @_; sprintf('https://coverartarchive.org/release/%08x-0000-4000-8000-000000000000/front', $n) }
sub PKEY { my ($n, $size) = @_; 'imageproxy/' . U($n, $size) . '/image.jpg' }
sub dask { my ($n, $got, $size) = @_; return $CF->can('handler')->(U($n, $size), '', sub { push @$got, $_[0] }) }
sub reqFor  { my ($n) = @_; my ($r) = grep { $_->{url} eq SRC($n) && !$_->{done11} } @REQS; return $r }
sub origFor { my ($n) = @_; my ($r) = grep { $_->{url} eq OR($n)  && !$_->{done11} } @REQS; return $r }
sub st      { $CF->can('_state')->() }
# An original for job $n lands and is cut.
sub shrink_then { my ($n) = @_; answer(origFor($n), body => 'ORIGINAL'); shrink_inproc($RESIZE[-1], "\xFF\xD8\xFFCOVER") }
my $JPEG = "\xFF\xD8\xFFCOVER";
my $PNG  = "\x89PNG\r\n\x1a\nCOVER";

section('11a. at most HOLD_MAX device requests are held; past that the placeholder at once, the cover still fetched');
guard(sub {
    reset_all();
    my (@g1, @g2, @g3);
    my $r1 = dask(1, \@g1); my $r2 = dask(2, \@g2); my $r3 = dask(3, \@g3);
    ok(!defined $r1 && !defined $r2, 'two device requests are held (undef)');
    ok(defined $r3 && $r3 eq '', "a third is answered at once with '' (the proxy's placeholder, never cached)");
    is_count(st()->{held}, 2, 'two are held, no more');
    is_count(scalar(@REQS), 3, 'and the third cover still downloads');
    is_count(scalar(@g3), 0, 'its waiter list is empty');
    ok(reqFor(3) && reqFor(3)->{url} eq SRC(3), '... for its front-500, as any');
    answer(reqFor(3), body => $JPEG);
    is_count(scalar(@SETS), 1, 'it lands: ONE write into the image cache');
    ok($SETS[0][0] eq PKEY(3), 'under the key an unsized draw of it asks with (imageproxy/<url>/image.jpg)');
    ok(($SETS[0][1]{content_type} // '') eq 'jpg' && ${ $SETS[0][1]{data_ref} } eq $JPEG, 'as a JPEG, the bytes as downloaded');
    ok(!grep({ $_->[0] =~ /00000001|00000002/ } @SETS), 'no entry for a cover whose requests are waiting (the proxy writes those itself)');
    is_count(scalar(@g1) + scalar(@g2), 0, 'the two held are untouched');
    ok(($PCACHE{ PKEY(3) } // {})->{data_ref}, 'and it is there to be read');
    my (@g3b);
    my $r3b = dask(3, \@g3b);
    ok(defined $r3b && $r3b =~ m{^file://}, 'a request while its file is held is answered at once with it');
});

section('11b. two requests of one cover count two; a past-cap one gets the cover in the cache, the waiting ones the file');
guard(sub {
    reset_all();
    my (@g1, @g2, @g3);
    dask(1, \@g1); dask(1, \@g2, 1200);
    my $r3 = dask(1, \@g3);
    is_count(scalar(@REQS), 1, 'one download for all three');
    ok(defined $r3 && $r3 eq '', 'the third, past the cap, is answered at once');
    answer(reqFor(1), body => $JPEG);
    is_count(scalar(@g1), 1, 'the first waiter is answered');
    is_count(scalar(@g2), 1, 'the second too');
    ok($g1[0] =~ m{^file://} && $g1[0] eq ($g2[0] // ''), 'with the file, the same one');
    is_count(scalar(@SETS), 1, 'and the third url is cached');
    ok($SETS[0][0] eq PKEY(1), '... under its own key');
    is_count(st()->{held}, 0, 'no device is held after');
});

section('11c. a device waiting on a cover with no thumbnail is answered at the 404; the cover is put in the cache when its original lands');
guard(sub {
    reset_all();
    my (@g1, @g2, @g3);
    dask(1, \@g1); dask(2, \@g2);
    refuse(reqFor(1), '404 Not Found');
    ok(scalar(@g1) == 1 && $g1[0] eq '', 'the 404 answers the device waiting on it at once (the placeholder)');
    is_count(scalar(@g2), 0, 'another cover\'s device still waits');
    ok(origFor(1), 'and the original is asked for');
    is_count(scalar(grep { $_->{url} eq OR(1) } @REQS), 1, '(once)');
    my $r3 = dask(1, \@g3);
    ok(defined $r3 && $r3 eq '', 'a device asking again while the original downloads is answered at once, not held');
    is_count(st()->{held}, 1, 'only the other cover\'s device is held');
    answer(origFor(1), body => 'ORIGINAL-6MB');
    is_count(scalar(@SETS), 0, 'nothing is cached yet: the original is being cut');
    shrink_inproc($RESIZE[0], $JPEG);
    is_count(scalar(@SETS), 1, 'the cut cover is written into the image cache');
    ok($SETS[0][0] eq PKEY(1) && ${ $SETS[0][1]{data_ref} } eq $JPEG, 'for the cover\'s url: the CUT one, not the original');
    is_count(scalar(@g1), 1, 'the device already answered is not answered twice');
    is_count(scalar(@g3), 0, 'nor the one past it');
    is_count(scalar(@g2), 0, 'the other cover\'s device still waits ...');
    answer(reqFor(2), body => $JPEG);
    is_count(scalar(@g2), 1, '... and is answered when its own cover lands');
    # A device released at the 404 that never asks again: its cover still reaches the cache.
    reset_all();
    my @g9;
    dask(9, \@g9);
    refuse(reqFor(9), '404 Not Found');
    ok(scalar(@g9) == 1 && $g9[0] eq '', 'a lone device is answered at the 404 ...');
    answer(origFor(9), body => 'ORIGINAL');
    shrink_inproc($RESIZE[0], $JPEG);
    ok(scalar(@SETS) == 1 && $SETS[0][0] eq PKEY(9), '... and its cover is still cached when it lands, though nobody asks again');
});

section('11d. the warm is not a device: never capped, never answered at a 404, always held to its cover');
guard(sub {
    reset_all();
    my (@w1, @w2, @w3, @d1, @d2, @d3);
    my $x1 = wask(U(1), '', sub { push @w1, $_[0] });
    my $x2 = wask(U(2), '', sub { push @w2, $_[0] });
    my $x3 = wask(U(3), '', sub { push @w3, $_[0] });
    ok(!defined $x1 && !defined $x2 && !defined $x3, 'three warm requests are all held (the cap is for devices)');
    is_count(st()->{held}, 0, 'none of them counts as a held device');
    my $d1 = dask(4, \@d1); my $d2 = dask(5, \@d2); my $d3 = dask(6, \@d3);
    ok(!defined $d1 && !defined $d2 && defined $d3 && $d3 eq '', 'the device cap is its own, whatever the warm holds');
    refuse(reqFor(1), '404 Not Found');
    is_count(scalar(@w1), 0, 'a 404 does not answer the warm: it waits for its original');
    ok(origFor(1), 'the original is asked for');
    answer(origFor(1), body => 'ORIGINAL');
    shrink_inproc($RESIZE[0], $JPEG);
    is_count(scalar(@w1), 1, 'it is answered when its cover lands');
    ok($w1[0] =~ m{^file://}, 'with the cut file');
    is_count(scalar(@SETS), 0, 'and nothing extra is cached (the proxy caches the warm\'s request itself)');
    my @t = (@w2, @w3);
    is_count(scalar(@t), 0, 'the other warm covers still wait');
});

section('11e. warmDue: announced by the proxy path, spent once, expires; a leftover token costs nothing');
guard(sub {
    reset_all();
    my $e = U(7); $e =~ s/([^A-Za-z0-9\-_.~])/sprintf '%%%02X', ord $1/ge;
    ok($CF->can('warmDue')->($CF, "/imageproxy/$e/image.jpg"), 'the proxy path names the cover (unescaped)');
    my @got;
    my $r = $CF->can('handler')->(U(7), '', sub { push @got, $_[0] });
    ok(!defined $r, 'the next request for that cover is the warm\'s: held');
    is_count(st()->{held}, 0, '... not a device');
    my (@g2, @g3a);
    my $r2 = $CF->can('handler')->(U(7), '', sub { push @g2, $_[0] });
    is_count(st()->{held}, 0, 'the token was spent, but one more within WARM_GRACE is the warm\'s too (13c)');
    my $r3a = $CF->can('handler')->(U(7), '', sub { push @g3a, $_[0] });
    is_count(st()->{held}, 1, '... and the third is a device\'s');
    ok(!$CF->can('warmDue')->($CF, '/html/images/x.png'), 'a path that is not a proxy path is not one');
    reset_all();
    ok($CF->can('warmDue')->($CF, "/imageproxy/$e/image.jpg"), 'announced again');
    $main::TOFF = 61;                    # WARM_DUE_TTL is 60 s
    my @g3;
    my $r3 = dask(7, \@g3);
    is_count(st()->{held}, 1, 'an announcement nobody came for has expired: the request is a device\'s');
    $main::TOFF = 0;
    # Announcements whose request never came are swept once the table is large.
    reset_all();
    for my $n (1 .. 201) { my $q = U($n); $q =~ s/([^A-Za-z0-9\-_.~])/sprintf '%%%02X', ord $1/ge; $CF->can('warmDue')->($CF, "/imageproxy/$q/image.jpg") }
    is_count(st()->{due}, 201, 'precondition: 201 announcements waiting');
    $main::TOFF = 61;
    $CF->can('warmDue')->($CF, "/imageproxy/$e/image.jpg");
    is_count(st()->{due}, 1, 'the expired ones are swept, so the table cannot grow for ever');
    $main::TOFF = 0;
    # A cover asked by the warm through an extensionless path, and one asked by its other size,
    # are the same cover (sourceUrl).
    reset_all();
    $CF->can('warmDue')->($CF, '/imageproxy/https%3A%2F%2Fcoverartarchive.org%2Frelease%2F00000008-0000-4000-8000-000000000000%2Ffront-1200.jpg/image.jpg');
    my @g4;
    my $r4 = $CF->can('handler')->(U(8), '', sub { push @g4, $_[0] });
    is_count(st()->{held}, 0, 'announced at another archive size: the same cover, the same source');
});

section('11f. background downloads: BG_MAX at once, the rest wait, in order; a landing starts the next');
guard(sub {
    reset_all();
    my (@g, $r);
    dask($_, \@g) for 1 .. 2;                        # two held
    $r = dask($_, \@g) for 3 .. 20;                 # eighteen past the cap
    is_count(st()->{held}, 2, 'two held');
    is_count(st()->{running}, 4, 'four background downloads run (BG_MAX)');
    is_count(st()->{queued}, 14, 'the other fourteen wait');
    is_count(scalar(@REQS), 6, 'six downloads in all: two held, four in the background');
    answer(reqFor(3), body => $JPEG);
    is_count(st()->{running}, 4, 'a landing keeps four running ...');
    is_count(st()->{queued}, 13, '... the next waiting one started');
    ok($REQS[6]{url} eq SRC(7), '... in order (the cover after the first four)');
    ok($SETS[0][0] eq PKEY(3), 'and its landing cached it');
    # A failing background download frees its slot only when it is over (its retry too).
    refuse(reqFor(4), '500 Internal Server Error');
    is_count(st()->{running}, 4, 'a background download that fails once keeps its slot through its retry ...');
    is_count(st()->{queued}, 13, '... and starts nothing');
    fire(2);
    my @mine = grep { $_->{url} eq SRC(4) } @REQS;
    refuse($mine[1], '500 Internal Server Error');
    is_count(st()->{queued}, 12, '... and frees it when it is over');
    is_count(st()->{running}, 4, '(the next one running)');
    is_count(scalar(grep { $_->[0] eq PKEY(4) } @SETS), 0, 'a cover that failed is not cached');
});

section('11g. a queued cover gone stale is not started; a full queue drops the newest, and nothing is left behind');
guard(sub {
    reset_all();
    my @g;
    dask($_, \@g) for 1 .. 2;
    dask($_, \@g) for 3 .. 9;                        # 4 run, 3 queue (7,8,9)
    is_count(st()->{queued}, 3, 'precondition: three queued');
    $main::TOFF = 601;                                # BG_STALE is 600 s
    answer(reqFor(3), body => $JPEG);
    is_count(st()->{queued}, 0, 'a page long gone: the queued covers are dropped, not started');
    is_count(scalar(@REQS), 6, 'no download for them');
    ok(!exists $CF->can('_snapshot')->()->{ SRC(7) }, 'and their jobs are forgotten (the next draw asks again)');
    $main::TOFF = 0;
    reset_all();
    @g = ();
    dask($_, \@g) for 1 .. 2;
    dask($_, \@g) for 3 .. 6;                        # four running
    dask($_, \@g) for 7 .. 206;                      # two hundred queued (BG_QUEUE_MAX)
    is_count(st()->{queued}, 200, 'the queue holds BG_QUEUE_MAX');
    my $r = dask(207, \@g);
    ok(defined $r && $r eq '', 'one more is answered like any other past the cap');
    is_count(st()->{queued}, 200, '... but not queued: the queue is full');
    ok(!exists $CF->can('_snapshot')->()->{ SRC(207) }, '... and nothing of it is kept');
});

section('11h. a queued cover somebody waits for starts at once; a running one is joined, and its early url is still cached');
guard(sub {
    reset_all();
    my (@g, @g7, @g3);
    dask($_, \@g) for 1 .. 2;
    dask($_, \@g) for 3 .. 7;                        # 3-6 run, 7 queued
    answer(reqFor(1), body => $JPEG);                 # a held device is answered: a place is free
    my $r7 = dask(7, \@g7);
    ok(!defined $r7, 'a queued cover whose request fits the cap is held ...');
    is_count(st()->{queued}, 0, '... and leaves the queue');
    ok(scalar(grep { $_->{url} eq SRC(7) } @REQS), '... starting at once');
    answer(reqFor(2), body => $JPEG);                 # and another place
    my $r3 = dask(3, \@g3);
    ok(!defined $r3, 'a running background cover with a place free is joined ...');
    answer(reqFor(3), body => $JPEG);
    is_count(scalar(@g3), 1, '... and its waiter is answered by the same download');
    ok($g3[0] =~ m{^file://}, '(the file)');
    ok(scalar(grep { $_->[0] eq PKEY(3) } @SETS), 'and the url answered early is cached too');
    is_count(st()->{running}, 3, 'the slot it held is free again (covers 4-6 still run)');
});

section('11i. what the cache is given: a JPEG or PNG, nothing else; a cache that cannot be written is not fatal');
guard(sub {
    reset_all();
    my @g;
    dask($_, \@g) for 1 .. 2;
    dask(3, \@g);
    answer(reqFor(3), body => $PNG);
    ok(($SETS[0][1]{content_type} // '') eq 'png', 'a PNG is cached as one');
    reset_all();
    @g = ();
    dask($_, \@g) for 1 .. 2;
    dask(3, \@g);
    answer(reqFor(3), type => 'image/jpeg', body => 'GARBAGE');
    is_count(scalar(@SETS), 0, 'bytes that are neither are never cached (the waiters are still answered)');
    reset_all();
    @g = ();
    dask($_, \@g) for 1 .. 2;
    dask(3, \@g);
    {
        no warnings 'redefine';
        local *Slim::Web::ImageProxy::Cache::set = sub { die "cannot write\n" };
        ok(eval { answer(reqFor(3), body => $JPEG); 1 }, 'a cache write that dies is not fatal');
    }
    ok(scalar(grep { /could not be put in the image cache/ } @WARN), '... and is logged');
    is_count(st()->{running}, 0, '... the download is over');
    # A cache that cannot be opened at all: nothing is kept, nothing dies.
    reset_all();
    @g = ();
    dask($_, \@g) for 1 .. 2;
    dask(3, \@g);
    {
        no warnings 'redefine';
        local *Slim::Web::ImageProxy::Cache::new = sub { die "no cache\n" };
        ok(eval { answer(reqFor(3), body => $JPEG); 1 }, 'no cache to write into: nothing dies');
    }
    is_count(scalar(@SETS), 0, '... and nothing is kept');
});

section('11j. the late removal: the resizer\'s entry is removed again, under a key of its own');
guard(sub {
    reset_all();
    my @g;
    wask($REL, '', sub { push @g, $_[0] });
    refuse($REQS[0], '404 Not Found');
    answer($REQS[1], body => 'ORIGINAL');
    my $k1 = $RESIZE[0]{key};
    shrink_inproc($RESIZE[0], $JPEG);
    is_count(scalar(grep { $_ eq $k1 } @REMOVED), 1, 'the entry is removed once it is read');
    $PCACHE{$k1} = { data_ref => \'LATE-DAEMON' };            # the daemon writes it again
    is_count(fire(90), 1, 'and once more SHRINK_LATE later');
    is_count(scalar(grep { $_ eq $k1 } @REMOVED), 2, '... (the late one removed)');
    ok(!exists $PCACHE{$k1}, '... leaving nothing');
    reset_all();
    @g = ();
    wask($REL, '', sub { push @g, $_[0] });
    refuse($REQS[0], '404 Not Found');
    answer($REQS[1], body => 'ORIGINAL');
    my $k2 = $RESIZE[0]{key};
    ok($k1 ne $k2, 'each cut has a key of its own, so a late removal can never take another cut\'s entry');
    ok($k2 =~ m{^imageproxy/}, 'still one the daemon writes');
});

# ---------------------------------------------------------------------------
# THE REVIEW OF 2026-11-25 (1.0.55).
section('13a. a device\'s original is counted in the background limit, or queued behind it');
guard(sub {
    reset_all();
    my @g;
    # Eight rounds of two held gap covers: each 404 released its devices and downloaded
    # its original outside BG_MAX (20 originals in flight against a limit of 4).
    my $n = 0;
    for my $round (1 .. 8) {
        for (1, 2) { $n++; dask($n, \@g) }
        for my $k ($n - 1, $n) { refuse(reqFor($k), '404 Not Found') if reqFor($k) }
    }
    is_count(st()->{running}, 4, 'only BG_MAX originals download at once');
    is_count(st()->{queued}, 12, 'the rest wait behind them');
    is_count(st()->{held}, 0, 'no device waits: every one was answered at its 404');
    is_count(scalar(@g), 16, 'with the placeholder');
    is_count(scalar(grep { m{/front$} } map { $_->{url} } @REQS), 4, 'four originals have been asked for');
    # One landing starts the next, in order, and the count never passes the limit.
    shrink_then(1);
    is_count(st()->{running}, 4, 'the next original starts when one lands');
    is_count(st()->{queued}, 11, '... and the queue is one shorter');
    ok(scalar(grep { $_->{url} eq OR(5) } @REQS), '... in order');
    # A job the warm waits on is the warm's: at once, outside the count, as before.
    reset_all();
    my @w;
    wask(U(1), '', sub { push @w, $_[0] });
    refuse(reqFor(1), '404 Not Found');
    is_count(st()->{running}, 0, 'the warm\'s original is not a background download');
    ok(origFor(1), '... and is asked for at once');
    # With the limit full, a warm's original still starts (it is not queued).
    reset_all();
    @g = ();
    dask($_, \@g) for 1 .. 6;                             # two held, four in the background
    my @w2;
    wask(U(9), '', sub { push @w2, $_[0] });
    refuse(reqFor(9), '404 Not Found');
    ok(origFor(9), 'the limit full: the warm\'s original is still asked for at once');
    # A device and the warm on one cover: the warm's share keeps it going.
    reset_all();
    @g = (); @w = ();
    dask(1, \@g);
    wask(U(1), '', sub { push @w, $_[0] });
    refuse(reqFor(1), '404 Not Found');
    is_count(scalar(@g), 1, 'the device is answered at the 404');
    is_count(scalar(@w), 0, 'the warm still waits');
    is_count(st()->{running}, 0, 'and the original is the warm\'s, not the background\'s');
});

section('13b. the original too large to cut is refused, and not asked for again this day');
guard(sub {
    my $big = 'IMAGE-TOO-BIG';
    my (@g, $h);
    $h = \&wask;
    reset_all();
    local $main::SIZE{"\x89PNG\r\n\x1a\n$big"} = [ 6000, 4300 ];
    $h->($REL, '', sub { push @g, $_[0] });
    refuse($REQS[0], '404 Not Found');
    answer($REQS[1], type => 'image/png', body => "\x89PNG\r\n\x1a\n$big");
    is_count(scalar(@RESIZE), 0, 'a PNG over 25 megapixels never reaches the resizer');
    is_count(scalar(@g), 1, 'its waiter is answered');
    ok(($g[0] // 'undef') eq '', '... with the placeholder');
    is_count(scalar(files_in()), 0, 'nothing is kept on disk');
    is_count(scalar(@SETS), 0, 'and nothing cached');
    # Not asked for again: no download, on any request, for a day.
    my $n = scalar @REQS;
    my @g2;
    my $r = $CF->can('handler')->($REL, '', sub { push @g2, $_[0] });
    ok(defined $r && $r eq '', 'a device that draws it again gets the placeholder at once');
    is_count(scalar(@REQS), $n, '... with no download at all (it was downloading on every draw)');
    $r = $CF->can('handler')->($REL, '100x100_o', sub { push @g2, $_[0] });
    ok(defined $r && $r eq '', 'sized, the same');
    my ($w, $wr) = (0);
    $CF->can('warmDue')->($CF, '/imageproxy/' . do { (my $e = $REL) =~ s/([^A-Za-z0-9\-_.~])/sprintf '%%%02X', ord $1/ge; $e } . '/image.jpg');
    $wr = $CF->can('handler')->($REL, '', sub { $w++ });
    ok(defined $wr && $wr eq '', 'the warm, the same (its miss is held a day as any other)');
    $main::TOFF = 86401;
    $wr = $CF->can('handler')->($REL, '', sub { $w++ });
    is_count(scalar(@REQS), $n + 1, 'a day later it is tried once again');
    $main::TOFF = 0;
    # A PNG at the limit, and a JPEG far over it, are cut as any.
    for my $c ([ 'PNG', "\x89PNG\r\n\x1a\nOK",   [ 5000, 5000 ], 'image/png' ],
               [ 'JPEG', "\xFF\xD8\xFFOK",        [ 9000, 9000 ], 'image/jpeg' ]) {
        my ($what, $body, $wh, $type) = @$c;
        reset_all();
        local $main::SIZE{$body} = $wh;
        my @got;
        $h->($REL, '', sub { push @got, $_[0] });
        refuse($REQS[0], '404 Not Found');
        answer($REQS[1], type => $type, body => $body);
        is_count(scalar(@RESIZE), 1, "$what at " . join('x', @$wh) . ': cut as ever');
    }
    # The table of refused covers is bounded (REFUSED_KEYS 500), the oldest first out.
    reset_all();
    for my $n (1 .. 502) {
        local $main::SIZE{"\x89PNG\r\n\x1a\nB"} = [ 6000, 6000 ];
        wask(U($n), '', sub {});
        refuse($REQS[-1], '404 Not Found');
        answer($REQS[-1], type => 'image/png', body => "\x89PNG\r\n\x1a\nB");
    }
    is_count(st()->{refused}, 500, 'the table of refused covers is bounded');
    my @again1;
    my $fresh = $CF->can('handler')->(U(502), '', sub { push @again1, $_[0] });
    ok(defined $fresh && $fresh eq '', 'the newest is still refused');
    # A JPEG over 100 MP is refused too; one whose size cannot be read is not.
    reset_all();
    my @got;
    local $main::SIZE{"\xFF\xD8\xFFHUGE"} = [ 20000, 10000 ];
    $h->($REL, '', sub { push @got, $_[0] });
    refuse($REQS[0], '404 Not Found');
    answer($REQS[1], body => "\xFF\xD8\xFFHUGE");
    is_count(scalar(@RESIZE), 0, 'a 200 megapixel JPEG is refused');
    reset_all();
    $h->($REL, '', sub { push @got, $_[0] });
    refuse($REQS[0], '404 Not Found');
    answer($REQS[1], body => "\xFF\xD8\xFFUNREADABLE");
    is_count(scalar(@RESIZE), 1, 'a size that cannot be read: cut as ever');
});

section('13c. the warm\'s own request is the warm\'s even when a device got in first');
guard(sub {
    # Announced, then a device asks first: it takes the token and is the warm's in name;
    # the warm's own request, next, must not be treated as a device (answered '' by the
    # cap, it held its cover a day).
    reset_all();
    my (@dev, @warm, @late);
    dask($_, \@dev) for 901 .. 902;                        # the cap full
    (my $e = U(903)) =~ s/([^A-Za-z0-9\-_.~])/sprintf '%%%02X', ord $1/ge;
    $CF->can('warmDue')->($CF, "/imageproxy/$e/image.jpg");
    my $rd = dask(903, \@late);
    ok(!defined $rd, 'a device that gets in first is held like the warm\'s');
    my $rw = $CF->can('handler')->(U(903), '', sub { push @warm, $_[0] });
    ok(!defined $rw, 'the warm\'s own request is still the warm\'s: held, not capped');
    is_count(st()->{held}, 2, 'neither counts against the cap (the two device ones do)');
    # ... and only one: a third request for it is a device's.
    my @third;
    my $rt = dask(903, \@third);
    ok(defined $rt && $rt eq '', 'the next request is a device\'s: past the cap, the placeholder');
    # The normal order: the warm first. A device within the second is the warm's too, once.
    reset_all();
    @dev = (); my (@w1, @d1, @d2);
    dask($_, \@dev) for 901 .. 902;
    $CF->can('warmDue')->($CF, "/imageproxy/$e/image.jpg");
    my $rw1 = $CF->can('handler')->(U(903), '', sub { push @w1, $_[0] });
    ok(!defined $rw1, 'the warm in its turn: held');
    my $rd1 = dask(903, \@d1);
    ok(!defined $rd1, 'a device in the next second joins it once (the cost of the race)');
    my $rd2 = dask(903, \@d2);
    ok(defined $rd2 && $rd2 eq '', '... and only once');
    # Grace over: the second request is a device's.
    reset_all();
    my @x;
    $CF->can('warmDue')->($CF, "/imageproxy/$e/image.jpg");
    $CF->can('handler')->(U(903), '', sub { push @x, $_[0] });
    $main::TOFF = 2;                                       # WARM_GRACE is 1 s
    my @y;
    $CF->can('handler')->(U(903), '', sub { push @y, $_[0] });
    is_count(st()->{held}, 1, 'a second after the grace, a request is a device\'s');
    $main::TOFF = 0;
    # A token nobody used leaves nothing once swept (the spent table is bounded).
    reset_all();
    for my $n (1 .. 201) {
        my $q = U($n); $q =~ s/([^A-Za-z0-9\-_.~])/sprintf '%%%02X', ord $1/ge;
        $CF->can('warmDue')->($CF, "/imageproxy/$q/image.jpg");
        $CF->can('handler')->(U($n), '', sub {});
    }
    $main::TOFF = 3;
    my $q = U(500); $q =~ s/([^A-Za-z0-9\-_.~])/sprintf '%%%02X', ord $1/ge;
    $CF->can('warmDue')->($CF, "/imageproxy/$q/image.jpg");
    is_count(st()->{spent}, 0, 'expired grace entries are swept');
    $main::TOFF = 0;
});

section('13d. a queued cover asked for again is not stale');
guard(sub {
    reset_all();
    my @g;
    dask($_, \@g) for 1 .. 2;                              # two held
    dask($_, \@g) for 3 .. 9;                              # 4 run, 3 queue (7,8,9)
    is_count(st()->{queued}, 3, 'precondition: three queued');
    $main::TOFF = 599;                                     # BG_STALE is 600 s
    my @again;
    dask(8, \@again);                                      # drawn again, still past the cap
    $main::TOFF = 700;                                     # 700 s after the first queueing, 101 s after the redraw
    answer(reqFor(3), body => $JPEG);
    ok(!exists $CF->can('_snapshot')->()->{ SRC(7) }, 'the one nobody drew again is dropped ...');
    ok(scalar(grep { $_->{url} eq SRC(8) } @REQS), '... but the one drawn again was started');
    is_count(st()->{queued}, 1, '... (9 still waits its turn)');
    answer(reqFor(4), body => $JPEG);
    ok(!scalar(grep { $_->{url} eq SRC(9) } @REQS), '... and, undrawn and as old, is dropped in its turn');
    is_count(st()->{queued}, 0, 'the queue is empty');
    $main::TOFF = 0;
});

section('13e. no device is held longer than HOLD_SECS; what it was waiting for carries on, and is counted');
guard(sub {
    # A quick failure: the devices stay held through the retry and get the cover.
    reset_all();
    my (@g1, @g2);
    dask(1, \@g1); dask(2, \@g2);
    my ($r1, $r2) = (reqFor(1), reqFor(2));
    refuse($r1, '500 Internal Server Error');
    is_count(st()->{held}, 2, 'a first try failed in a moment: still held through the retry');
    is_count(scalar(@g1), 0, 'no answer yet');
    fire(2);
    my ($again) = grep { $_->{url} eq SRC(1) && $_ != $r1 } @REQS;
    answer($again, body => $JPEG);
    is_count(scalar(@g1), 1, '... and answered with the cover that came of it');
    is_count(scalar(grep { abs($_->{in} - 10) < 0.5 } live_timers()), 2, '(each held request has its own limit, HOLD_SECS)');
    # An answered request: its limit firing later changes nothing.
    is_count(fire(10), 2, 'the limits fire');
    is_count(scalar(@g1), 1, '... an answered request is not answered again');
    is_count(scalar(grep { $_->[0] eq PKEY(1) } @SETS), 0, '... and owes nothing (its own cover went to the proxy)');
    # An answered request is let go of at once, not kept until its limit fires.
    reset_all();
    {
        my $kept = { mark => 1 };
        my $weak = $kept;
        Scalar::Util::weaken($weak);
        my $cb = do { my $o = $kept; sub { my $x = $o } };
        $CF->can('handler')->(U(1), '', $cb);
        undef $cb; undef $kept;
        answer(reqFor(1), body => $JPEG);
        ok(!defined $weak, 'an answered request is released with its callback, not held until the limit fires');
    }
    # A hung cover: both devices are answered at HOLD_SECS, nothing is started, and the
    # covers still land for the next draw.
    reset_all();
    @g1 = (); @g2 = ();
    dask(1, \@g1); dask(2, \@g2);
    my $n = scalar @REQS;
    is_count(fire(10), 2, 'HOLD_SECS later ...');
    is_count(st()->{held}, 0, 'no device is held');
    is_count(scalar(@g1) + scalar(@g2), 2, 'both have the placeholder');
    ok($g1[0] eq '' && $g2[0] eq '', "... ('')");
    is_count(st()->{released}, 2, 'their tries are counted as released');
    is_count(scalar(@REQS), $n, 'nothing new is started by it');
    answer(reqFor(1), body => $JPEG);
    ok(scalar(grep { $_->[0] eq PKEY(1) } @SETS), 'the cover lands for the next draw (the cache)');
    is_count(st()->{released}, 1, '... and is counted no more');
    answer(reqFor(2), body => $JPEG);
    is_count(st()->{released}, 0, '(none left)');
    # A stalled archive: held and released together never pass RELEASED_MAX.
    reset_all();
    my @g;
    my @late;
    dask($_, \@g) for 1, 2;
    fire(10);
    dask($_, \@g) for 3, 4;                                 # two more, 2 released + 2 held
    is_count(st()->{held} + st()->{released}, 4, 'two released, two held: the limit');
    my $r5 = dask(5, \@late);
    ok(defined $r5 && $r5 eq '', 'the next device is past it: the placeholder at once');
    is_count(st()->{running}, 1, '... its cover downloads in the background');
    fire(10);                                                # 3 and 4 released: 4 released
    is_count(st()->{released}, 4, 'four released');
    my @l2;
    my $r6 = dask(6, \@l2);
    ok(defined $r6 && $r6 eq '', 'four released and none held: still past it');
    is_count(st()->{held}, 0, 'nothing new is held');
    is_count(st()->{released}, 4, 'and it never grows past four');
    # A released cover lands: a place is free.
    answer(reqFor(1), body => $JPEG);
    my @l3;
    my $r7 = dask(7, \@l3);
    ok(!defined $r7, 'one landed: a device is held again');
    # Held and released are counted TOGETHER: three released and one held is the limit.
    reset_all();
    @g = (); @late = ();
    dask($_, \@g) for 1, 2;
    fire(10);
    dask(3, \@g);
    fire(10);
    is_count(st()->{released}, 3, 'three released');
    ok(!defined dask(4, \@g), 'one more fits: held');
    my $r5b = dask(5, \@late);
    ok(defined $r5b && $r5b eq '', 'and the next is past the limit, with only one held');
    # A released try that then fails: its retry is a background download.
    reset_all();
    @g = (); @late = ();
    dask(1, \@g); dask(2, \@g);
    fire(10);
    refuse(reqFor(1), 'Timed out');
    is_count(st()->{released}, 2, 'still in flight for the purpose of the count until its retry');
    fire(2);
    is_count(st()->{released}, 1, 'its retry is not released but ...');
    is_count(st()->{running}, 1, '... the background\'s (counted)');
    my @hung2 = grep { $_->{url} eq SRC(1) } @REQS;
    is_count(scalar(@hung2), 2, '(one retry)');
    answer($hung2[1], body => $JPEG);
    ok(scalar(grep { $_->[0] eq PKEY(1) } @SETS), 'and the retry\'s cover is cached');
    is_count(st()->{running}, 0, 'its slot is free');
    # ... and with the background full it waits its turn.
    reset_all();
    @g = ();
    dask(1, \@g); dask(2, \@g);
    dask($_, \@g) for 3 .. 6;                                # four background
    fire(10);
    refuse(reqFor(1), 'Timed out');
    fire(2);
    is_count(st()->{running}, 4, 'the background is full: the retry is queued');
    is_count(st()->{queued}, 1, '... not run beside it');
    # The warm is never released, whoever else asked.
    reset_all();
    my @w;
    wask(U(5), '', sub { push @w, $_[0] });
    is_count(fire(10), 0, 'the warm has no limit');
    is_count(scalar(@w), 0, 'it still waits');
    answer(reqFor(5), body => $JPEG);
    is_count(scalar(@w), 1, '... and gets its cover');
    # A device and the warm on one cover: the device goes, the warm's job is not released.
    reset_all();
    @w = (); @g = ();
    dask(5, \@g);
    wask(U(5), '', sub { push @w, $_[0] });
    fire(10);
    is_count(scalar(@g), 1, 'the device is answered');
    is_count(scalar(@w), 0, 'the warm still waits');
    is_count(st()->{released}, 0, 'the warm\'s download is not counted as released');
    # A device that joins a released cover waits on it, with a limit of its own.
    reset_all();
    @g = ();
    dask(1, \@g);
    fire(10);
    is_count(st()->{released}, 1, 'released');
    my @again2;
    my $ra = dask(1, \@again2);
    ok(!defined $ra, 'asked for again: held');
    is_count(st()->{released}, 0, '... and counted as held, not released');
    is_count(st()->{held}, 1, '(held)');
    is_count(fire(10), 1, 'its own limit');
    is_count(st()->{released}, 1, '... releases it again');
    is_count(scalar(@again2), 1, 'it has the placeholder');
    # A second device with time left keeps the job somebody's.
    reset_all();
    @g = (); @late = ();
    dask(1, \@g);
    $main::TOFF = 8;                                         # the second asks 8 s later
    dask(1, \@late);
    $main::TOFF = 0;
    # In the order they were set (the first device's first; both are HOLD_SECS long).
    my @due = grep { $_->{in} > 9 && $_->{in} < 11 } live_timers();
    is_count(scalar(@due), 2, 'two limits');
    $due[0]{live} = 0; $due[0]{code}->(undef);               # the first device's
    is_count(scalar(@g), 1, 'the first is answered');
    is_count(scalar(@late), 0, 'the second still waits');
    is_count(st()->{released}, 0, '... so it is somebody\'s');
    $due[1]{live} = 0; $due[1]{code}->(undef);
    is_count(st()->{released}, 1, 'and released when the last one goes');
    # A device waiting on a background download: at its limit it goes, the download is the
    # background's still.
    reset_all();
    @g = (); @late = ();
    dask($_, \@g) for 1, 2;
    dask($_, \@g) for 3 .. 4;                                # two background
    answer(reqFor(1), body => $JPEG);
    my $r3 = dask(3, \@late);
    ok(!defined $r3, 'a place is free: joined to its background download');
    fire(10);
    is_count(scalar(@late), 1, 'at its limit it is answered');
    is_count(st()->{released}, 1, 'cover 2 only (cover 3 is the background\'s still)');
    is_count(st()->{running}, 2, '(two background downloads)');
});

section('13f. a JPEG turned by its EXIF is fitted as it is displayed');
guard(sub {
    # APP1 Exif, one IFD0 entry (Orientation), in either byte order.
    my $exif = sub {
        my ($o, $big) = @_;
        my $t = $big ? pack('a2nN', 'MM', 42, 8) . pack('n', 1) . pack('nnNnn', 0x0112, 3, 1, $o, 0) . pack('N', 0)
                     : pack('a2vV', 'II', 42, 8) . pack('v', 1) . pack('vvVvv', 0x0112, 3, 1, $o, 0) . pack('V', 0);
        my $seg = "Exif\0\0" . $t;
        return "\xFF\xD8\xFF\xE0" . pack('n', 16) . ("\0" x 14)
             . "\xFF\xE1" . pack('n', length($seg) + 2) . $seg
             . "\xFF\xDA\0\0";
    };
    my $cs = $CF->can('_cutSpec');
    my $or = $CF->can('_orientation');
    for my $big (0, 1) {
        my $e = $big ? 'MM' : 'II';
        for my $o (1 .. 8) { ok($or->(\$exif->($o, $big)) == $o, "$e orientation $o is read") }
    }
    # 4032x3024 stored, orientation 6: displayed 3024x4032 -> the width that fits its height.
    my $six = $exif->(6, 0) . 'P';
    local $main::SIZE{$six} = [ 4032, 3024 ];
    ok($cs->(\$six) eq '375x500_o.jpg', 'turned a quarter: the displayed 3024x4032 is fitted (375x500)');
    my $one = $exif->(1, 1) . 'P';
    local $main::SIZE{$one} = [ 4032, 3024 ];
    ok($cs->(\$one) eq '500x375_o.jpg', 'not turned: as stored');
    my $three = $exif->(3, 1) . 'P';
    local $main::SIZE{$three} = [ 4032, 3024 ];
    ok($cs->(\$three) eq '500x375_o.jpg', 'turned half a turn: the sides are the same');
    # Anything that cannot be read is not turned.
    for my $c ([ 'a PNG', "\x89PNG\r\n\x1a\nP" ], [ 'a JPEG with no EXIF', "\xFF\xD8\xFF\xDA\0\0P" ],
               [ 'an empty body', '' ], [ 'a JPEG cut off in its header', "\xFF\xD8\xFF\xE1\x00\x40Exif\0\0II" ],
               [ 'a nonsense orientation', $exif->(9, 0) ], [ 'a bare SOI', "\xFF\xD8" ]) {
        ok($or->(\$c->[1]) == 1, "$c->[0]: 1 (as stored)");
    }
    ok($or->(undef) == 1 && $or->('x') == 1, 'and something that is not a reference');
});

# ---------------------------------------------------------------------------
# A SIZED REQUEST IS CUT FROM THE UNSIZED COVER THE PROXY ALREADY HOLDS (1.0.54,
# Simon 2026-11-24: "agreed"). Live 2026-11-24 on 1.0.53: the Default web skin's
# `_100x100_o` for a cover with no thumbnail got the placeholder on every draw more
# than FILE_TTL apart, though the cover sat in the proxy's cache unsized.
sub sask  { my ($n, $spec, $got) = @_; return $CF->can('handler')->(U($n), $spec, sub { push @$got, $_[0] }) }
sub fpath { my ($r) = @_; (my $p = $r // '') =~ s{^file://}{}; return $p }

section('12a. a sized request for a cover the proxy holds unsized: a file of that copy at once, no download, nothing held');
guard(sub {
    reset_all();
    $PCACHE{ PKEY(1) } = { content_type => 'jpg', mtime => 0, data_ref => \$JPEG };
    my @g;
    my $r = sask(1, '100x100_o', \@g);
    ok(defined $r && $r =~ m{^file://}, 'answered at once with a file: url (LMS cuts the size from it)');
    ok((read_file(fpath($r)) // '') eq $JPEG, 'the file holds the cached cover, byte for byte');
    is_count(scalar(@REQS), 0, 'nothing is downloaded');
    is_count(st()->{held}, 0, 'no request is held');
    is_count(scalar(@g), 0, 'no callback is owed');
    is_count(count_timers(120), 1, 'the file is kept FILE_TTL, as a download is');
    my $r2 = sask(1, '300x300_f.jpg', []);
    ok(defined $r2 && $r2 eq $r, 'another size meanwhile gets the same file');
    fire(120);
    ok(!-e fpath($r), 'and FILE_TTL later the file is gone');
    reset_all();
    $PCACHE{ PKEY(2) } = { content_type => 'png', mtime => 0, data_ref => \$PNG };
    my $r3 = sask(2, '50x50_o', []);
    ok(defined $r3 && $r3 =~ m{^file://} && (read_file(fpath($r3)) // '') eq $PNG, 'a PNG entry serves the same way');
    is_count(scalar(@REQS), 0, '(no download)');
    reset_all();
    dask($_, []) for 1 .. 2;                         # two held: the cap is full
    $PCACHE{ PKEY(3) } = { content_type => 'jpg', mtime => 0, data_ref => \$JPEG };
    my $r4 = sask(3, '100x100_o', []);
    ok(defined $r4 && $r4 =~ m{^file://}, 'with the cap full, a sized request whose cover is cached gets the cover, not the placeholder');
    is_count(st()->{held}, 2, '... and is not counted against it');
});

section('12b. an unsized request never reads the cache (it reaches the handler only when that entry is missing)');
guard(sub {
    for my $spec ('', '.jpg', '.png', '.jpeg', undef) {
        reset_all();
        $PCACHE{ PKEY(1) } = { content_type => 'jpg', mtime => 0, data_ref => \$JPEG };
        my $gets = 0;
        no warnings 'redefine';
        local *Slim::Web::ImageProxy::Cache::get = sub { $gets++; return $PCACHE{ $_[1] } };
        my $r = $CF->can('handler')->(U(1), $spec, sub {});
        my $s = defined $spec ? "'$spec'" : 'undef';
        ok(!defined $r && $gets == 0 && scalar(@REQS) == 1, "spec $s: held and downloaded as before, the cache not read");
    }
});

section('12c. a sized request with no usable entry takes the old road: held, its thumbnail downloaded');
guard(sub {
    my $empty = '';
    my @cases = (
        [ 'no entry',               sub { } ],
        [ 'an entry not an image',  sub { $PCACHE{ PKEY(1) } = { content_type => 'jpg', data_ref => \'<html>busy</html>' } } ],
        [ 'an empty entry',         sub { $PCACHE{ PKEY(1) } = { content_type => 'jpg', data_ref => \$empty } } ],
        [ 'an entry with no data',  sub { $PCACHE{ PKEY(1) } = { content_type => 'jpg' } } ],
    );
    for my $c (@cases) {
        reset_all();
        $c->[1]->();
        my $r = sask(1, '100x100_o', []);
        ok(!defined $r && scalar(@REQS) == 1 && $REQS[0]{url} eq SRC(1), "$c->[0]: held, its thumbnail downloaded");
        is_count(scalar(files_in()), 0, "$c->[0]: no file written");
    }
    for my $c ([ 'a cache read that dies', 'get' ], [ 'no cache at all', 'new' ]) {
        reset_all();
        $PCACHE{ PKEY(1) } = { content_type => 'jpg', data_ref => \$JPEG };
        no strict 'refs';
        no warnings 'redefine';
        local *{"Slim::Web::ImageProxy::Cache::$c->[1]"} = sub { die "broken\n" };
        my $r;
        ok(eval { $r = sask(1, '100x100_o', []); 1 } && !defined $r && scalar(@REQS) == 1, "$c->[0]: the old road, nothing dies");
    }
    reset_all();
    $PCACHE{ PKEY(1) } = { content_type => 'jpg', data_ref => \$JPEG };
    my $keep = $CACHEDIR;
    $CACHEDIR = undef;
    my $r;
    ok(eval { $r = sask(1, '100x100_o', []); 1 } && !defined $r && scalar(@REQS) == 1, 'no folder to keep it in: the old road');
    $CACHEDIR = $keep;
});

section('12d. an extensionless url: its key is image.png, and the bare form LMS also reads');
guard(sub {
    (my $u = U(3)) =~ s/\.jpg$//;
    for my $c ([ "imageproxy/$u/image.png", 'image.png' ], [ "imageproxy/$u/image", 'image (no .png)' ]) {
        reset_all();
        $PCACHE{ $c->[0] } = { content_type => 'jpg', data_ref => \$JPEG };
        my $r = $CF->can('handler')->($u, '100x100_o', sub {});
        ok(defined $r && $r =~ m{^file://} && !@REQS, "found under <url>/$c->[1]");
    }
});

section('12e. the live case: a sized draw of a cover with no thumbnail gets it on the next draw, however late');
guard(sub {
    reset_all();
    my @g1;
    my $r1 = sask(5, '100x100_o', \@g1);
    ok(!defined $r1, 'the first sized draw is held while the thumbnail is tried');
    refuse(reqFor(5), '404 Not Found');
    ok(scalar(@g1) == 1 && $g1[0] eq '', '... and gets the placeholder at its 404');
    answer(origFor(5), body => 'ORIGINAL');
    shrink_inproc($RESIZE[0], $JPEG);
    ok(scalar(grep { $_->[0] eq PKEY(5) } @SETS), 'the cut cover goes into the cache unsized');
    fire(120);
    is_count(scalar(files_in()), 0, 'FILE_TTL later our file is gone (1.0.53 stopped here: the placeholder again)');
    my $n = scalar @REQS;
    my $r2 = sask(5, '100x100_o', []);
    ok(defined $r2 && $r2 =~ m{^file://}, 'the next sized draw, however late, gets the cover at once');
    is_count(scalar(@REQS) - $n, 0, '... with no download');
    ok((read_file(fpath($r2)) // '') eq $JPEG, '... the cut cover');
});

print "\n" . ('=' x 74) . "\n$pass passed, $fail failed.\n";
exit($fail ? 1 : 0);
