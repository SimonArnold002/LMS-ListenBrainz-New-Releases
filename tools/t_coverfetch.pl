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
        Slim/Utils/ImageResizer.pm Slim/Web/ImageProxy.pm
    );
}

# LMS's resizer and the proxy's cache, LMS-shaped (9.1 ImageResizer::resize and
# gdresized.pl): ->resize($file, $cachekey, $spec, $cb, $cache) answers EITHER the
# data (in-process: sync_resize -> $cb->(\$data, $format), the data also written
# under the key) OR nothing (the daemon: written under the key, then
# $cb->(undef, undef, 1)). Each call is recorded with the file's bytes at that
# moment; the test answers it by hand.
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
    sub remove { my ($s, $k) = @_; push @REMOVED, $k; delete $PCACHE{$k}; return 1 }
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
    @RESIZE = (); %PCACHE = (); @REMOVED = ();
    $DIE_ON_GET = 0;
    my $dir = File::Spec->catdir($CACHEDIR, 'ListenBrainzFreshReleasesCovers');
    if (opendir(my $dh, $dir)) { unlink map { File::Spec->catfile($dir, $_) } grep { !/^\./ } readdir $dh; closedir $dh }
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
    my $h = $CF->can('handler');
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
    my $h = $CF->can('handler');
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
    my $h = $CF->can('handler');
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
    my $h = $CF->can('handler');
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
    my $h = $CF->can('handler');
    my (@got1, @got3);
    # Continues 10b: two waiters on $SRCU, the original's GET out.
    answer($REQS[1], body => 'ORIGINAL-6MB');
    is_count(scalar(@RESIZE), 1, "LMS's resizer is asked once");
    my $r = $RESIZE[0] // {};
    # `_o` (width only), never `_m`/`_p`/`_F`: those resize with keep_aspect, which
    # pads a non-square original to the square in black (code review 2026-11-24).
    ok(($r->{spec} // '') eq '500x500_o.jpg', 'for SOURCE_SIZE wide (_o: the shape kept, never padded), as JPEG');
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
    my $h = $CF->can('handler');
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
    my $h = $CF->can('handler');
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
    my $h = $CF->can('handler');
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
    my $h = $CF->can('handler');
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

print "\n" . ('=' x 74) . "\n$pass passed, $fail failed.\n";
exit($fail ? 1 : 0);
