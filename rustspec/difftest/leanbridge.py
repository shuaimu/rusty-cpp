"""Run programs through the real Lean passes before the `rustspec` executable
exists: difftest/lean/Driver.lean, given Surface trees as s-expressions.

The parser is rsast.py's (a stand-in for W1's); everything after it is the real
`elaborate`, `checkProgram`, `Core.run` and `Drops.run (lowerDrops P)`.
"""
import os
import subprocess

import rsast

HERE = os.path.dirname(os.path.abspath(__file__))
OPS = {'+': 'add', '-': 'sub', '*': 'mul', '/': 'div', '%': 'rem', '==': 'eq', '!=': 'ne',
       '<': 'lt', '<=': 'le', '>': 'gt', '>=': 'ge', '&&': 'and', '||': 'or'}


def b(x):
    return 't' if x else 'f'


def ty(t):
    k = t[0]
    if k == 'int':
        return t[1]
    if k == 'bool':
        return 'bool'
    if k == 'unit':
        return 'unit'
    if k == 'named':
        return '(named %s)' % t[1]
    return '(box %s)' % ty(t[1])


def place(p):
    if p.k == 'var':
        return '(var %s)' % p.a[0]
    if p.k == 'field':
        return '(field %s %s)' % (place(p.a[0]), p.a[1])
    return '(deref %s)' % place(p.a[0])


def expr(e):
    k, a = e.k, e.a
    if k == 'int':
        return '(int %s %d %s)' % (b(a[0]), a[1], a[2] or '-')
    if k == 'bool':
        return '(bool %s)' % b(a[0])
    if k == 'unit':
        return 'unit'
    if k == 'place':
        return '(place %s)' % place(a[0])
    if k == 'un':
        return '(%s %s)' % (a[0], expr(a[1]))
    if k == 'bin':
        return '(bin %s %s %s)' % (OPS[a[0]], expr(a[1]), expr(a[2]))
    if k == 'struct':
        return '(struct %s%s)' % (a[0], ''.join(' (%s %s)' % (f, expr(x)) for f, x in a[1]))
    if k == 'box':
        return '(box %s)' % expr(a[0])
    if k == 'call':
        return '(call %s%s)' % (a[0], ''.join(' ' + expr(x) for x in a[1]))
    if k == 'if':
        if a[2] is None:
            return '(ifonly %s %s)' % (expr(a[0]), block(a[1]))
        return '(ite %s %s %s)' % (expr(a[0]), block(a[1]), block(a[2]))
    if k == 'block':
        return '(block %s)' % block(a[0])
    if k == 'assign':
        return '(assign %s %s)' % (place(a[0]), expr(a[1]))
    if k == 'print':
        return '(print %s)' % expr(a[0])
    raise ValueError(k)


def block(bl):
    out = '(nil)' if bl.tail is None else '(tail %s)' % expr(bl.tail)
    for st in reversed(bl.stmts):
        if st.k == 'let':
            m, x, t, e = st.a
            out = '(let %s %s %s %s %s)' % (b(m), x, '-' if t is None else ty(t), expr(e), out)
        else:
            e, semi = st.a
            out = '(stmt %s %s %s)' % (b(semi), expr(e), out)
    return out


def item(it):
    k, a = it.k, it.a
    if k == 'structdef':
        return '(struct %s%s)' % (a[0], ''.join(' (%s %s)' % (f, ty(t)) for f, t in a[1]))
    if k == 'drop':
        return '(drop %s %s)' % (a[0], block(a[1]))
    name, params, ret, body = a
    ps = ' '.join('(p %s %s %s)' % (b(m), x, ty(t)) for m, x, t in params)
    return '(fn %s (%s) %s %s)' % (name, ps, ty(ret if ret is not None else rsast.T_UNIT), block(body))


def sexpr(items):
    return '(prog %s)' % ' '.join(item(it) for it in items)


def run_batch(project, programs, fuel, levels, workdir, timeout=1800):
    """programs: list of (id, source). Returns {id: {level: (status, lines)}} or
    {id: 'reject:<phase>'}; programs our parser rejects get 'reject:parse'."""
    out = {}
    lines = []
    for pid, src in programs:
        try:
            items = rsast.parse_program(src)
        except (rsast.ParseError, RecursionError) as ex:
            out[pid] = 'reject:parse'
            continue
        lines.append('%s %s' % (pid, sexpr(items)))
    if not lines:
        return out
    inp = os.path.join(workdir, 'batch.txt')
    with open(inp, 'w') as f:
        f.write('\n'.join(lines) + '\n')
    env = dict(os.environ)
    env['PATH'] = os.path.expanduser('~/.elan/bin') + ':' + env.get('PATH', '')
    r = subprocess.run(['lake', 'env', 'lean', '--run', os.path.join(HERE, 'lean', 'Driver.lean'),
                        str(fuel), ','.join(levels), inp],
                       cwd=project, capture_output=True, text=True, timeout=timeout, env=env)
    for ln in r.stdout.splitlines():
        if not ln.startswith('RESULT '):
            continue
        parts = ln.split(' ', 4)
        pid, lv, status = parts[1], parts[2], parts[3]
        rest = parts[4] if len(parts) > 4 else ''
        if lv == '-':
            out[pid] = 'reject:' + rest.split(' ')[0]
            continue
        evs = rest.split(',') if rest else []
        out.setdefault(pid, {})[lv] = (status, evs)
    for pid, _ in programs:
        if pid not in out:
            out[pid] = 'error:' + (r.stderr.strip().splitlines() or ['no output'])[-1][:300]
    return out
