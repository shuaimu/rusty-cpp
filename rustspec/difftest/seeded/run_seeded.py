#!/usr/bin/env python3
"""Check that the harness catches every seeded bug.

  python3 run_seeded.py                 patch a copy of the project, rebuild, test
  python3 run_seeded.py --standin       the same bugs as switches of the stand-in
  python3 run_seeded.py --only NAME ... some bugs only

For each difftest/seeded/*.patch: apply it (exactly, `patch -F0`) to a copy of
the project in $TMPDIR, rebuild, and run the harness on tests/ok and N
generated programs, stopping at the first failure. A bug is "caught" if the
harness reports a failure. The engine is the `rustspec` executable if the
project defines it, else difftest/lean/Driver.lean (real passes, levels core,
drops and flat; the parser is difftest/rsast.py). Each patch is reverted before the
next one. Exit status 0 only if every bug is caught.

Outcomes: caught, NOT CAUGHT, patch failed (stale anchors: rerun
make_patches.py), build failed.
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
DIFFTEST = os.path.dirname(HERE)
ROOT = os.path.dirname(DIFFTEST)


def header(path):
    info = {}
    with open(path) as f:
        for ln in f:
            if not ln.strip():
                break
            k, _, v = ln.partition(':')
            info[k.strip().lower()] = v.strip()
    return info


def has_exe(project):
    try:
        with open(os.path.join(project, 'lakefile.toml')) as f:
            text = f.read()
    except OSError:
        return False
    return re.search(r'\[\[lean_exe\]\][^\[]*name\s*=\s*"rustspec"', text) is not None


def lake(project, args, timeout=3600):
    env = dict(os.environ)
    env['PATH'] = os.path.expanduser('~/.elan/bin') + ':' + env.get('PATH', '')
    return subprocess.run(['lake'] + args, cwd=project, capture_output=True, text=True,
                          timeout=timeout, env=env)


def run_harness(extra, env_extra, failures):
    env = dict(os.environ)
    env.update(env_extra)
    cmd = [sys.executable, os.path.join(DIFFTEST, 'harness.py'), '--tests', '--only-ok-tests',
           '--no-shrink', '--quiet', '--stop-after', '1', '--failures', failures] + extra
    r = subprocess.run(cmd, capture_output=True, text=True, env=env)
    out = r.stdout
    m = re.search(r'FAILURES\s+(\d+)', out)
    nfail = int(m.group(1)) if m else 0
    first = ''
    fdirs = [l.strip() for l in out.splitlines() if l.strip().startswith(failures)]
    if fdirs:
        try:
            with open(os.path.join(fdirs[0], 'report.txt')) as f:
                rep = f.read().splitlines()
            first = '%s: %s' % (os.path.basename(fdirs[0]), ' '.join(
                l.strip() for l in rep if l.startswith('  [')))[:220]
        except OSError:
            pass
    return r.returncode, nfail, first, out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--standin', action='store_true')
    ap.add_argument('--engine', choices=['auto', 'exe', 'lean'], default='auto')
    ap.add_argument('--valid', type=int, default=300)
    ap.add_argument('--seed', type=int, default=777000)
    ap.add_argument('--only', nargs='*')
    ap.add_argument('--project', default=ROOT, help='project to copy (default: this checkout)')
    ap.add_argument('--ref', help='take RustSpec/ and the lake files from this git ref instead')
    a = ap.parse_args()

    base = os.environ.get('TMPDIR')
    if not base or base.startswith('/tmp'):
        sys.exit('run_seeded: set TMPDIR to a scratch directory (not /tmp)')
    patches = sorted(p for p in os.listdir(HERE) if p.endswith('.patch'))
    if a.only:
        patches = [p for p in patches if p[:-6] in a.only]
    work = tempfile.mkdtemp(prefix='seeded-', dir=base)
    results = []
    try:
        copy = None
        engine = 'standin'
        if not a.standin:
            copy = os.path.join(work, 'proj')
            if a.ref:
                os.makedirs(copy)
                arch = subprocess.run(['git', '-C', a.project, 'archive', a.ref, '.'], capture_output=True)
                if arch.returncode != 0:
                    sys.exit('git archive %s failed: %s' % (a.ref, arch.stderr.decode()[:300]))
                subprocess.run(['tar', '-x', '-C', copy], input=arch.stdout, check=True)
            else:
                shutil.copytree(a.project, copy, symlinks=True,
                                ignore=shutil.ignore_patterns('failures', '__pycache__', '.git'))
            engine = a.engine
            if engine == 'auto':
                engine = 'exe' if has_exe(copy) else 'lean'
            targets = ['rustspec'] if engine == 'exe' else [
                'RustSpec.Impl.Elab', 'RustSpec.Impl.Check', 'RustSpec.Impl.LowerDrops', 'RustSpec.Impl.Flatten']
            t = time.time()
            r = lake(copy, ['build'] + targets)
            print('base build (%s): %s in %.0fs' % (engine, 'ok' if r.returncode == 0 else 'FAILED', time.time() - t))
            if r.returncode != 0:
                print(r.stdout[-2000:] + r.stderr[-2000:])
                return 1
        print('engine: %s; harness: tests/ok and %d generated programs per bug' % (engine, a.valid))
        for p in patches:
            name = p[:-6]
            info = header(os.path.join(HERE, p))
            t = time.time()
            if a.standin:
                extra = ['--standin', '--valid', str(a.valid), '--seed', str(a.seed)]
                rc, nfail, first, out = run_harness(extra, {'RUSTSPEC_STANDIN_BUG': info.get('knob', name)},
                                                    os.path.join(work, 'f-' + name))
            else:
                pr = subprocess.run(['patch', '-p1', '-F0', '-s', '--no-backup-if-mismatch', '-i',
                                     os.path.join(HERE, p)], cwd=copy, capture_output=True, text=True)
                if pr.returncode != 0:
                    results.append((name, 'patch failed', info.get('levels', ''), pr.stdout + pr.stderr))
                    print('%-34s patch failed' % name)
                    continue
                try:
                    r = lake(copy, ['build'] + targets)
                    if r.returncode != 0:
                        err = [l for l in (r.stdout + r.stderr).splitlines() if 'error' in l][:3]
                        results.append((name, 'build failed', info.get('levels', ''), ' | '.join(err)[:300]))
                        print('%-34s build failed: %s' % (name, ' | '.join(err)[:200]))
                        continue
                    if engine == 'exe':
                        extra = ['--rustspec', os.path.join(copy, '.lake', 'build', 'bin', 'rustspec')]
                    else:
                        extra = ['--engine', 'lean', '--lean-project', copy]
                    extra += ['--valid', str(a.valid), '--seed', str(a.seed)]
                    rc, nfail, first, out = run_harness(extra, {}, os.path.join(work, 'f-' + name))
                finally:
                    subprocess.run(['patch', '-R', '-p1', '-F0', '-s', '--no-backup-if-mismatch', '-i',
                                    os.path.join(HERE, p)], cwd=copy, capture_output=True)
            if rc == 2 or 'RESULT' not in out:
                verdict = 'harness error'
                first = out[-300:]
            else:
                verdict = 'caught' if nfail > 0 else 'NOT CAUGHT'
            results.append((name, verdict, info.get('levels', ''), first))
            print('%-34s %-11s levels %-16s %4.0fs  %s' % (name, verdict, info.get('levels', ''),
                                                          time.time() - t, first[:150]), flush=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    caught = sum(1 for r in results if r[1] == 'caught')
    print('seeded bugs: %d of %d caught (%s)' % (caught, len(results), engine))
    for name, verdict, _, det in results:
        if verdict != 'caught':
            print('  %s: %s %s' % (name, verdict, det[:300]))
    return 0 if results and caught == len(results) else 1


if __name__ == '__main__':
    sys.exit(main())
