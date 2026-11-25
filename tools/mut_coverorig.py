#!/usr/bin/env python3
"""Planted bugs for the cover fallback (2026-11-24, Simon: "fall back to original and resize in LMS
if need be"): a thumbnail 404 asks for the cover's ORIGINAL (`/front`), LMS's resizer cuts it to
SOURCE_SIZE, the cut cover lands as the thumbnail would have, and the original's file and the
resizer's cache entry are removed (CoverFetch::originalUrl, the 404 branch of _download's $end,
_fromOriginal, _shrink; ledger notes `THE ARCHIVE HAS NO THUMBNAILS FOR COVERS UPLOADED SINCE
2026-11-11`).

Each bug goes into its own COPY of CoverFetch.pm (never the tree); tools/t_coverfetch.pl then runs
against that copy (LBF_COVERFETCH). CAUGHT when the suite fails or exits non-zero; SURVIVED otherwise;
MISSING when the bug's text is not found exactly once. The unchanged copy must pass first. Exits 0
only when every bug is caught.
    python3 -I tools/mut_coverorig.py
"""
import os, shutil, subprocess, sys, tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SUITE = 'tools/t_coverfetch.pl'
SUITE_S = 60

BRANCH = "if ($why =~ /\\b404\\b/ && !$job->{orig}) {"
SWITCH = "@$job{qw(orig fetch attempts)} = (1, $o, 0);"
LAND = "return ($job->{orig} ? _fromOriginal($job, $ref) : _landed($job, $ref)) if $ref;"
SPEC = 'return "${tw}x${th}_o.jpg";'
FALLBACK = "return SOURCE_SIZE . 'x' . SOURCE_SIZE . '_o.jpg' unless $w && $h && $w > 0 && $h > 0;"
RETRY = "if ($job->{attempts} < 2 && $why !~ /\\b404\\b/ && !($job->{orig} && _finalType($why))) {"
READBACK = ("        unless (ref $body eq 'SCALAR' && length $$body) {\n"
            "            my $c = $cache ? eval { $cache->get($key) } : undef;\n"
            "            $body = ref $c eq 'HASH' ? $c->{data_ref} : undef;\n"
            "        }\n")

BUGS = [
    ("no fallback: a thumbnail 404 ends it (as before)",
     [(BRANCH, "if (0) {")]),
    ("the fallback taken on ANY failure, not only a 404",
     [(BRANCH, "if (!$job->{orig}) {")]),
    ("the original's own 404 sends it round again",
     [(BRANCH, "if ($why =~ /\\b404\\b/) {")]),
    ("the original asked for RETRY_GAP later, not at once",
     [("                _continue($job);\n                return;\n            }\n        }",
       "                _later(RETRY_GAP, sub { _continue($job) });\n                return;\n            }\n        }")]),
    ("the original gets no retry of its own (attempts not reset)",
     [(SWITCH, "@$job{qw(orig fetch)} = (1, $o);")]),
    ("the original handed over WHOLE, never resized",
     [(LAND, "return _landed($job, $ref) if $ref;")]),
    ("the resize asked with no size (an unsized cut = the original)",
     [(SPEC, "return '.jpg';"), (FALLBACK, "return '.jpg' unless $w && $h && $w > 0 && $h > 0;")]),
    # Code review 2026-11-24.
    ("the shrink FITTED (_m): a non-square original padded to the square in black",
     [(SPEC, 'return "${tw}x${th}_m.jpg";'), (FALLBACK, "return SOURCE_SIZE . 'x' . SOURCE_SIZE . '_m.jpg' unless $w && $h && $w > 0 && $h > 0;")]),
    # Second review 2026-11-24: fitted by the LONGER side, never enlarged, the size read.
    ("a portrait cut 500 wide (1.0.50: 3024x4032 -> 500x667)",
     [("my $long  = $w > $h ? $w : $h;", "my $long  = $w;")]),
    ("a small original enlarged to the box",
     [("my $scale = $long > SOURCE_SIZE ? SOURCE_SIZE / $long : 1;", "my $scale = SOURCE_SIZE / $long;")]),
    ("the original's size never read (always 500 wide)",
     [("my ($w, $h) = eval { require Slim::Utils::GDResizer; Slim::Utils::GDResizer->getSize($ref) };",
       "my ($w, $h) = (0, 0);")]),
    ("the size read but the cut given the box, not the fit",
     [("    _shrink($orig, _cutSpec($ref), sub {", "    _shrink($orig, SOURCE_SIZE . 'x' . SOURCE_SIZE . '_o.jpg', sub {")]),
    ("a non-image original (a PDF) downloaded a second time",
     [(RETRY, "if ($job->{attempts} < 2 && $why !~ /\\b404\\b/) {")]),
    ("every non-image original final, an error page included (1.0.50)",
     [(RETRY, "if ($job->{attempts} < 2 && $why !~ /\\b404\\b/ && !($job->{orig} && $why =~ /^not an image/)) {")]),
    ("_finalType taking a text page or an empty image as final",
     [("    return $type =~ m{^\\s*(?:text|image)/}i ? 0 : 1;", "    return 1;")]),
    ("_finalType taking no type as final",
     [("    return 0 unless defined $type && length $type;", "")]),
    ("no non-image is retried, the thumbnail's included",
     [(RETRY, "if ($job->{attempts} < 2 && $why !~ /\\b404\\b/ && $why !~ /^not an image/) {")]),
    ("the resizer's key does not start imageproxy (the daemon writes the wrong cache)",
     [("use constant SHRINK_KEY      => 'imageproxy/lbf-cover-shrink/';",
       "use constant SHRINK_KEY      => 'lbf-cover-shrink/';")]),
    ("the daemon's answer never read back from the cache",
     [(READBACK, "")]),
    ("the resizer's cache entry left behind",
     [("        eval { $cache->remove($key); 1 } if $cache;\n", "")]),
    ("the original's file left on disk",
     [("        unlink $orig;\n", "")]),
    ("no watchdog on the resize",
     [("    _later(SHRINK_WATCHDOG, sub { $finish->() });\n", "")]),
    ("a late resizer answer acted on twice",
     [("        return if $called++;\n", "        $called++;\n")]),
    ("init leaves a leftover original",
     [("grep { /^[0-9a-f]{32}(?:\\.orig)?\\.jpg(?:\\.part)?$/ }", "grep { /^[0-9a-f]{32}\\.jpg(?:\\.part)?$/ }")]),
    ("the original saved over the thumbnail's own file name",
     [("    my $orig = _saveFile($src, $ref, 'orig');", "    my $orig = _saveFile($src, $ref);")]),
    # The device rules, the queue and the image cache (1.0.53).
    ("no cap: every device request held",
     [("_heldDevices() >= HOLD_MAX\n                              || _heldDevices() + _releasedJobs() >= RELEASED_MAX", "0")]),
    ("the cap one over (three held)",
     [("_heldDevices() >= HOLD_MAX", "_heldDevices() > HOLD_MAX")]),
    ("a device asked while the original downloads is held",
     [("if ($kind eq 'device' && ($job->{orig} || _heldDevices() >= HOLD_MAX", "if ($kind eq 'device' && (_heldDevices() >= HOLD_MAX")]),
    ("the cap counts the warm's requests",
     [("grep { $_->[1] eq 'device' } @{ $j->{waiters} }", "grep { 1 } @{ $j->{waiters} }")]),
    ("the warm is treated as a device (its token ignored)",
     [("my $kind = _takeWarm($src) ? 'warm' : 'device';", "my $kind = 'device';")]),
    ("a token never expires",
     [("    @$list = grep { $_ > $now } @$list;\n", "")]),
    ("a token is never spent",
     [("    my $hit = shift @$list;", "    my $hit = $list->[0];")]),
    ("no device released at a 404 (they wait for the original)",
     [("                _releaseDevices($job);\n", "")]),
    ("the warm released at a 404 too",
     [("push @{ $w->[1] eq 'device' ? \\@go : \\@keep }, $w", "push @go, $w")]),
    ("a device answered at the 404 loses its url (its cover never cached)",
     [("        $job->{ahead}{ $w->[2] } = 1;\n", "")]),
    ("a past-cap device loses its url",
     [("        $job->{ahead}{$url} = 1;\n", "")]),
    ("nothing is put in the image cache",
     [("    _fillCache($job, $ref);\n    _answer($job, $file);", "    _answer($job, $file);")]),
    ("the proxy's key wrong (always image.png)",
     [("    return \"imageproxy/$url/image$ext\";", "    return \"imageproxy/$url/image.png\";")]),
    ("bytes that are neither JPEG nor PNG cached as JPEG",
     [("    return unless $type;\n", "    $type ||= 'jpg';\n")]),
    ("no background limit: every past-cap cover starts at once",
     [("    if ($bgRunning < BG_MAX) { _bgStart($job); return }", "    _bgStart($job); return;")]),
    ("the background queue unbounded",
     [("    if (@bgQueue >= BG_QUEUE_MAX) {", "    if (0) {")]),
    ("a finished background download keeps its slot",
     [("        $bgRunning--;\n", "")]),
    ("the queue never pumped when a download ends",
     [("    _bgNext();\n    return;\n}\n\n# ---------------------------------------------------------------------------\n# The files:",
       "    return;\n}\n\n# ---------------------------------------------------------------------------\n# The files:")]),
    ("a stale queued cover is started anyway",
     [("            if (Time::HiRes::time() - $at > BG_STALE) {", "            if (0) {")]),
    ("a queued cover somebody waits for stays in the queue",
     [("    if (@{ $job->{waiters} }) {\n        if ($job->{queued}) {", "    if (@{ $job->{waiters} } && !$job->{queued}) {\n        if ($job->{queued}) {")]),
    ("expired announcements never swept",
     [("    if (keys %warmDue > WARM_DUE_KEYS) {", "    if (0) {")]),
    ("no late removal of the resizer's entry",
     [("        _later(SHRINK_LATE, sub { eval { $cache->remove($key); 1 } if $cache });\n", "")]),
    ("each cut shares one key (a late removal can take another cut's entry)",
     [("    my $key   = SHRINK_KEY . (++$shrinkSeq) . '-' . _fileName($path);", "    my $key   = SHRINK_KEY . _fileName($path);")]),
    # 1.0.54 (Simon 2026-11-24, "agreed"): a sized request is cut from the unsized cover
    # the proxy's cache holds (_sized, _fromCache).
    ("a sized request never looks in the cache (1.0.53)",
     [("    if (_sized($spec)) {\n        my $file = _fromCache($url, $src);", "    if (0) {\n        my $file = _fromCache($url, $src);")]),
    ("every request looks in the cache, unsized too",
     [("return defined $spec && length $spec && $spec !~ /^\\.(?:png|jpe?g)/i ? 1 : 0;", "return 1;")]),
    ("an unsized `.jpeg` taken for a size",
     [("$spec !~ /^\\.(?:png|jpe?g)/i", "$spec !~ /^\\.(?:png|jpg)/i")]),
    ("the bare key (no .png) never read",
     [("    if (!$hit && $key =~ /^(.*)\\.png$/) {", "    if (0) {")]),
    ("any cached bytes used, not only an image",
     [("return undef unless ref $ref eq 'SCALAR' && defined $$ref && $$ref =~ /^(?:\\xFF\\xD8|\\x89PNG)/;",
       "return undef unless ref $ref eq 'SCALAR' && defined $$ref;")]),
    ("the cached copy's file never deleted",
     [("    unless ($file) { unlink $path; return undef }\n    _later(FILE_TTL, sub { unlink $path });\n",
       "    unless ($file) { unlink $path; return undef }\n")]),
    ("the cache looked in under the wrong key (the source url's)",
     [("    my $key = _proxyKey($url);\n    my $hit", "    my $key = _proxyKey($src);\n    my $hit")]),
    ("a sized request with no cached cover answered undef with nothing started (held for ever)",
     [("        my $file = _fromCache($url, $src);\n        return $file if $file;",
       "        my $file = _fromCache($url, $src);\n        return $file;")]),
    # 1.0.55 (review 2026-11-25).
    ("a released job's original outside the background limit (1.0.54)",
     [("    if (@{ $job->{waiters} } || $job->{bg}) { _download($job); return }", "    { _download($job); return }")]),
    ("a released job's retry outside the background limit",
     [("            _later(RETRY_GAP, sub { _continue($job) });", "            _later(RETRY_GAP, sub { _download($job) });")]),
    ("the released original never queued: the limit passed over",
     [("    $job->{started} = 0;\n    _start($job);", "    $job->{bg} = 1; $bgRunning++;\n    _download($job);")]),
    # 1.0.56 (Simon 2026-11-25, "yes"): no device is held longer than HOLD_SECS.
    ("no limit on a device's hold (1.0.55)",
     [("    if ($kind eq 'device') {\n        # Weak", "    if (0) {\n        # Weak")]),
    ("the warm's request is limited too",
     [("    if ($kind eq 'device') {\n        # Weak", "    if (1) {\n        # Weak")]),
    # (the weak references alone already let an answered request go: the check is only
    # there for one that is still owned, so the two go together)
    ("the limit acts on a request already answered",
     [("    return unless grep { $_ == $w } @{ $job->{waiters} };     # already answered\n", ""),
      ("        Scalar::Util::weaken($wj);\n        Scalar::Util::weaken($ww);\n", "")]),
    ("a released device loses its url (its cover never cached)",
     [("    $job->{ahead}{ $w->[2] } = 1;\n    # Nobody waits", "    # Nobody waits")]),
    ("the released tries not counted (a stalled archive gains two every HOLD_SECS)",
     [("                              || _heldDevices() + _releasedJobs() >= RELEASED_MAX)) {", "                              )) {")]),
    ("only the released ones counted against the limit (five of them)",
     [("_heldDevices() + _releasedJobs() >= RELEASED_MAX", "_releasedJobs() >= RELEASED_MAX")]),
    ("a try in flight never counted as released",
     [("    $job->{released} = 1 unless $job->{bg} || @{ $job->{waiters} };\n", "")]),
    ("a try another device or the warm waits on counted as released",
     [("    $job->{released} = 1 unless $job->{bg} || @{ $job->{waiters} };", "    $job->{released} = 1 unless $job->{bg};")]),
    ("a background download counted as released too",
     [("    $job->{released} = 1 unless $job->{bg} || @{ $job->{waiters} };", "    $job->{released} = 1 unless @{ $job->{waiters} };")]),
    ("a released job still counted once somebody waits on it again",
     [("    delete $job->{released};                       # somebody waits on it again\n", "")]),
    ("a released job still counted once its retry is the background's",
     [("    delete $job->{released};                # counted below, as a device's or the background's\n", "")]),
    ("the hold's timer keeps an answered request (strong references)",
     [("        Scalar::Util::weaken($wj);\n        Scalar::Util::weaken($ww);\n", "")]),
    ("all of a job's devices answered by one limit",
     [("    $job->{waiters} = [ grep { $_ != $w } @{ $job->{waiters} } ];", "    my @gone = @{ $job->{waiters} };\n    $job->{waiters} = [];\n    $_->[0]->('') for grep { $_ != $w } @gone;")]),
    ("a queued cover asked again keeps its old age",
     [("        for my $e (@bgQueue) { $e->[1] = $now if $e->[0] == $job }\n", "")]),
    ("no grace: the warm's request after a device's is a device's (1.0.54)",
     [("            $warmSpent{$src} = $now + WARM_GRACE;\n", "")]),
    ("the grace is endless",
     [("    return $until > $now ? 1 : 0;", "    return 1;")]),
    ("the grace is not spent: every request in the second is the warm's",
     [("    my $until = delete $warmSpent{$src} or return 0;", "    my $until = $warmSpent{$src} or return 0;")]),
    ("expired grace entries never swept",
     [("    if (keys %warmSpent > WARM_DUE_KEYS) {", "    if (0) {")]),
    ("no limit on an original's size (1.0.54)",
     [("    if ($w && $h && $w * $h > ($$ref =~ /^\\xFF\\xD8/ ? MAX_JPEG_PIXELS : MAX_PIXELS)) {", "    if (0) {")]),
    ("a PNG given the JPEG's limit",
     [("($$ref =~ /^\\xFF\\xD8/ ? MAX_JPEG_PIXELS : MAX_PIXELS)", "MAX_JPEG_PIXELS")]),
    ("a JPEG given the PNG's limit",
     [("($$ref =~ /^\\xFF\\xD8/ ? MAX_JPEG_PIXELS : MAX_PIXELS)", "MAX_PIXELS")]),
    ("a refused cover is downloaded again at every draw",
     [("        _refuse($src);\n", "")]),
    ("a refused cover never checked",
     [("    return '' if _refused($src);\n", "")]),
    ("a refusal never lapses",
     [("    return 1 if $until > Time::HiRes::time();\n    delete $refused{$src};", "    return 1;\n    delete $refused{$src};")]),
    ("a refusal table without a bound",
     [("    if (keys %refused >= REFUSED_KEYS) {\n        for my $k", "    if (0) {\n        for my $k")]),
    ("the EXIF turn ignored (1.0.54)",
     [("    ($w, $h) = ($h, $w) if _orientation($ref) >= 5;      # as displayed\n", "")]),
    ("a half turn swaps the sides too",
     [("if _orientation($ref) >= 5;", "if _orientation($ref) >= 3;")]),
    ("the big-endian EXIF never read",
     [("$two eq 'MM' ? ('n', 'N') : ()", "()")]),
    ("an orientation that is not one is taken",
     [("                return $v >= 1 && $v <= 8 ? $v : 1;", "                return $v;")]),
]


def run(path):
    env = dict(os.environ, LBF_COVERFETCH=path)
    try:
        p = subprocess.run(['perl', SUITE], cwd=REPO, env=env, capture_output=True, text=True, timeout=SUITE_S)
    except subprocess.TimeoutExpired:
        return True, 'HUNG'
    tail = (p.stdout.strip().splitlines() or [''])[-1]
    if p.returncode != 0 or '\n  FAIL' in '\n' + p.stdout or ' 0 failed' not in tail:
        first = next((l.strip() for l in p.stdout.splitlines() if l.strip().startswith('FAIL')),
                     tail or p.stderr.strip()[-200:])
        return True, first
    return False, 'suite passed'


def main():
    src = os.path.join(REPO, 'ListenBrainzFreshReleases', 'CoverFetch.pm')
    text = open(src, encoding='utf-8').read()
    with tempfile.TemporaryDirectory(prefix='mut-coverorig-') as tmp:
        base = os.path.join(tmp, 'CoverFetch.pm')
        shutil.copyfile(src, base)
        caught, line = run(base)
        if caught:
            print(f'BASE FAILS: {line}')
            return 2
        print('base copy passes')
        missing = survived = 0
        for name, edits in BUGS:
            body = text
            ok = True
            for old, new in edits:
                if body.count(old) != 1:
                    ok = False
                    break
                body = body.replace(old, new)
            if not ok:
                missing += 1
                print(f'MISSING   {name}')
                continue
            path = os.path.join(tmp, 'mut.pm')
            with open(path, 'w', encoding='utf-8') as fh:
                fh.write(body)
            caught, line = run(path)
            if caught:
                print(f'CAUGHT    {name}  ({line})')
            else:
                survived += 1
                print(f'SURVIVED  {name}')
        n = len(BUGS)
        print(f'\n{n - missing - survived} of {n} caught, {survived} survived, {missing} missing')
        return 0 if not (missing or survived) else 1


if __name__ == '__main__':
    sys.exit(main())
