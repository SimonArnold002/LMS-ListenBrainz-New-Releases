#!/usr/bin/env python3
"""Planted bugs for the connection check's clock (1.0.55, review 2026-11-25): the report closes on
the instant its probes were given, a probe's last retry goes out RETRY_MARGIN before that, and
nothing of the report's is sent after it (Diag::run, `expires`; the queue's half is in
tools/mut_mbretry.py).

Each bug goes into its own COPY of Diag.pm (never the tree); tools/t_diag.pl then runs against that
copy (LBF_DIAG). CAUGHT when the suite fails or exits non-zero; SURVIVED otherwise; MISSING when the
bug's text is not found exactly once. The unchanged copy must pass first. Exits 0 only when every
bug is caught.
    python3 -I tools/mut_diag.py
"""
import os, shutil, subprocess, sys, tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SUITE = 'tools/t_diag.pl'
SUITE_S = 60

BUGS = [
    ("the report closes on a whole-second clock (up to 1 s before its probes were told)",
     [("$timer = Slim::Utils::Timers::setTimer(undef, $closesAt, $finish);",
       "$timer = Slim::Utils::Timers::setTimer(undef, time() + OVERALL_DEADLINE, $finish);")]),
    ("a retry allowed right up to the close (no time for its answer)",
     [("deadline => $closesAt - RETRY_MARGIN,", "deadline => $closesAt,")]),
    ("the margin given to everything: a first send lost in the last 2 s",
     [("expires => $closesAt,", "expires => $closesAt - RETRY_MARGIN,")]),
    ("no expiry: a queued probe is sent after the report closed",
     [("deadline => $closesAt - RETRY_MARGIN, expires => $closesAt,", "deadline => $closesAt - RETRY_MARGIN,")]),
    ("the margin nothing at all",
     [("use constant RETRY_MARGIN => 2;", "use constant RETRY_MARGIN => 0;")]),
]


def run(path):
    env = dict(os.environ, LBF_DIAG=path)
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
    src = os.path.join(REPO, 'ListenBrainzFreshReleases', 'Diag.pm')
    text = open(src, encoding='utf-8').read()
    with tempfile.TemporaryDirectory(prefix='mut-diag-') as tmp:
        base = os.path.join(tmp, 'Diag.pm')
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
