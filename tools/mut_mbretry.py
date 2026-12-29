#!/usr/bin/env python3
"""Planted bugs for the MusicBrainz retry (2026-11-24): a shed, or MusicBrainz's global limiter
asking for a short wait (503, X-RateLimit-Who: global, Retry-After: 1), is re-sent from the front
of the one MusicBrainz queue instead of failing the request and backing off (API::_mbIsShed,
_mbIsGlobalRetry, _mbRetryAfter, the retry branch of _mbSend's error callback; the port of
Discography's _netIsShed / _netIsGlobalRetry, its ledger A3 `MUSICBRAINZ DOES NOT BLOCK US; ITS
GLOBAL REFUSAL NOW SAYS RETRY-AFTER 1`).

Each bug goes into its own COPY of API.pm (never the tree); tools/t_mbqueue.pl then runs against
that copy (LBF_API). CAUGHT when the suite fails or exits non-zero; SURVIVED otherwise; MISSING when
the bug's text is not found exactly once. The unchanged copy must pass first. Exits 0 only when
every bug is caught.
    python3 -I tools/mut_mbretry.py
"""
import os, shutil, subprocess, sys, tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SUITE = 'tools/t_mbqueue.pl'
SUITE_S = 60

TEST = "return 1 if defined $ra && $ra =~ /^\\s*(\\d+(?:\\.\\d+)?)\\s*$/ && $1 <= MB_GLOBAL_WAIT_MAX;"
WHO = "next unless (eval { $r->header('X-RateLimit-Who') } // '') =~ /^\\s*global\\s*$/i;\n"
BRANCH = "if (!$already && !$cut && ($shed || $global) && ++$job->{tries} <= MB_SHED_RETRIES) {"
WAIT = "my $wait = $global ? _mbRetryAfter(@_) : (_mbRetryAfter(@_) || MB_SHED_WAIT);"
SHED = "my $shed   = $public && _mbIsShed(@_);"
LIMIT = "if ($public && !$shed && !($cut && $global) && _mbIsRateLimited($_[0], $_[1])) {"

BUGS = [
    ("no retry at all (LBF before the port)",
     [(BRANCH, "if (0 && !$already && !$cut && ($shed || $global) && ++$job->{tries} <= MB_SHED_RETRIES) {")]),
    ("only Retry-After: 0 retried (Discography 0.56.104 as it was)",
     [(TEST, "return 1 if defined $ra && $ra =~ /^\\s*0+(?:\\.0*)?\\s*$/;")]),
    ("no ceiling: any wait retried",
     [(TEST, "return 1 if defined $ra && $ra =~ /^\\s*(\\d+(?:\\.\\d+)?)\\s*$/;")]),
    ("the ceiling one short (MB_GLOBAL_WAIT_MAX itself refused)",
     [(TEST, "return 1 if defined $ra && $ra =~ /^\\s*(\\d+(?:\\.\\d+)?)\\s*$/ && $1 < MB_GLOBAL_WAIT_MAX;")]),
    ("a refusal naming no wait retried too",
     [(TEST, "return 1 if !defined $ra || ($ra =~ /^\\s*(\\d+(?:\\.\\d+)?)\\s*$/ && $1 <= MB_GLOBAL_WAIT_MAX);")]),
    ("a wait that is not a number (a date) retried",
     [(TEST, "return 1 if defined $ra && ($ra !~ /^\\s*\\d/ || ($ra =~ /^\\s*(\\d+(?:\\.\\d+)?)\\s*$/ && $1 <= MB_GLOBAL_WAIT_MAX));")]),
    ("any limiter retried, an address included",
     [(WHO, "")]),
    ("the named wait ignored: retried at the next slot",
     [(WAIT, "my $wait = $global ? 0 : (_mbRetryAfter(@_) || MB_SHED_WAIT);")]),
    ("a shed's floor dropped: retried at Retry-After 0",
     [(WAIT, "my $wait = _mbRetryAfter(@_);")]),
    # REMOVED 1.0.52 (Simon 2026-11-24): the review's shed ceiling, floor, date rule and
    # named back-off wait. Each put back must be caught by the pins of what stands.
    ("the review's shed ceiling put back (1.0.50)",
     [(SHED, "my $shed   = $public && _mbIsShed(@_) && _mbRetryAfter(@_) <= MB_GLOBAL_WAIT_MAX;")]),
    ("the review's floor put back (1.0.50: 0.25 waits 0.5)",
     [(WAIT, "my $ra = _mbRetryAfter(@_); my $wait = $global ? $ra : ($ra > MB_SHED_WAIT ? $ra : MB_SHED_WAIT);")]),
    ("a shed naming a date refused (1.0.51)",
     [(SHED, "my $shed   = $public && _mbIsShed(@_) && (!defined $raRaw || $raRaw =~ /^[0-9.]+$/);")]),
    ("the back-off honouring the wait named (1.0.51)",
     [("my $until = Time::HiRes::time() + $mbDelay;",
       "my $until = Time::HiRes::time() + (($why // '') =~ /Retry-After: (\\d+)/ && $1 > $mbDelay ? $1 : $mbDelay);")]),
    ("the global limiter's back-off logged as a limit of ours",
     [("_mbNoteLimit((_mbIsGlobal(@_) ? 'global limit' : 'rate limit')", "_mbNoteLimit('rate limit'")]),
    # A caller's deadline (1.0.53): the connection check, 12 s.
    ("the caller's deadline ignored: a retry sent after the report closed",
     [("my $cut = defined $job->{deadline} && $at > $job->{deadline} ? 1 : 0;", "my $cut = 0;")]),
    ("the deadline compared without the queue's own slot",
     [("            $at = $mbNextAt if $mbNextAt > $at;\n", "")]),
    ("a retry cut by its caller's deadline moves the back-off",
     [("!($cut && $global) && _mbIsRateLimited", "_mbIsRateLimited")]),
    ("the connection check's back-off reading the queue's slot",
     [("sub mbBackoffWait { _mbWait() }", "sub mbBackoffWait { my $w = $mbNextAt - Time::HiRes::time(); $w > 0 ? $w : 0 }")]),
    # The caller stopped waiting (1.0.55): a job past `expires` is never sent.
    ("an expired job is sent anyway (it was, before 1.0.55)",
     [("if (defined $job->{expires} && $now > $job->{expires}) {", "if (0) {")]),
    ("a job expiring right now is dropped",
     [("$now > $job->{expires}", "$now >= $job->{expires}")]),
    ("an expired retry answered by nobody",
     [("                $job->{lastErr} = [@_];\n", "")]),
    ("an expired job takes the queue's slot (the next one waits for nothing)",
     [("                next;\n            }\n            $mbInFlight = 1;", "                $mbInFlight = 1; next;\n            }\n            $mbInFlight = 1;")]),
    ("the retry line names no wait",
     [("                         . ($wait ? \" in ${wait}s\" : ' at the next slot'));", "                         );")]),
    ("the retries unbounded",
     [(BRANCH, "if (!$already && !$cut && ($shed || $global) && ++$job->{tries} <= 1000) {")]),
    ("retried after the watchdog already answered",
     [(BRANCH, "if (!$cut && ($shed || $global) && ++$job->{tries} <= MB_SHED_RETRIES) {")]),
    ("the retry ignores the queue's slot (sent inside MB_GAP)",
     [("$mbNextAt = $at if $at > $mbNextAt;", "$mbNextAt = Time::HiRes::time() + $wait;")]),
    ("the retry queued at the BACK",
     [("unshift @mbQueue, $job;", "push @mbQueue, $job;")]),
    ("an exhausted shed moves the back-off curve",
     [(LIMIT, "if ($public && !($cut && $global) && _mbIsRateLimited($_[0], $_[1])) {")]),
    ("the headers read off the FIRST argument only (the async object, which has none)",
     [("my $global = $public && !$shed && _mbIsGlobalRetry(@_);",
       "my $global = $public && !$shed && _mbIsGlobalRetry($_[0]);")]),
    ("a mirror's refusal retried through the public queue",
     [("my $global = $public && !$shed && _mbIsGlobalRetry(@_);",
       "my $global = !$shed && _mbIsGlobalRetry(@_);")]),
    # One clock (2026-11-24): the back-off deadline and _mbWait on Time::HiRes, as the pump.
    ("the back-off deadline built on whole-second time() (ends up to 1 s early)",
     [("my $until = Time::HiRes::time() + $mbDelay;", "my $until = time() + $mbDelay;")]),
    ("_mbWait reading whole-second time()",
     [("sub _mbWait {\n    my $now = Time::HiRes::time();", "sub _mbWait {\n    my $now = time();")]),
]


def run(api):
    env = dict(os.environ, LBF_API=api)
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
    src = os.path.join(REPO, 'ListenBrainzFreshReleases', 'API.pm')
    text = open(src, encoding='utf-8').read()
    with tempfile.TemporaryDirectory(prefix='mut-mbretry-') as tmp:
        base = os.path.join(tmp, 'API.pm')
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
