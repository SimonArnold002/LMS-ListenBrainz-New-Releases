#!/usr/bin/env python3
"""Planted bugs for the warm's announcement (1.0.53): Browse::_coverLaunch tells CoverFetch
(CoverFetch::warmDue) before its request goes out, because CoverFetch caps device requests and
answers one early when its cover has no thumbnail, and the warm's request looks like a device's.
Answered '' there, _coverLaunch would record a 24 h miss for the cover.

Each bug goes into its own COPY of Browse.pm (never the tree); tools/t_coverwarm.pl then runs
against it (LBF_BROWSE). CAUGHT when the suite fails or exits non-zero; SURVIVED otherwise; MISSING
when the bug's text is not found exactly once. The unchanged copy must pass first. Exits 0 only
when every bug is caught.
    python3 -I tools/mut_warmannounce.py
"""
import os, shutil, subprocess, sys, tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SUITE = 'tools/t_coverwarm.pl'
SUITE_S = 120
ANNOUNCE = "            eval { Plugins::ListenBrainzFreshReleases::CoverFetch->warmDue($path); 1 };\n"
LAUNCH = "            )->get(\"http://127.0.0.1:$port$path\");\n"

BUGS = [
    ("the warm never announces its request", [(ANNOUNCE, "")]),
    ("the announcement comes AFTER the request goes out",
     [(ANNOUNCE, ""), (LAUNCH, LAUNCH + ANNOUNCE.replace('            eval', '            eval'))]),
    ("an announcement that dies stops the request",
     [(ANNOUNCE, "            Plugins::ListenBrainzFreshReleases::CoverFetch->warmDue($path);\n")]),
    ("the wrong path announced (the key, not the request's path)",
     [(ANNOUNCE, "            eval { Plugins::ListenBrainzFreshReleases::CoverFetch->warmDue($key); 1 };\n")]),
]


def run(path):
    env = dict(os.environ, LBF_BROWSE=path)
    try:
        p = subprocess.run(['perl', SUITE], cwd=REPO, env=env, capture_output=True, text=True, timeout=SUITE_S)
    except subprocess.TimeoutExpired:
        return True, 'HUNG'
    tail = (p.stdout.strip().splitlines() or [''])[-1]
    bad = next((l.strip() for l in p.stdout.splitlines() if l.strip().startswith(('FAIL', 'not ok'))), None)
    if p.returncode != 0 or bad or ' 0 failed' not in tail:
        return True, bad or tail or p.stderr.strip()[-200:]
    return False, 'suite passed'


def main():
    src = os.path.join(REPO, 'ListenBrainzFreshReleases', 'Browse.pm')
    text = open(src, encoding='utf-8').read()
    with tempfile.TemporaryDirectory(prefix='mut-warmannounce-') as tmp:
        base = os.path.join(tmp, 'Browse.pm')
        shutil.copyfile(src, base)
        caught, line = run(base)
        if caught:
            print(f'BASE FAILS: {line}')
            return 2
        print('base copy passes')
        missing = survived = 0
        for name, edits in BUGS:
            body, ok = text, True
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
