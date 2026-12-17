#!/usr/bin/env python3
"""Differential testing of `rustspec run` against rustc 1.95.0.

  python3 harness.py --tests --valid 5000 --broken 2000

Each program is compiled with
  rustc +1.95.0 --edition 2021 -C panic=abort -C overflow-checks=on --cap-lints allow
and run directly (a panic is SIGABRT plus "panicked at" on stderr; the harness
reports it as 134, the status `rustspec` must exit with). The binary is deleted
as soon as it has run. Then `rustspec run --level L --fuel F` runs at every
level, and the stdout lines and exit status are compared.

Verdicts:
  valid (generated) and tests/ok   rustc builds it; every level exits 0 or 134
                                   with the same lines as the binary.
  broken (mutated)                 exit 2 (rejected) is always fine; otherwise
                                   rustc must accept it and agree.
  tests/reject                     rustc rejects it and every level exits 2.
  tests/unsupported                rustc accepts it and every level exits 2.

A binary that overflows its stack also exits with SIGABRT; it is told apart by
"has overflowed its stack" on stderr, counted on its own line, and never taken
as agreement with a panic (the interpreters model no stack).

Engines: the `rustspec` executable (default: .lake/build/bin/rustspec or
$RUSTSPEC); --standin, difftest/standin/rustspec, a Python transcription of the
spec with switchable bugs; --engine lean, difftest/lean/Driver.lean, which runs
the real passes on syntax trees from difftest/rsast.py (so the parser it tests
is rsast.py, not RustSpec/Impl/Parser.lean).

Failures are shrunk and saved to difftest/failures/ (git-ignored).
Exit status 0 only if nothing failed, 2 if the engine or rustc is missing.
"""
import argparse
import concurrent.futures as cf
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
sys.setrecursionlimit(100000)

import gen  # noqa: E402
import rsast  # noqa: E402

RUSTC = ['rustc', '+1.95.0', '--edition', '2021', '-C', 'panic=abort',
         '-C', 'overflow-checks=on', '--cap-lints', 'allow']
LEVELS = ('core', 'drops', 'flat')
MARKERS = {str(-(gen.MARK_BASE + i)) for i in range(64)}


class Outcome:
    """status: done panic | reject fuel stuck crash hang (rustspec)
               | stackoverflow crash hang (binary)"""
    __slots__ = ('status', 'code', 'lines', 'err')

    def __init__(self, status, code, lines=(), err=''):
        self.status, self.code, self.lines, self.err = status, code, list(lines), err

    def key(self):
        return (self.status, tuple(self.lines))

    def short(self):
        return '%s(%s) %d lines' % (self.status, self.code, len(self.lines))


def make_tmp():
    base = os.environ.get('TMPDIR')
    if not base or base.startswith('/tmp'):
        sys.exit('harness: set TMPDIR to a scratch directory (not /tmp)')
    os.makedirs(base, exist_ok=True)
    return tempfile.mkdtemp(prefix='difftest-', dir=base)


class Runner:
    def __init__(self, args):
        self.a = args
        self.tmp = make_tmp()
        self.counter = 0
        self.lock = threading.Lock()
        self.env = dict(os.environ)
        self.lean_cache = {}

    def workdir(self):
        with self.lock:
            self.counter += 1
            n = self.counter
        d = os.path.join(self.tmp, 'w%d' % n)
        os.makedirs(d)
        return d

    # ---- rustc side
    def rustc(self, src, d):
        """Compile and run; returns (None, errors) if rustc rejects."""
        # Every job has its own directory (the cwd, and the directory of -o)
        # and its own crate name: parallel rustc jobs that share them can swap
        # their temporary object files, and then a binary runs another program.
        crate = 'difftest_' + os.path.basename(d)
        f = os.path.join(d, crate + '.rs')
        b = os.path.join(d, crate + '.bin')
        with open(f, 'w') as fh:
            fh.write(src)
        try:
            r = subprocess.run(RUSTC + [f, '--crate-name', crate, '-o', b],
                               capture_output=True, text=True, cwd=d,
                               timeout=self.a.timeout_rustc)
        except subprocess.TimeoutExpired:
            return Outcome('hang', None, err='rustc timed out'), None
        if r.returncode != 0:
            errs = [ln for ln in r.stderr.splitlines() if ln.startswith('error')]
            return None, '\n'.join(errs[:5]) or r.stderr[-500:]
        try:
            x = subprocess.run([b], capture_output=True, timeout=self.a.timeout_run, cwd=d)
            out, err, code = x.stdout.decode(errors='replace'), x.stderr.decode(errors='replace'), x.returncode
        except subprocess.TimeoutExpired:
            return Outcome('hang', None, err='binary timed out'), None
        finally:
            try:
                os.unlink(b)
            except OSError:
                pass
        lines = out.splitlines()
        if code == 0:
            return Outcome('done', 0, lines, err), None
        if code == -6 and 'panicked at' in err:
            return Outcome('panic', 134, lines, err), None
        if code == -6 and 'overflowed its stack' in err:
            return Outcome('stackoverflow', code, lines, err), None
        return Outcome('crash', code, lines, err), None

    # ---- rustspec side
    def rustspec(self, path, level):
        cmd = [self.a.rustspec, 'run', '--level', level, '--fuel', str(self.a.fuel), path]
        try:
            r = subprocess.run(cmd, capture_output=True, timeout=self.a.timeout_rustspec, env=self.env)
        except subprocess.TimeoutExpired:
            return Outcome('hang', None, err='rustspec timed out')
        except OSError as ex:
            return Outcome('crash', None, err=str(ex))
        out = r.stdout.decode(errors='replace')
        err = r.stderr.decode(errors='replace')
        st = {0: 'done', 134: 'panic', 2: 'reject', 3: 'fuel', 4: 'stuck'}.get(r.returncode, 'crash')
        return Outcome(st, r.returncode, out.splitlines() if st in ('done', 'panic', 'fuel') else [], err)

    def rustspec_all(self, src, d, levels=None):
        levels = levels or self.a.levels
        if self.a.engine == 'lean':
            res = self.lean_cache.get(src)
            if res is None:
                res = self.lean_batch([('x', src)], d)['x']
            return {lv: res[lv] for lv in levels}
        f = os.path.join(d, 'p.rs')
        if not os.path.exists(f):
            with open(f, 'w') as fh:
                fh.write(src)
        return {lv: self.rustspec(f, lv) for lv in levels}

    # ---- the Lean driver (real passes, before the executable exists)
    lean_cache = None

    def lean_batch(self, programs, d):
        import leanbridge
        raw = leanbridge.run_batch(self.a.lean_project, programs, self.a.fuel, self.a.levels, d)
        out = {}
        for pid, _ in programs:
            r = raw[pid]
            if isinstance(r, str):
                if r.startswith('reject:'):
                    o = Outcome('reject', 2, err='rejected by ' + r[7:])
                else:
                    o = Outcome('crash', None, err=r)
                out[pid] = {lv: o for lv in self.a.levels}
            else:
                st = {'done': 'done', 'panic': 'panic', 'timeout': 'fuel', 'stuck': 'stuck'}
                out[pid] = {lv: Outcome(st.get(r[lv][0], 'crash'), {'done': 0, 'panic': 134, 'timeout': 3,
                                                                    'stuck': 4}.get(r[lv][0]), r[lv][1])
                            if lv in r else Outcome('crash', None, err='no result for level ' + lv)
                            for lv in self.a.levels}
        return out

    def lean_precompute(self, cases, jobs):
        chunks = []
        todo = [c for c in cases if not (c.kind == 'valid' and c.ref is None)]
        size = max(1, min(150, (len(todo) + jobs - 1) // jobs))
        for i in range(0, len(todo), size):
            chunks.append(todo[i:i + size])

        def one(chunk):
            d = self.workdir()
            try:
                progs = [('c%d' % i, c.src) for i, c in enumerate(chunk)]
                res = self.lean_batch(progs, d)
                return [(c.src, res['c%d' % i]) for i, c in enumerate(chunk)]
            finally:
                shutil.rmtree(d, ignore_errors=True)
        with cf.ThreadPoolExecutor(jobs) as ex:
            for part in ex.map(one, chunks):
                for src, r in part:
                    self.lean_cache[src] = r


# ---------------------------------------------------------------------------
# Verdicts. Each returns (failures, info): failures is a list of
# (level, category, detail); empty means pass.

def judge_valid(ref, ours):
    fails = []
    for lv, o in ours.items():
        if o.status in ('done', 'panic'):
            if o.status != ref.status:
                fails.append((lv, 'status', 'rustc %s, rustspec %s' % (ref.short(), o.short())))
            elif o.lines != ref.lines:
                fails.append((lv, 'output', 'rustc %s, rustspec %s' % (ref.short(), o.short())))
        else:
            fails.append((lv, o.status, (o.err or '').strip()[:300]))
    return fails


def judge_broken(ref, rustc_err, ours):
    fails = []
    accepted = {lv: o for lv, o in ours.items() if o.status != 'reject'}
    if accepted and len(accepted) != len(ours):
        fails.append(('*', 'inconsistent', 'rejected at some levels only'))
    for lv, o in accepted.items():
        if ref is None:
            fails.append((lv, 'unsound', 'rustspec accepts (%s), rustc rejects: %s' % (o.short(), rustc_err)))
        elif o.status not in ('done', 'panic'):
            fails.append((lv, o.status, (o.err or '').strip()[:300]))
        elif o.status != ref.status or o.lines != ref.lines:
            fails.append((lv, 'output', 'rustc %s, rustspec %s' % (ref.short(), o.short())))
    return fails


def judge_reject(ref, ours, rustc_must_accept):
    fails = []
    if rustc_must_accept and ref is None:
        fails.append(('rustc', 'test', 'rustc rejects a test that should be valid Rust'))
    if not rustc_must_accept and ref is not None:
        fails.append(('rustc', 'test', 'rustc accepts a test that it should reject'))
    for lv, o in ours.items():
        if o.status != 'reject':
            fails.append((lv, 'accepted', 'rustspec %s, must reject' % o.short()))
    return fails


class Case:
    def __init__(self, kind, name, src, info=None):
        self.kind, self.name, self.src, self.info = kind, name, src, info or {}
        self.ref = None
        self.rustc_err = None
        self.ours = {}
        self.fails = []


def evaluate(R, case, levels=None, phase='all'):
    d = R.workdir()
    try:
        if phase in ('all', 'rustc'):
            ref, err = R.rustc(case.src, d)
            case.ref, case.rustc_err = ref, err
            if phase == 'rustc':
                return case
        ref, err = case.ref, case.rustc_err
        if case.kind == 'valid' and ref is None:
            return case          # counted, not compared
        if ref is not None and ref.status in ('hang', 'crash', 'stackoverflow'):
            if case.kind in ('ok', 'valid'):
                case.fails = [('rustc', 'binary-' + ref.status, ref.err[-300:])]
                return case
            if case.kind == 'broken':
                return case      # a mutant that loops or overflows the stack: skip
        case.ours = R.rustspec_all(case.src, d, levels)
        if case.kind in ('valid', 'ok'):
            if ref is None:
                case.fails = [('rustc', 'test', 'rustc rejects a test that should be valid: ' + err)]
            else:
                case.fails = judge_valid(ref, case.ours)
        elif case.kind == 'broken':
            case.fails = judge_broken(ref, err, case.ours)
        elif case.kind == 'reject':
            case.fails = judge_reject(ref, case.ours, False)
        elif case.kind == 'unsupported':
            case.fails = judge_reject(ref, case.ours, True)
        return case
    finally:
        shutil.rmtree(d, ignore_errors=True)


# ---------------------------------------------------------------------------
# Shrinking

def signature(case):
    return {(lv, cat) for lv, cat, _ in case.fails}


def shrink(R, case, budget_s, width=1):
    """Greedy reduction on the syntax tree; keeps a candidate if it still fails
    with one of the original (level, category) pairs. Tries `width` candidates
    at a time, in parallel, and keeps the first one in order that still fails."""
    try:
        items = rsast.parse_program(case.src)
    except Exception:
        return None, 0
    want = signature(case)
    levels = sorted({lv for lv, _ in want if lv in LEVELS}) or list(R.a.levels)
    deadline = time.time() + budget_s
    tries = [0]

    def interesting(src):
        if time.time() > deadline:
            return False
        c = Case(case.kind, case.name, src)
        evaluate(R, c, levels)
        return bool(signature(c) & want)

    best = items
    changed = True
    with cf.ThreadPoolExecutor(max(1, width)) as pool:
        while changed and time.time() < deadline:
            changed = False
            it = candidates(best)
            while time.time() < deadline:
                batch = [c for _, c in zip(range(max(1, width)), it)]
                if not batch:
                    break
                srcs = [rsast.print_program(c) for c in batch]
                tries[0] += len(batch)
                if R.a.engine == 'lean':
                    R.lean_precompute([Case('ok', 'cand', sr) for sr in srcs], 1)
                hits = list(pool.map(interesting, srcs))
                if True in hits:
                    best = batch[hits.index(True)]
                    changed = True
                    break
    return rsast.print_program(best), tries[0]


def candidates(items):
    """Smaller variants of a program, biggest cuts first."""
    import copy
    n = len(items)
    # drop whole items (never main)
    for i in range(n):
        it = items[i]
        if it.k == 'fn' and it.a[0] == 'main':
            continue
        yield items[:i] + items[i + 1:]
    # drop statements: halves first, then single ones
    blocks = rsast.walk_blocks(items)
    for bi in range(len(blocks)):
        nst = len(blocks[bi].stmts)
        if nst >= 4:
            for lo, hi in ((0, nst // 2), (nst // 2, nst)):
                its = copy.deepcopy(items)
                b = rsast.walk_blocks(its)[bi]
                del b.stmts[lo:hi]
                yield its
    for bi in range(len(blocks)):
        for si in range(len(blocks[bi].stmts)):
            its = copy.deepcopy(items)
            b = rsast.walk_blocks(its)[bi]
            del b.stmts[si]
            yield its
    # replace expressions by a child or a literal
    exprs = rsast.walk_exprs(items)
    for ei in range(len(exprs)):
        e, _ = exprs[ei]
        subs = []
        if e.k == 'if':
            subs = ['then', 'else']
        elif e.k == 'bin':
            subs = ['l', 'r']
        elif e.k == 'un':
            subs = ['x']
        elif e.k == 'block' and (e.a[0].stmts):
            subs = ['tailonly']
            b = e.a[0]
            if (len(b.stmts) == 1 and b.stmts[0].k == 'let' and b.tail is not None
                    and b.tail.k == 'place' and b.tail.a[0].k == 'var'
                    and b.tail.a[0].a[0] == b.stmts[0].a[1]):
                subs = ['inline'] + subs
        if e.k not in ('int', 'bool', 'unit', 'place'):
            subs += ['0', 'true', 'unit']
        for s in subs:
            its = copy.deepcopy(items)
            e2, setter = rsast.walk_exprs(its)[ei]
            if s == 'then':
                setter(rsast.N('block', e2.a[1]))
            elif s == 'else':
                if e2.a[2] is None:
                    continue
                setter(rsast.N('block', e2.a[2]))
            elif s == 'l':
                setter(e2.a[1])
            elif s == 'r':
                setter(e2.a[2])
            elif s == 'x':
                setter(e2.a[1])
            elif s == 'inline':
                setter(e2.a[0].stmts[0].a[3])
            elif s == 'tailonly':
                if e2.a[0].tail is None:
                    continue
                setter(rsast.N('block', rsast.Block([], e2.a[0].tail)))
            elif s == '0':
                setter(rsast.N('int', False, 0, None))
            elif s == 'true':
                setter(rsast.N('bool', True))
            else:
                setter(rsast.N('unit'))
            yield its


def save_failure(R, case, shrunk, tries):
    d = os.path.join(R.a.failures, '%s-%s' % (case.kind, case.name.replace('/', '_')))
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, 'orig.rs'), 'w') as f:
        f.write(case.src)
    if shrunk:
        with open(os.path.join(d, 'shrunk.rs'), 'w') as f:
            f.write(shrunk)
    with open(os.path.join(d, 'report.txt'), 'w') as f:
        f.write('kind: %s\nname: %s\n' % (case.kind, case.name))
        f.write('failures:\n')
        for lv, cat, det in case.fails:
            f.write('  [%s] %s: %s\n' % (lv, cat, det))
        if case.ref is not None:
            f.write('rustc: %s\n  stdout: %r\n' % (case.ref.short(), case.ref.lines[:60]))
        else:
            f.write('rustc: rejected\n  %s\n' % case.rustc_err)
        for lv, o in case.ours.items():
            f.write('rustspec --level %s: %s\n  stdout: %r\n  stderr: %s\n' % (
                lv, o.short(), o.lines[:60], (o.err or '').strip()[:500]))
        if shrunk:
            f.write('shrunk in %d tries: shrunk.rs\n' % tries)
    return d


# ---------------------------------------------------------------------------

def load_tests(dirs):
    cases = []
    for kind in ('ok', 'reject', 'unsupported'):
        d = os.path.join(dirs, kind)
        if not os.path.isdir(d):
            continue
        for fn in sorted(os.listdir(d)):
            if fn.endswith('.rs'):
                with open(os.path.join(d, fn)) as f:
                    cases.append(Case(kind, '%s/%s' % (kind, fn[:-3]), f.read()))
    return cases


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--rustspec', default=os.environ.get('RUSTSPEC', os.path.join(ROOT, '.lake', 'build', 'bin', 'rustspec')))
    ap.add_argument('--standin', action='store_true', help='use difftest/standin/rustspec')
    ap.add_argument('--engine', choices=['exe', 'lean'], default='exe',
                    help='exe: the rustspec executable; lean: difftest/lean/Driver.lean with the '
                         'real passes (elaborate, checkProgram, lowerDrops, flatten) and rsast.py as the parser')
    ap.add_argument('--lean-project', default=ROOT, help='rustspec project for --engine lean')
    ap.add_argument('--levels', default=','.join(LEVELS))
    ap.add_argument('--fuel', type=int, default=100000, help='the default of rustspec run')
    ap.add_argument('--jobs', type=int, default=8)
    ap.add_argument('--tests', action='store_true', help='run tests/ok, tests/reject, tests/unsupported')
    ap.add_argument('--tests-dir', default=os.path.join(ROOT, 'tests'))
    ap.add_argument('--only-ok-tests', action='store_true')
    ap.add_argument('--valid', type=int, default=0, help='number of generated programs')
    ap.add_argument('--broken', type=int, default=0, help='number of mutated programs')
    ap.add_argument('--seed', type=int, default=0)
    ap.add_argument('--files', nargs='*', default=[], help='extra programs that must agree')
    ap.add_argument('--no-shrink', action='store_true')
    ap.add_argument('--shrink-seconds', type=float, default=180)
    ap.add_argument('--max-shrink', type=int, default=6, help='failures to shrink')
    ap.add_argument('--stop-after', type=int, default=0, help='stop after this many failures')
    ap.add_argument('--failures', default=os.path.join(HERE, 'failures'))
    ap.add_argument('--save-one-sided', metavar='DIR',
                    help='save the mutants that rustc accepts and rustspec rejects, to check by hand '
                         'that each is a documented restriction')
    ap.add_argument('--max-rustc-reject', type=float, default=0.01,
                    help='largest allowed share of generated programs rustc rejects')
    ap.add_argument('--timeout-rustc', type=float, default=120)
    ap.add_argument('--timeout-run', type=float, default=10)
    ap.add_argument('--timeout-rustspec', type=float, default=120)
    ap.add_argument('--quiet', action='store_true')
    a = ap.parse_args(argv)
    if a.standin:
        a.rustspec = os.path.join(HERE, 'standin', 'rustspec')
    a.levels = [x for x in a.levels.split(',') if x]
    a.jobs = max(1, min(a.jobs, 8))
    if a.engine == 'lean':
        a.levels = [x for x in a.levels if x in LEVELS]
        a.rustspec = 'lean:' + a.lean_project
    elif not (os.path.isfile(a.rustspec) and os.access(a.rustspec, os.X_OK)):
        print('harness: no rustspec executable at %s' % a.rustspec)
        return 2
    if shutil.which('rustc') is None:
        print('harness: rustc not found')
        return 2

    R = Runner(a)
    t0 = time.time()
    cases = []
    if a.tests:
        cases += [c for c in load_tests(a.tests_dir) if not a.only_ok_tests or c.kind == 'ok']
    for p in a.files:
        with open(p) as f:
            cases.append(Case('ok', os.path.basename(p), f.read()))
    for i in range(a.valid):
        s = a.seed + i
        src, g = gen.source(s)
        cases.append(Case('valid', 'seed%d' % s, src, dict(g.stats)))
    if a.broken:
        import mutate
        for i in range(a.broken):
            s = a.seed + i
            src, info = mutate.mutant(s)
            cases.append(Case('broken', 'mut%d' % s, src, info))

    done = []
    nfail = 0
    stop = threading.Event()

    def task(c):
        if stop.is_set():
            return None
        return evaluate(R, c, phase='judge' if a.engine == 'lean' else 'all')

    if a.engine == 'lean':
        with cf.ThreadPoolExecutor(a.jobs) as ex:
            list(ex.map(lambda c: evaluate(R, c, phase='rustc'), cases))
        R.lean_precompute(cases, a.jobs)
    with cf.ThreadPoolExecutor(a.jobs) as ex:
        futs = [ex.submit(task, c) for c in cases]
        for fu in cf.as_completed(futs):
            c = fu.result()
            if c is None:
                continue
            done.append(c)
            if c.fails:
                nfail += 1
                if not a.quiet:
                    print('FAIL %-10s %-28s %s' % (c.kind, c.name, '; '.join(
                        '[%s] %s: %s' % (lv, cat, det[:160]) for lv, cat, det in c.fails[:3])), flush=True)
                if a.stop_after and nfail >= a.stop_after:
                    stop.set()
    elapsed = time.time() - t0

    if a.save_one_sided:
        os.makedirs(a.save_one_sided, exist_ok=True)
        for c in done:
            if (c.kind == 'broken' and c.ref is not None and c.ours
                    and all(o.status == 'reject' for o in c.ours.values())):
                o = next(iter(c.ours.values()))
                with open(os.path.join(a.save_one_sided, '%s-%s.rs' % (c.info.get('mutation', '?'), c.name)), 'w') as f:
                    f.write('// mutation %s; rustc accepts; %s\n' % (
                        c.info.get('mutation', '?'), ' '.join((o.err or '').split())[:200]))
                    f.write(c.src)
    failed = [c for c in done if c.fails]
    # shrink and save
    saved = []
    if failed:
        os.makedirs(a.failures, exist_ok=True)
        with open(os.path.join(a.failures, '.gitignore'), 'w') as f:
            f.write('*\n')
        to_shrink = [] if a.no_shrink else [c for c in failed if c.kind in ('valid', 'ok', 'broken')][:a.max_shrink]
        width = max(1, a.jobs // max(1, len(to_shrink)))
        with cf.ThreadPoolExecutor(a.jobs) as ex:
            res = dict(zip([id(c) for c in to_shrink],
                           ex.map(lambda c: shrink(R, c, a.shrink_seconds, width), to_shrink)))
        for c in failed:
            sh, tries = res.get(id(c), (None, 0))
            saved.append(save_failure(R, c, sh, tries))

    ok = report(a, done, failed, elapsed, saved)
    shutil.rmtree(R.tmp, ignore_errors=True)
    return 0 if ok else 1


def reject_phases(cs):
    """How many of the cases rustspec rejected, by the phase its stderr names."""
    import re
    n = {}
    for c in cs:
        if c.ours and all(o.status == 'reject' for o in c.ours.values()):
            o = list(c.ours.values())[0]
            m = re.search(r'rejected by ([A-Za-z]+)', o.err or '')
            k = m.group(1) if m else '?'
            n[k] = n.get(k, 0) + 1
    return ', '.join('%s %d' % kv for kv in sorted(n.items())) or '-'


def report(a, done, failed, elapsed, saved):
    by = {}
    for c in done:
        by.setdefault(c.kind, []).append(c)
    ok = not failed
    print('== difftest: rustspec = %s, levels %s, fuel %d, %.0fs' % (a.rustspec, ','.join(a.levels), a.fuel, elapsed))
    for kind in ('ok', 'reject', 'unsupported'):
        cs = by.get(kind, [])
        if cs:
            nf = sum(1 for c in cs if c.fails)
            print('tests/%-12s %4d cases, %4d pass, %d fail' % (kind, len(cs), len(cs) - nf, nf)
                  + ('' if kind == 'ok' else '; rejected by %s' % reject_phases(cs)))
    vs = by.get('valid', [])
    if vs:
        rej = [c for c in vs if c.ref is None]
        cmp_ = [c for c in vs if c.ref is not None]
        agree = [c for c in cmp_ if not c.fails]
        panics = [c for c in cmp_ if c.ref.status == 'panic']
        condm = [c for c in cmp_ if c.info.get('cond_move')]
        drops = [c for c in cmp_ if any(ln in MARKERS for ln in c.ref.lines)]
        lines = sum(len(c.ref.lines) for c in cmp_)
        sov = [c for c in cmp_ if c.ref.status == 'stackoverflow']
        print('valid        %4d generated, %d rejected by rustc (%.2f%%), %d compared, %d agree, %d fail' % (
            len(vs), len(rej), 100.0 * len(rej) / len(vs), len(cmp_), len(agree), len(cmp_) - len(agree)))
        if cmp_:
            pc = lambda x: 100.0 * len(x) / len(cmp_)  # noqa: E731
            print('             of the compared: %d end in a panic (%.0f%%), %d have a conditional move (%.0f%%), '
                  '%d run a Drop impl (%.0f%%); %d lines of output in all' % (
                      len(panics), pc(panics), len(condm), pc(condm), len(drops), pc(drops), lines))
            print('             binary overflowed its stack (exit 134 too, never counted as a panic): %d' % len(sov))
            keys = list(gen.Gen(0).stats) + ['edge']
            parts = ['%s %d%%' % (k, round(pc([c for c in cmp_ if c.info.get(k)]))) for k in keys]
            print('             programs with (share of the compared):')
            for i in range(0, len(parts), 8):
                print('               ' + ', '.join(parts[i:i + 8]))
        if rej:
            print('             rejected by rustc: ' + ' '.join(c.name for c in rej[:20]))
            for c in rej[:3]:
                print('               %s: %s' % (c.name, (c.rustc_err or '').splitlines()[0][:150]))
        if len(rej) > a.max_rustc_reject * len(vs):
            print('FAIL         too many generated programs rejected by rustc (limit %.1f%%)' % (100 * a.max_rustc_reject))
            ok = False
    bs = by.get('broken', [])
    if bs:
        rustc_rej = sum(1 for c in bs if c.ref is None)
        we_rej = sum(1 for c in bs if c.ours and all(o.status == 'reject' for o in c.ours.values()))
        both = sum(1 for c in bs if c.ref is not None and c.ours and not c.fails
                   and all(o.status != 'reject' for o in c.ours.values()))
        skipped = sum(1 for c in bs if not c.ours)
        nf = sum(1 for c in bs if c.fails)
        print('broken       %4d mutants: rustc rejects %d, rustspec rejects %d, both accept and agree %d, '
              'skipped %d (binary loops or overflows its stack), %d fail' % (
                  len(bs), rustc_rej, we_rej, both, skipped, nf))
        print('             rustspec rejects them in: %s' % reject_phases(bs))
        kinds = {}
        for c in bs:
            k = c.info.get('mutation', '?')
            kr = kinds.setdefault(k, [0, 0, 0])
            kr[0] += 1
            kr[1] += c.ref is None
            kr[2] += bool(c.ours) and all(o.status == 'reject' for o in c.ours.values())
        print('             by mutation (count/rustc rejects/rustspec rejects): ' + ', '.join(
            '%s %d/%d/%d' % (k, v[0], v[1], v[2]) for k, v in sorted(kinds.items())))
    if failed:
        print('FAILURES     %d, saved to %s' % (len(failed), a.failures))
        for d in saved[:20]:
            print('             ' + d)
    print('RESULT       %s' % ('PASS' if ok else 'FAIL'))
    return ok


if __name__ == '__main__':
    threading.stack_size(256 * 1024 * 1024)
    out = []
    t = threading.Thread(target=lambda: out.append(main()))
    t.start()
    t.join()
    sys.exit(out[0] if out else 1)
