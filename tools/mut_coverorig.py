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
SPEC = "SOURCE_SIZE . 'x' . SOURCE_SIZE . '_o.jpg'"
RETRY = "if ($job->{attempts} < 2 && $why !~ /\\b404\\b/ && !($job->{orig} && $why =~ /^not an image/)) {"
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
     [("                _download($job);\n                return;\n            }\n        }",
       "                _later(RETRY_GAP, sub { _download($job) });\n                return;\n            }\n        }")]),
    ("the original gets no retry of its own (attempts not reset)",
     [(SWITCH, "@$job{qw(orig fetch)} = (1, $o);")]),
    ("the original handed over WHOLE, never resized",
     [(LAND, "return _landed($job, $ref) if $ref;")]),
    ("the resize asked with no size (an unsized cut = the original)",
     [(SPEC, "'.jpg'")]),
    # Code review 2026-11-24.
    ("the shrink FITTED (_m): a non-square original padded to the square in black",
     [(SPEC, "SOURCE_SIZE . 'x' . SOURCE_SIZE . '_m.jpg'")]),
    ("a non-image original (a PDF) downloaded a second time",
     [(RETRY, "if ($job->{attempts} < 2 && $why !~ /\\b404\\b/) {")]),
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
