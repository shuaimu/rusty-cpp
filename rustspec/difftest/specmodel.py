"""A Python transcription of the milestone-2 spec, used as a stand-in compiler.

  elaborate  RustSpec/Spec/Elab.lean     (Surface -> Core, left-to-right types)
  check      RustSpec/Spec/Typing.lean   (HasTy: types, use after move, loops)
  run        RustSpec/Spec/Core.lean     (Core.eval, handlers by fuel)
             RustSpec/Spec/Basic.lean    (evalInt, checked, buildStruct, dropGlue, M)

It is only a stand-in: the reference is the Lean spec, and it is transcribed
from the Lean rules, not from what Rust does, because its purpose is to find
where the two differ. The rules are relations; this is one deterministic way to
find the derivation, and where the rules leave a choice (the set `L` of a loop,
the set `B` after it) it takes the largest one, as a complete checker must.

Core terms (tuples):
  ('int', t, i) ('bool', b) ('unit',) ('copy', slot, path) ('move', x)
  ('un', op, e) ('bin', op, a, b) ('mk', sid, order, [args]) ('mkenum', eid, k, [args])
  ('box', e) ('unbox', e) ('call', f, [args]) ('ite', c, t, e) ('let', x, ty, init, body)
  ('seq', a, b) ('assign', slot, path, e) ('print', e)
  ('match', slot, path, arms) ('loop', breaks, body) ('brk',) ('cont',) ('ret', e)
  ('coerce', ty, e)
arms: ('nil',) ('wild', body) ('cons', k, moves, binds, body, rest), binds ((i, x), ...)
paths: tuples of ('f', i) / ('d',)
types: ('int', t) ('bool',) ('unit',) ('struct', sid) ('enum', eid) ('box', T) ('never',)
values: ('int', t, i) ('bool', b) ('unit',) ('struct', sid, fs) ('enum', eid, k, fs) ('box', v)

Seeded bugs: `bugs` is a set of names (see BUGS); each mirrors one patch in
difftest/seeded/.
"""
import rsast
from rsast import RANGE, SIGNED

ARITH = ('+', '-', '*', '/', '%')
OPNAME = {'+': 'add', '-': 'sub', '*': 'mul', '/': 'div', '%': 'rem', '==': 'eq',
          '!=': 'ne', '<': 'lt', '<=': 'le', '>': 'gt', '>=': 'ge'}
ARITH_NAMES = ('add', 'sub', 'mul', 'div', 'rem')

T_INT = lambda t: ('int', t)  # noqa: E731
T_BOOL = ('bool',)
T_UNIT = ('unit',)
T_NEVER = ('never',)


class Reject(Exception):
    def __init__(self, phase, msg):
        Exception.__init__(self, '%s: %s' % (phase, msg))
        self.phase = phase


def rej(msg):
    raise Reject('elaborate', msg)


def is_copy(t):
    """Ty.isCopy"""
    return t[0] in ('int', 'bool', 'unit')


def in_range(t, i):
    lo, hi = RANGE[t]
    return lo <= i <= hi


NOT_TYPE_NAMES = ["Box", "Drop", "bool", "u8", "i32", "i64", "u64", "i8", "i16", "u16", "u32",
                  "i128", "u128", "isize", "usize", "f32", "f64", "str", "char", "String", "Self", "self"]
NOT_VARIABLES = ["self", "_", "Some", "None", "Ok", "Err"]


def nodup(xs):
    return len(xs) == len(set(xs))


# ----------------------------------------------------------------------------
# Globals (Elab.lean: `globals`)

class Globals:
    def __init__(self, structs, enums, fns):
        self.structs = structs      # [(name, [(f, Ty)])]
        self.enums = enums          # [(name, [(v, [Ty])])]
        self.fns = fns              # [(name, [Ty], Ty)]

    def struct_idx(self, s):
        for i, (n, _) in enumerate(self.structs):
            if n == s:
                return i
        return None

    def fn_idx(self, f):
        for i, (n, _, _) in enumerate(self.fns):
            if n == f:
                return i
        return None

    def named(self, s):
        return named_ty([n for n, _ in self.structs], [n for n, _ in self.enums], s)


def named_ty(structs, enums, s):
    """namedTy: structs first, then enums."""
    if s in structs:
        return ('struct', structs.index(s))
    if s in enums:
        return ('enum', enums.index(s))
    return None


def resolve_ty(named, t):
    k = t[0]
    if k == 'int':
        return t
    if k in ('bool', 'unit'):
        return t
    if k == 'named':
        return named(t[1])
    if k == 'box':
        r = resolve_ty(named, t[1])
        return None if r is None else ('box', r)
    return None


def sized(structs, enums):
    """`sized`: going into fields (not boxes) always stops within n steps."""
    n = len(structs) + len(enums)

    def ends(k, t):
        if t[0] == 'struct':
            if k == 0:
                return False
            fs = structs[t[1]] if t[1] < len(structs) else []
            return all(ends(k - 1, f) for f in fs)
        if t[0] == 'enum':
            if k == 0:
                return False
            fs = enums[t[1]] if t[1] < len(enums) else []
            return all(ends(k - 1, f) for f in fs)
        return True
    return all(all(ends(n, f) for f in d) for d in structs + enums)


def globals_of(prog):
    sn = [it.a[0] for it in prog if it.k == 'structdef']
    en = [it.a[0] for it in prog if it.k == 'enumdef']
    fnn = [it.a[0] for it in prog if it.k == 'fn']
    drops = [it.a[0] for it in prog if it.k == 'drop']
    if not (nodup(sn + en) and nodup(fnn) and nodup(drops)):
        rej('duplicate item names')
    if any(s in NOT_TYPE_NAMES for s in sn + en):
        rej('reserved type name')
    if any(d not in sn for d in drops):
        rej('Drop impl for something that is not a struct')
    named = lambda s: named_ty(sn, en, s)  # noqa: E731
    structs = []
    for it in prog:
        if it.k == 'structdef':
            name, fields = it.a
            if not nodup([f for f, _ in fields]):
                rej('duplicate field')
            fs = []
            for f, t in fields:
                r = resolve_ty(named, t)
                if r is None:
                    rej('unknown type in struct %s' % name)
                fs.append((f, r))
            structs.append((name, fs))
    enums = []
    for it in prog:
        if it.k == 'enumdef':
            name, vs = it.a
            if not vs or not nodup([v for v, _ in vs]):
                rej('empty enum or duplicate variant')
            rvs = []
            for v, ts in vs:
                rts = []
                for t in ts:
                    r = resolve_ty(named, t)
                    if r is None:
                        rej('unknown type in enum %s' % name)
                    rts.append(r)
                rvs.append((v, rts))
            enums.append((name, rvs))
    fns = []
    for it in prog:
        if it.k == 'fn':
            name, params, ret, _ = it.a
            if not nodup([x for _, x, _ in params]):
                rej('duplicate parameter')
            ps = []
            for _, _, t in params:
                r = resolve_ty(named, t)
                if r is None:
                    rej('unknown parameter type')
                ps.append(r)
            r = resolve_ty(named, ret if ret is not None else rsast.T_UNIT)
            if r is None:
                rej('unknown return type')
            fns.append((name, ps, r))
    if not sized([[t for _, t in fs] for _, fs in structs],
                 [[t for _, ts in vs for t in ts] for _, vs in enums]):
        rej('a type contains itself')
    return Globals(structs, enums, fns)


# ----------------------------------------------------------------------------
# Locals

class Local:
    __slots__ = ('name', 'slot', 'ty', 'mut')

    def __init__(self, name, slot, ty, mut):
        self.name, self.slot, self.ty, self.mut = name, slot, ty, mut


def find(delta, x):
    for v in reversed(delta):
        if v.name == x:
            return v
    return None


def push(delta, x, t, m):
    return delta + [Local(x, len(delta), t, m)]


class Ctl:
    """Elab.lean `Ctl`: the result type of the function (if `return` is allowed),
    and whether `break`/`continue` are."""
    __slots__ = ('ret', 'loop')

    def __init__(self, ret=None, loop=False):
        self.ret, self.loop = ret, loop


NOCTL = Ctl()


def fit(T, A, c):
    if T == A:
        return c
    if T == T_NEVER:
        return ('coerce', A, c)
    return None


def join(T1, T2):
    return T2 if T1 == T_NEVER else T1


def next_expected(exp, T):
    if exp is not None:
        return exp
    return None if T == T_NEVER else T


UNREACHABLE = ('loop', False, ('unit',))


def unboxes(n, c):
    for _ in range(n):
        c = ('unbox', c)
    return c


def lit_ok(t, neg, n):
    v = -n if neg else n
    return in_range(t, v) and (not neg or t in SIGNED)


def moves_of(Ts, bs):
    return any(i < len(Ts) and not is_copy(Ts[i]) for i, _ in bs)


def takes_all_ty(Ts, bs):
    bound = {i for i, _ in bs}
    return all(i in bound or is_copy(Ts[i]) for i in range(len(Ts)))


def breaks(e):
    """SExpr.breaks on the rsast tree, with `if let`/`while let` read as the
    `match`/`loop` that Surface.lean says they are."""
    if e is None:
        return False
    k, a = e.k, e.a
    if k == 'break':
        return True
    if k in ('loop', 'whilelet'):
        # `while let` is a `loop`: its own breaks; its scrutinee is inside the loop
        return False
    if k == 'while':
        return breaks(a[0])
    if k == 'for':
        return breaks(a[2]) or breaks(a[3])
    for kind, x in rsast.sub_nodes(e):
        if kind == 'e':
            if breaks(x):
                return True
        else:
            if block_breaks(x):
                return True
    return False


def block_breaks(b):
    for st in b.stmts:
        if breaks(st.a[3] if st.k == 'let' else st.a[0]):
            return True
    return breaks(b.tail)


class CArm:
    __slots__ = ('pat', 'body', 'ty')

    def __init__(self, pat, body, ty):
        self.pat, self.body, self.ty = pat, body, ty


def is_variant(p, k):
    return p[0] == 'variant' and p[1] == k


def desugar_iflet(e):
    """`if let P = s {t} else {e}` is `match s { P => {t}, _ => {e} }`."""
    p, s, t, f = e.a
    return rsast.N('match', s, [[p, rsast.N('block', t)],
                                [rsast.N('pwild'), rsast.N('block', f if f is not None else rsast.Block())]])


def desugar_whilelet(e):
    """`while let P = s {b}` is `loop { match s { P => {b}, _ => break } }`."""
    p, s, b = e.a
    m = rsast.N('match', s, [[p, rsast.N('block', b)], [rsast.N('pwild'), rsast.N('break')]])
    return rsast.N('loop', rsast.Block([], m))


class Elab:
    def __init__(self, G):
        self.G = G

    # ---- places: FieldOf, ElabP
    def field_of(self, f, t):
        if t[0] == 'struct':
            fields = self.G.structs[t[1]][1]
            for i, (g, ft) in enumerate(fields):
                if g == f:
                    return (('f', i),), ft
            rej('no field %s' % f)
        if t[0] == 'box':
            ps, ft = self.field_of(f, t[1])
            return (('d',),) + ps, ft
        rej('field access on something that is not a struct')

    def place(self, delta, sp):
        """Returns (local, slot, path, Ty)."""
        k = sp.k
        if k == 'var':
            v = find(delta, sp.a[0])
            if v is None:
                rej('unknown variable %s' % sp.a[0])
            return v, v.slot, (), v.ty
        if k == 'field':
            v, slot, path, t = self.place(delta, sp.a[0])
            ps, ft = self.field_of(sp.a[1], t)
            return v, slot, path + ps, ft
        if k == 'deref':
            v, slot, path, t = self.place(delta, sp.a[0])
            if t[0] != 'box':
                rej('deref of a non-box')
            return v, slot, path + (('d',),), t[1]
        raise ValueError(k)

    # ---- ElabE
    def expr(self, K, delta, exp, s):
        """Returns (core, Ty)."""
        k, a = s.k, s.a
        if k == 'int':
            neg, n, suf = a
            if suf is not None:
                t = suf
            elif exp is not None and exp[0] == 'int':
                t = exp[1]
            else:
                t = 'i32'
            if not lit_ok(t, neg, n):
                rej('literal out of range')
            return ('int', t, -n if neg else n), T_INT(t)
        if k == 'bool':
            return ('bool', a[0]), T_BOOL
        if k == 'unit':
            return ('unit',), T_UNIT
        if k == 'place':
            v, slot, path, t = self.place(delta, a[0])
            if is_copy(t):
                return ('copy', slot, path), t
            if v.name == 'self':
                rej('move out of self')
            if path == ():
                return ('move', slot), t
            if all(p == ('d',) for p in path):
                return unboxes(len(path), ('move', slot)), t
            rej('move out of a field')
        if k == 'un':
            op, e = a
            if op == 'neg':
                c, t = self.expr(K, delta, exp, e)
                if t[0] != 'int' or t[1] not in SIGNED:
                    rej('negation of something that is not a signed integer')
                return ('un', 'neg', c), t
            c, t = self.expr(K, delta, T_BOOL, e)
            if t != T_BOOL:
                rej('! on a non-bool')
            return ('un', 'not', c), t
        if k == 'bin':
            op, x, y = a
            if op in ARITH:
                ca, ta = self.expr(NOCTL, delta, exp, x)
                if ta[0] != 'int':
                    rej('arithmetic on a non-integer')
                cb, tb = self.expr(NOCTL, delta, ta, y)
                if tb != ta:
                    rej('operand types differ')
                return ('bin', OPNAME[op], ca, cb), ta
            if op in ('&&', '||'):
                ca, ta = self.expr(K, delta, T_BOOL, x)
                if ta != T_BOOL:
                    rej('&&/|| on a non-bool')
                cb, tb = self.expr(K, delta, T_BOOL, y)
                if tb != T_BOOL:
                    rej('&&/|| on a non-bool')
                if op == '&&':
                    return ('ite', ca, cb, ('bool', False)), T_BOOL
                return ('ite', ca, ('bool', True), cb), T_BOOL
            ca, ta = self.expr(NOCTL, delta, None, x)
            if ta[0] == 'int':
                cb, tb = self.expr(NOCTL, delta, ta, y)
                if tb != ta:
                    rej('comparison of different types')
                return ('bin', OPNAME[op], ca, cb), T_BOOL
            if ta == T_BOOL and op in ('==', '!='):
                cb, tb = self.expr(NOCTL, delta, T_BOOL, y)
                if tb != T_BOOL:
                    rej('comparison of different types')
                return ('bin', OPNAME[op], ca, cb), T_BOOL
            rej('comparison not supported on this type')
        if k == 'struct':
            name, fields = a
            sid = self.G.struct_idx(name)
            if sid is None:
                rej('unknown struct %s' % name)
            dfields = self.G.structs[sid][1]
            order, args = [], []
            for f, e in fields:
                idx = None
                for i, (g, _) in enumerate(dfields):
                    if g == f:
                        idx = i
                        break
                if idx is None:
                    rej('unknown field %s' % f)
                ft = dfields[idx][1]
                c, t = self.expr(NOCTL, delta, ft, e)
                if t != ft:
                    rej('field type mismatch')
                order.append(idx)
                args.append(c)
            if not nodup(order) or len(order) != len(dfields):
                rej('missing or repeated field')
            return ('mk', sid, tuple(order), args), ('struct', sid)
        if k == 'variant':
            en, vn, args = a
            nt = self.G.named(en)
            if nt is None or nt[0] != 'enum':
                rej('%s is not an enum' % en)
            eid = nt[1]
            vs = self.G.enums[eid][1]
            kk = next((i for i, (v, _) in enumerate(vs) if v == vn), None)
            if kk is None:
                rej('unknown variant %s::%s' % (en, vn))
            Ts = vs[kk][1]
            return ('mkenum', eid, kk, self.args(delta, Ts, args)), ('enum', eid)
        if k == 'box':
            inner_exp = exp[1] if exp is not None and exp[0] == 'box' else None
            c, t = self.expr(K, delta, inner_exp, a[0])
            if t == T_NEVER:
                rej('Box::new of something that does not finish')
            return ('box', c), ('box', t)
        if k == 'call':
            f, args = a
            if find(delta, f) is not None:
                rej('call of a local variable')
            i = self.G.fn_idx(f)
            if i is None:
                rej('unknown function %s' % f)
            _, ps, ret = self.G.fns[i]
            return ('call', i, self.args(delta, ps, args)), ret
        if k == 'if':
            c, tb, eb = a
            cc, ct = self.expr(K, delta, T_BOOL, c)
            if ct != T_BOOL:
                rej('condition is not bool')
            if eb is None:
                cthen, tt = self.block(K, delta, False, T_UNIT, tb)
                c2 = fit(tt, T_UNIT, cthen)
                if c2 is None:
                    rej('if without else must be ()')
                return ('ite', cc, c2, ('unit',)), T_UNIT
            cthen, t1 = self.block(K, delta, False, exp, tb)
            celse, t2 = self.block(K, delta, False, next_expected(exp, t1), eb)
            T = join(t1, t2)
            c1, c2 = fit(t1, T, cthen), fit(t2, T, celse)
            if c1 is None or c2 is None:
                rej('if branches differ')
            return ('ite', cc, c1, c2), T
        if k == 'block':
            return self.block(K, delta, False, exp, a[0])
        if k == 'assign':
            sp, e = a
            v, slot, path, t = self.place(delta, sp)
            if not v.mut:
                rej('assignment to an immutable variable')
            if v.name == 'self' and path == ():
                rej('assignment to self')
            c, te = self.expr(K, delta, t, e)
            c2 = fit(te, t, c)
            if c2 is None:
                rej('assignment type mismatch')
            return ('assign', slot, path, c2), T_UNIT
        if k == 'opassign':
            op, sp, e = a
            v, slot, path, t = self.place(delta, sp)
            if t[0] != 'int':
                rej('compound assignment to a non-integer')
            if not v.mut:
                rej('compound assignment to an immutable variable')
            c, te = self.expr(K, delta, t, e)
            if te != t:
                rej('compound assignment type mismatch')
            if 'op_assign_target_first' in ELAB_BUGS:
                return ('assign', slot, path, ('bin', OPNAME[op], ('copy', slot, path), c)), T_UNIT
            h = len(delta)
            return ('let', h, t, c, ('assign', slot, path,
                                     ('bin', OPNAME[op], ('copy', slot, path), ('copy', h, ())))), T_UNIT
        if k == 'print':
            c, t = self.expr(K, delta, None, a[0])
            if t[0] not in ('int', 'bool'):
                rej('println of a non-printable value')
            return ('print', c), T_UNIT
        if k == 'iflet':
            return self.expr(K, delta, exp, desugar_iflet(s))
        if k == 'whilelet':
            return self.expr(K, delta, exp, desugar_whilelet(s))
        if k == 'match':
            return self.match(K, delta, exp, s)
        if k == 'loop':
            K2 = Ctl(K.ret, True)
            c, t = self.block(K2, delta, False, T_UNIT, a[0])
            c2 = fit(t, T_UNIT, c)
            if c2 is None:
                rej('loop body is not ()')
            br = block_breaks(a[0])
            return ('loop', br, c2), (T_UNIT if br else T_NEVER)
        if k == 'while':
            cc, ct = self.expr(Ctl(K.ret, False), delta, T_BOOL, a[0])
            if ct != T_BOOL:
                rej('while condition is not bool')
            cb, tb = self.block(Ctl(K.ret, True), delta, False, T_UNIT, a[1])
            cb2 = fit(tb, T_UNIT, cb)
            if cb2 is None:
                rej('while body is not ()')
            return ('loop', True, ('ite', cc, cb2, ('coerce', T_UNIT, ('brk',)))), T_UNIT
        if k == 'for':
            return self.for_(K, delta, s)
        if k == 'break':
            if not K.loop:
                rej('break outside a loop')
            return ('brk',), T_NEVER
        if k == 'continue':
            if not K.loop:
                rej('continue outside a loop')
            return ('cont',), T_NEVER
        if k == 'return':
            if K.ret is None:
                rej('return not allowed here')
            if a[0] is None:
                if K.ret != T_UNIT:
                    rej('return without a value in a function that has one')
                return ('ret', ('unit',)), T_NEVER
            c, t = self.expr(K, delta, K.ret, a[0])
            c2 = fit(t, K.ret, c)
            if c2 is None:
                rej('return type mismatch')
            return ('ret', c2), T_NEVER
        raise ValueError(k)

    def args(self, delta, Ts, args):
        """ElabAs: exact types, no exits."""
        if len(Ts) != len(args):
            rej('wrong number of arguments')
        out = []
        for T, e in zip(Ts, args):
            c, t = self.expr(NOCTL, delta, T, e)
            if t != T:
                rej('argument type mismatch')
            out.append(c)
        return out

    # ---- for
    def for_(self, K, delta, s):
        m, x, lo, hi, body = s.a
        if x is not None and x in NOT_VARIABLES:
            rej('bad loop variable')
        n = len(delta)
        if lo.k == 'int' and lo.a[2] is None:        # forLit: `0..n`
            cb, tb = self.expr(NOCTL, delta, None, hi)
            if tb[0] != 'int':
                rej('range of a non-integer')
            ca, ta = self.expr(NOCTL, push(delta, '', tb, False), tb, lo)
            if ta != tb:
                rej('range bounds differ')
            c1, c2, i, e = cb, ca, n + 1, n
        else:                                        # forE
            ca, ta = self.expr(NOCTL, delta, None, lo)
            if ta[0] != 'int':
                rej('range of a non-integer')
            cb, tb = self.expr(NOCTL, push(delta, '', ta, False), ta, hi)
            if tb != ta:
                rej('range bounds differ')
            c1, c2, i, e = ca, cb, n, n + 1
        t = ta
        d2 = push(push(push(delta, '', t, False), '', t, False), x if x is not None else '', t, m)
        cbody, tbody = self.block(Ctl(K.ret, True), d2, False, T_UNIT, body)
        cbody2 = fit(tbody, T_UNIT, cbody)
        if cbody2 is None:
            rej('for body is not ()')
        it = t[1]
        core = ('let', n, t, c1, ('let', n + 1, t, c2, ('loop', True,
                ('ite', ('bin', 'le' if 'for_end_inclusive' in ELAB_BUGS else 'lt', ('copy', i, ()), ('copy', e, ())),
                 ('let', n + 2, t, ('copy', i, ()),
                  ('seq', ('assign', i, (), ('bin', 'add', ('copy', i, ()), ('int', it, 1))), cbody2)),
                 ('coerce', T_UNIT, ('brk',))))))
        return core, T_UNIT

    # ---- match
    def match(self, K, delta, exp, s):
        sc, arms = s.a
        if sc.k == 'place':
            v, slot, path, t = self.place(delta, sc.a[0])
            if t[0] == 'enum':
                eid = t[1]
                movable = path == () and v.name != 'self'
                err = None
                try:
                    cs = self.arms(K, delta, exp, ('enum', eid, False, movable), arms)
                    if not self.covers(('enum', eid), cs):
                        rej('match does not cover every variant')
                    T = join_arms(cs)
                    ca = enum_arms(T, cs)
                    if ca is None:
                        rej('match arms differ')
                    return ('match', slot, path, ca), T
                except Reject as ex:
                    err = ex
                if path == ():
                    raise err
                # matchUnbox: some arm moves; the content is taken out first
                c, tc = self.expr(K, delta, None, sc)
                if tc != ('enum', eid):
                    rej('match on *x')
                h = len(delta)
                cs = self.arms(K, push(delta, '', tc, False), exp, ('enum', eid, True, True), arms)
                if not any(a.pat[0] == 'variant' and a.pat[2] for a in cs):
                    raise err
                if not self.covers(('enum', eid), cs):
                    rej('match does not cover every variant')
                T = join_arms(cs)
                ca = enum_arms(T, cs)
                if ca is None:
                    rej('match arms differ')
                return ('let', h, tc, c, ('match', h, (), ca)), T
        c, tc = self.expr(K, delta, None, sc)
        h = len(delta)
        if tc[0] == 'enum':            # matchValue (or a place: see above)
            if sc.k == 'place':
                rej('match on a place of this type')
            cs = self.arms(K, push(delta, '', tc, False), exp, ('enum', tc[1], True, True), arms)
            if not self.covers(('enum', tc[1]), cs):
                rej('match does not cover every variant')
            T = join_arms(cs)
            ca = enum_arms(T, cs)
            if ca is None:
                rej('match arms differ')
            return ('let', h, tc, c, ('match', h, (), ca)), T
        if tc[0] == 'int':             # matchInt
            cs = self.arms(K, push(delta, '', tc, False), exp, ('int', tc[1]), arms)
            if not any(a.pat == ('wild',) for a in cs):
                rej('match on an integer without `_`')
            T = join_arms(cs)
            ci = int_arms(h, tc[1], T, cs)
            if ci is None:
                rej('match arms differ')
            return ('let', h, tc, c, ci), T
        rej('match on something that is not an enum or an integer')

    def covers(self, sc, cs):
        if any(a.pat == ('wild',) for a in cs):
            return True
        n = len(self.G.enums[sc[1]][1])
        return all(any(is_variant(a.pat, k) for a in cs) for k in range(n))

    def arms(self, K, delta, exp, sc, arms):
        """ElabArms. sc: ('enum', eid, owned, movable) or ('int', t)."""
        seen = []
        out = []
        for p, body in arms:
            cp, d2 = self.pat(delta, sc, seen, p)
            c, T = self.expr(K, d2, exp, body)
            out.append(CArm(cp, c, T))
            exp = next_expected(exp, T)
            seen.append(cp)
        return out

    def pat(self, delta, sc, seen, p):
        """elabPat"""
        if ('wild',) in seen:
            rej('arm after `_`')
        if sc[0] == 'enum' and p.k == 'pvariant':
            _, eid, owned, movable = sc
            en, vn, bs = p.a
            if self.G.named(en) != ('enum', eid):
                rej('pattern of another type')
            vs = self.G.enums[eid][1]
            k = next((i for i, (v, _) in enumerate(vs) if v == vn), None)
            if k is None:
                rej('unknown variant in a pattern')
            Ts = vs[k][1]
            if any(is_variant(q, k) for q in seen):
                rej('variant matched twice')
            if not nodup([x for _, x in bs if x is not None]):
                rej('a name bound twice in a pattern')
            cbs, d2 = self.bind_fields(delta, bs, Ts)
            mv = moves_of(Ts, cbs)
            if mv and not (movable and takes_all_ty(Ts, cbs)):
                rej('an arm that moves must take the whole variable')
            if owned and not takes_all_ty(Ts, cbs):
                rej('an arm on a temporary must take every field that is not Copy')
            return ('variant', k, mv, tuple(cbs)), d2
        if sc[0] == 'enum' and p.k == 'pwild':
            _, eid, owned, _ = sc
            vs = self.G.enums[eid][1]
            if owned:
                for k in range(len(vs)):
                    if not any(is_variant(q, k) for q in seen) and not takes_all_ty(vs[k][1], []):
                        rej('`_` on a temporary leaves a field behind')
            return ('wild',), delta
        if sc[0] == 'int' and p.k == 'pint':
            neg, n = p.a
            t = sc[1]
            v = -n if neg else n
            if not lit_ok(t, neg, n) or ('int', v) in seen:
                rej('bad or repeated integer pattern')
            return ('int', v), delta
        if sc[0] == 'int' and p.k == 'pwild':
            return ('wild',), delta
        rej('pattern does not fit the scrutinee')

    def bind_fields(self, delta, bs, Ts):
        if len(bs) != len(Ts):
            rej('wrong number of fields in a pattern')
        out = []
        for i, ((m, x), T) in enumerate(zip(bs, Ts)):
            if x is None:
                continue
            if x in NOT_VARIABLES:
                rej('bad name in a pattern')
            out.append((i, len(delta)))
            delta = push(delta, x, T, m)
        return out, delta

    # ---- ElabB
    def block(self, K, delta, dead, exp, b):
        return self.stmts(K, delta, dead, exp, b.stmts, 0, b.tail)

    def stmts(self, K, delta, dead, exp, stmts, i, tail):
        if i == len(stmts):
            if tail is not None:
                return self.expr(K, delta, exp, tail)
            if dead:
                return UNREACHABLE, T_NEVER
            return ('unit',), T_UNIT
        st = stmts[i]
        if st.k == 'let':
            m, x, ann, e = st.a
            if x in NOT_VARIABLES:
                rej('bad variable name')
            if ann is None:
                c, t = self.expr(K, delta, None, e)
                if t == T_NEVER:
                    rej('`let` without a type of something that does not finish')
                d2 = dead
            else:
                t = resolve_ty(self.G.named, ann)
                if t is None:
                    rej('unknown type')
                c0, te = self.expr(K, delta, t, e)
                c = fit(te, t, c0)
                if c is None:
                    rej('let type mismatch')
                d2 = dead or te == T_NEVER
            cr, tr = self.stmts(K, push(delta, x, t, m), d2, exp, stmts, i + 1, tail)
            return ('let', len(delta), t, c, cr), tr
        e, semi = st.a
        if semi:
            c, A = self.expr(K, delta, None, e)
        else:
            if not rsast.is_blocklike(e) or (i + 1 == len(stmts) and tail is None):
                rej('statement without `;`')
            c, A = self.expr(K, delta, T_UNIT, e)
            if A not in (T_UNIT, T_NEVER):
                rej('statement without `;` must be ()')
        cr, tr = self.stmts(K, delta, dead or A == T_NEVER, exp, stmts, i + 1, tail)
        return ('seq', c, cr), tr


def join_arms(cs):
    T = T_NEVER
    for a in reversed(cs):
        T = join(a.ty, T)
    return T


def enum_arms(T, cs):
    out = []
    for a in cs:
        if a.pat == ('wild',):
            c = fit(a.ty, T, a.body)
            if c is None:
                return None
            arms = ('wild', c)
            for k, mv, bs, body in reversed(out):
                arms = ('cons', k, mv, bs, body, arms)
            return arms
        if a.pat[0] != 'variant':
            return None
        c = fit(a.ty, T, a.body)
        if c is None:
            return None
        out.append((a.pat[1], a.pat[2], a.pat[3], c))
    arms = ('nil',)
    for k, mv, bs, body in reversed(out):
        arms = ('cons', k, mv, bs, body, arms)
    return arms


def int_arms(x, t, T, cs):
    if not cs:
        return None
    a = cs[0]
    if a.pat[0] == 'int':
        c = fit(a.ty, T, a.body)
        rest = int_arms(x, t, T, cs[1:])
        if c is None or rest is None:
            return None
        return ('ite', ('bin', 'eq', ('copy', x, ()), ('int', t, a.pat[1])), c, rest)
    if a.pat == ('wild',):
        return fit(a.ty, T, a.body)
    return None


class Program:
    def __init__(self, structs, enums, fns, main):
        self.structs = structs   # [([Ty], drop_body|None)]
        self.enums = enums       # [[[Ty]]]: per enum, per variant, the field types
        self.fns = fns           # [([Ty], Ty, body)]
        self.main = main


def elaborate(prog):
    G = globals_of(prog)
    E = Elab(G)
    drops = {it.a[0]: it.a[1] for it in prog if it.k == 'drop'}
    structs = []
    for sid, (name, fields) in enumerate(G.structs):
        body = None
        if name in drops:
            c, t = E.block(Ctl(T_UNIT, False), [Local('self', 0, ('struct', sid), True)], False, T_UNIT, drops[name])
            body = fit(t, T_UNIT, c)
            if body is None:
                rej('Drop body must be ()')
        structs.append(([t for _, t in fields], body))
    fns = []
    for it, (name, ps, ret) in zip([i for i in prog if i.k == 'fn'], G.fns):
        params = it.a[1]
        if any(x in NOT_VARIABLES for _, x, _ in params):
            rej('bad parameter name')
        delta = []
        for (m, x, _), t in zip(params, ps):
            delta = push(delta, x, t, m)
        c, t = E.block(Ctl(ret, False), delta, False, ret, it.a[3])
        c2 = fit(t, ret, c)
        if c2 is None:
            rej('function %s returns the wrong type' % name)
        fns.append((ps, ret, c2))
    main = G.fn_idx('main')
    if main is None:
        rej('no main')
    if G.fns[main][1] != [] or G.fns[main][2] != T_UNIT:
        rej('main must take nothing and return ()')
    return Program(structs, [[ts for _, ts in vs] for _, vs in G.enums], fns, main)


# ----------------------------------------------------------------------------
# Checking (Typing.lean)

def cfail(msg):
    raise Reject('check', msg)


def path_ty(P, t, path):
    for pr in path:
        if pr[0] == 'f':
            if t[0] != 'struct':
                cfail('bad path')
            fs = P.structs[t[1]][0]
            if pr[1] >= len(fs):
                cfail('bad field')
            t = fs[pr[1]]
        else:
            if t[0] != 'box':
                cfail('bad deref')
            t = t[1]
    return t


def bin_ty(op, A):
    if A[0] == 'int':
        return A if op in ARITH_NAMES else T_BOOL
    if A == T_BOOL and op in ('eq', 'ne'):
        return T_BOOL
    cfail('operator type')


class TCtl:
    """Typing.lean `Ctl`. brk/cont are lists that collect the inits at every
    `break`/`continue` of the innermost loop (None: not allowed)."""
    __slots__ = ('ret', 'brk', 'cont')

    def __init__(self, ret=None, brk=None, cont=None):
        self.ret, self.brk, self.cont = ret, brk, cont


TNOCTL = TCtl()


def max_slot(e, acc):
    """The largest slot that a Core term mentions."""
    k = e[0]
    if k in ('copy', 'move', 'assign', 'let', 'match'):
        acc[0] = max(acc[0], e[1])
    if k == 'match':
        def arms(a):
            if a[0] == 'wild':
                max_slot(a[1], acc)
            elif a[0] == 'cons':
                for _, x in a[3]:
                    acc[0] = max(acc[0], x)
                max_slot(a[4], acc)
                arms(a[5])
        arms(e[3])
        return
    for x in e[1:]:
        if isinstance(x, tuple) and x and isinstance(x[0], str) and x[0] in CORE_TAGS:
            max_slot(x, acc)
        elif isinstance(x, list):
            for y in x:
                max_slot(y, acc)


CORE_TAGS = {'int', 'bool', 'unit', 'copy', 'move', 'un', 'bin', 'mk', 'mkenum', 'box', 'unbox', 'call',
             'ite', 'let', 'seq', 'assign', 'print', 'match', 'loop', 'brk', 'cont', 'ret', 'coerce'}


class Checker:
    def __init__(self, P, nslots):
        self.P = P
        self.ALL = frozenset(range(nslots))

    def tys(self, G, I, args, Ts):
        if len(args) != len(Ts):
            cfail('arity')
        for a, T in zip(args, Ts):
            t, I = self.ty(TNOCTL, G, I, a)
            if t != T:
                cfail('argument type')
        return I

    def ty(self, K, G, I, e):
        """HasTy: returns (type, inits after). G: dict slot->Ty, I: frozenset."""
        P = self.P
        k = e[0]
        if k == 'int':
            if not in_range(e[1], e[2]):
                cfail('literal range')
            return ('int', e[1]), I
        if k == 'bool':
            return T_BOOL, I
        if k == 'unit':
            return T_UNIT, I
        if k == 'copy':
            _, slot, path = e
            if slot not in G or slot not in I:
                cfail('use of a moved or unknown variable')
            t = path_ty(P, G[slot], path)
            if not is_copy(t):
                cfail('copy of a non-Copy value')
            return t, I
        if k == 'move':
            x = e[1]
            if x not in G or x not in I:
                cfail('use of a moved or unknown variable')
            if is_copy(G[x]):
                cfail('move of a Copy value')
            return G[x], I - {x}
        if k == 'un':
            t, I1 = self.ty(K, G, I, e[2])
            if e[1] == 'neg':
                if t[0] != 'int' or t[1] not in SIGNED:
                    cfail('neg')
            elif t != T_BOOL:
                cfail('not')
            return t, I1
        if k == 'bin':
            ta, I1 = self.ty(TNOCTL, G, I, e[2])
            tb, I2 = self.ty(TNOCTL, G, I1, e[3])
            if ta != tb:
                cfail('operand types')
            return bin_ty(e[1], ta), I2
        if k == 'mk':
            _, sid, order, args = e
            if sid >= len(P.structs):
                cfail('struct')
            fs = P.structs[sid][0]
            if not nodup(order) or len(order) != len(fs) or any(i >= len(fs) for i in order):
                cfail('struct fields')
            return ('struct', sid), self.tys(G, I, args, [fs[i] for i in order])
        if k == 'mkenum':
            _, eid, kk, args = e
            if eid >= len(P.enums) or kk >= len(P.enums[eid]):
                cfail('enum')
            return ('enum', eid), self.tys(G, I, args, P.enums[eid][kk])
        if k == 'unbox':
            t, I1 = self.ty(K, G, I, e[1])
            if t[0] != 'box':
                cfail('unbox of a non-box')
            return t[1], I1
        if k == 'box':
            t, I1 = self.ty(K, G, I, e[1])
            return ('box', t), I1
        if k == 'call':
            _, f, args = e
            if f >= len(P.fns):
                cfail('fn')
            ps, ret, _ = P.fns[f]
            return ret, self.tys(G, I, args, ps)
        if k == 'ite':
            tc, I0 = self.ty(K, G, I, e[1])
            if tc != T_BOOL:
                cfail('cond')
            t1, I1 = self.ty(K, G, I0, e[2])
            t2, I2 = self.ty(K, G, I0, e[3])
            if t1 != t2:
                cfail('branches')
            return t1, I1 & I2
        if k == 'let':
            _, x, T, init, body = e
            if x in G:
                cfail('slot reused')
            t, I1 = self.ty(K, G, I, init)
            if t != T:
                cfail('let type')
            G2 = dict(G)
            G2[x] = T
            r, I2 = self.ty(K, G2, I1 | {x}, body)
            return r, I2 - {x}
        if k == 'seq':
            _, I1 = self.ty(K, G, I, e[1])
            return self.ty(K, G, I1, e[2])
        if k == 'assign':
            _, x, path, rhs = e
            if x not in G:
                cfail('assign to unknown')
            T = path_ty(P, G[x], path)
            t, I1 = self.ty(K, G, I, rhs)
            if t != T:
                cfail('assign type')
            if path == ():
                return T_UNIT, I1 | {x}
            if x not in I1:
                cfail('assignment to a part of a moved variable')
            return T_UNIT, I1
        if k == 'print':
            t, I1 = self.ty(K, G, I, e[1])
            if t[0] not in ('int', 'bool'):
                cfail('print')
            return T_UNIT, I1
        if k == 'match':
            _, slot, path, arms = e
            if slot not in G or slot not in I:
                cfail('match on a moved or unknown variable')
            t = path_ty(P, G[slot], path)
            if t[0] != 'enum':
                cfail('match on a non-enum')
            vs = P.enums[t[1]]
            if not arms_covers(arms, len(vs)):
                cfail('match does not cover')
            T, I2 = self.arms(K, G, I, slot, path, vs, arms)
            return T, I2
        if k == 'loop':
            _, br, body = e
            L = I
            while True:
                brks, conts = [], []
                K2 = TCtl(K.ret, brks if br else None, (L, conts))
                t, I1 = self.ty(K2, G, L, body)
                if t != T_UNIT:
                    cfail('loop body is not ()')
                L2 = L & I1
                for c in conts:
                    L2 = L2 & c
                if L2 == L:
                    break
                L = L2
            if not br:
                return T_NEVER, self.ALL
            B = self.ALL
            for b in brks:
                B = B & b
            return T_UNIT, B
        if k == 'brk':
            if K.brk is None:
                cfail('break outside a loop')
            K.brk.append(I)
            return T_NEVER, self.ALL
        if k == 'cont':
            if K.cont is None:
                cfail('continue outside a loop')
            K.cont[1].append(I)
            return T_NEVER, self.ALL
        if k == 'ret':
            if K.ret is None:
                cfail('return not allowed')
            t, _ = self.ty(K, G, I, e[1])
            if t != K.ret:
                cfail('return type')
            return T_NEVER, self.ALL
        if k == 'coerce':
            t, I1 = self.ty(K, G, I, e[2])
            if t != T_NEVER:
                cfail('coerce of something that finishes')
            return e[1], I1
        raise ValueError(k)

    def arms(self, K, G, I, slot, path, vs, a):
        """HasArms: returns (type or None for any, inits)."""
        if a[0] == 'nil':
            return None, self.ALL
        if a[0] == 'wild':
            return self.ty(K, G, I, a[1])
        _, kk, mv, bs, body, rest = a
        if kk >= len(vs):
            cfail('variant')
        Fs = vs[kk]
        # ArmOk
        if any(i >= len(Fs) for i, _ in bs):
            cfail('field')
        if any(x in G for _, x in bs):
            cfail('pattern variable not fresh')
        if not nodup([x for _, x in bs]):
            cfail('pattern variables not distinct')
        if not mv and any(not is_copy(Fs[i]) for i, _ in bs):
            cfail('binding a non-Copy field without moving')
        if mv:
            if path != () or not nodup([i for i, _ in bs]) or \
                    any(not is_copy(Fs[i]) and i not in [j for j, _ in bs] for i in range(len(Fs))):
                cfail('moving arm leaves something behind')
        G2 = dict(G)
        for i, x in bs:
            G2[x] = Fs[i]
        bound = {x for _, x in bs}
        I_in = frozenset(y for y in self.ALL if y in bound or (y in I and not (mv and y == slot)))
        T1, I1 = self.ty(K, G2, I_in, body)
        T2, I2 = self.arms(K, G, I, slot, path, vs, rest)
        if T2 is not None and T1 != T2:
            cfail('arms differ')
        return T1, (I1 - bound) & I2


def arms_covers(a, n):
    variants = []
    wild = False
    while a[0] == 'cons':
        variants.append(a[1])
        a = a[5]
    if a[0] == 'wild':
        wild = True
    return wild or (bool(variants) and all(k in variants for k in range(n)))


def keeps_self(e):
    k = e[0]
    if k in ('int', 'bool', 'unit', 'copy', 'brk', 'cont'):
        return True
    if k == 'move':
        return e[1] != 0
    if k in ('un',):
        return keeps_self(e[2])
    if k in ('box', 'unbox', 'print', 'ret'):
        return keeps_self(e[1])
    if k in ('loop', 'coerce'):
        return keeps_self(e[2])
    if k in ('bin',):
        return keeps_self(e[2]) and keeps_self(e[3])
    if k == 'seq':
        return keeps_self(e[1]) and keeps_self(e[2])
    if k == 'let':
        return keeps_self(e[3]) and keeps_self(e[4])
    if k in ('mk', 'mkenum'):
        return all(keeps_self(a) for a in e[3])
    if k == 'call':
        return all(keeps_self(a) for a in e[2])
    if k == 'ite':
        return keeps_self(e[1]) and keeps_self(e[2]) and keeps_self(e[3])
    if k == 'assign':
        return (e[1] != 0 or e[2] != ()) and keeps_self(e[3])
    if k == 'match':
        x = e[1]
        a = e[3]
        while a[0] == 'cons':
            if (a[2] and x == 0) or not keeps_self(a[4]):
                return False
            a = a[5]
        if a[0] == 'wild':
            return keeps_self(a[1])
        return True
    raise ValueError(k)


def nslots(body, nparams):
    acc = [nparams]
    max_slot(body, acc)
    return acc[0] + 2


def check(P):
    for ps, ret, body in P.fns:
        C = Checker(P, nslots(body, len(ps)))
        G = {i: t for i, t in enumerate(ps)}
        t, _ = C.ty(TCtl(ret, None, None), G, frozenset(range(len(ps))), body)
        if t != ret:
            cfail('return type')
    for sid, (_, body) in enumerate(P.structs):
        if body is not None:
            C = Checker(P, nslots(body, 1))
            t, _ = C.ty(TCtl(T_UNIT, None, None), {0: ('struct', sid)}, frozenset([0]), body)
            if t != T_UNIT:
                cfail('drop body type')
            if not keeps_self(body):
                cfail('drop body moves self')
    if P.main >= len(P.fns) or P.fns[P.main][0] != [] or P.fns[P.main][1] != T_UNIT:
        cfail('main')


# ----------------------------------------------------------------------------
# Running (Core.lean, Basic.lean)

class Panic(Exception):
    pass


class Timeout(Exception):
    pass


class Stuck(Exception):
    pass


class Exit(Exception):
    """Out.exit: kind 'brk', 'cont' or 'ret' (with a value)."""
    def __init__(self, kind, v=None):
        Exception.__init__(self, kind)
        self.kind, self.v = kind, v


BUGS = {
    # name: (spec file, levels where the patched executable differs)
    'assign_drop_first': 'Core',          # p = e drops p before evaluating e
    'assign_no_drop': 'Core',             # p = e does not drop the old value
    'fields_drop_reverse': 'Basic',       # struct fields dropped last to first
    'drop_impl_after_fields': 'Basic',    # Drop::drop runs after the fields are dropped
    'drop_impl_changes_lost': 'Basic',    # fields dropped as they were before Drop::drop
    'box_content_not_dropped': 'Basic',   # dropping a box forgets its content
    'vars_decl_order': 'Core',            # a block's variables dropped first to last
    'params_first_to_last': 'Core',       # parameters dropped first to last
    'right_operand_first': 'Core',        # b evaluated before a in a op b
    'args_right_to_left': 'Core',         # call arguments evaluated last to first
    'fields_decl_order': 'Core',          # struct literal fields evaluated in declaration order
    'no_overflow_check': 'Basic',         # arithmetic never overflows
    'rem_sign': 'Basic',                  # % takes the sign of the divisor (floor mod)
    'div_floor': 'Basic',                 # / rounds toward negative infinity
    'min_rem_no_panic': 'Basic',          # MIN % -1 gives 0 instead of panicking
    'neg_unchecked': 'Basic',             # -MIN does not panic
    'and_no_short_circuit': 'Core',       # && always evaluates its right side
    'or_no_short_circuit': 'Core',        # || always evaluates its right side
    'stmt_value_not_dropped': 'Core',     # the value of `e;` is not dropped
    # in the drop lowering (Impl/LowerDrops.lean): the sanitizer finds the leak
    'lower_forgets_param_drop': 'Lower',  # parameter 0 is never dropped
    'lower_forgets_scope_drop': 'Lower',  # a `let` variable is never dropped
    'lower_forgets_field_assign_drop': 'Lower',  # `p.f = e` forgets the old field
    # in the flattener (Impl/Flatten.lean): the temporary of `e;` keeps its value
    'flatten_forgets_discard': 'Flat',
    # milestone 2
    'arm_vars_first_to_last': 'Core',     # a match arm's variables dropped first to last
    'continue_is_break': 'Core',          # `continue` leaves the loop
    'exit_skips_scope_end': 'Core',       # exits do not end the scopes they leave
    'op_assign_target_first': 'Elab',     # `p += e` reads p before evaluating e
    'for_end_inclusive': 'Elab',          # `a..b` includes b
    'lower_break_forgets_drops': 'Lower',   # `break` leaves its loop body's variables undropped
    'lower_return_forgets_drops': 'Lower',  # `return` leaves every variable undropped
    'flatten_arm_value_lost': 'Flat',     # a variant arm's value goes to a temporary, not dst
}

# Seeded bugs in the elaborator: set by standin/rustspec before compile_source.
ELAB_BUGS = set()


def bug_levels(name):
    return {'Core': ('core',), 'Basic': ('core', 'drops', 'flat'), 'Elab': ('core', 'drops', 'flat'),
            'Lower': ('drops', 'flat'), 'Flat': ('flat',)}[BUGS[name]]


def needs_drop(v):
    """Val.needsDrop"""
    return v[0] in ('struct', 'enum', 'box')


def val_is_copy(v):
    return v[0] in ('int', 'bool', 'unit')


class Machine:
    def __init__(self, P, bugs=()):
        self.P = P
        self.bugs = set(bugs)
        self.trace = []

    # ---- values
    def checked(self, t, i):
        if in_range(t, i) or 'no_overflow_check' in self.bugs:
            return ('int', t, i)
        raise Panic()

    @staticmethod
    def tdiv(a, b):
        q = abs(a) // abs(b)
        return q if (a < 0) == (b < 0) else -q

    def eval_int(self, op, t, a, b):
        if op == 'add':
            return self.checked(t, a + b)
        if op == 'sub':
            return self.checked(t, a - b)
        if op == 'mul':
            return self.checked(t, a * b)
        if op == 'div':
            if b == 0:
                raise Panic()
            if 'div_floor' in self.bugs:
                return self.checked(t, a // b)
            return self.checked(t, self.tdiv(a, b))
        if op == 'rem':
            if b == 0:
                raise Panic()
            if not in_range(t, self.tdiv(a, b)) and 'min_rem_no_panic' not in self.bugs:
                raise Panic()
            if 'rem_sign' in self.bugs:
                return self.checked(t, a % b)
            return self.checked(t, a - b * self.tdiv(a, b))
        return ('bool', {'eq': a == b, 'ne': a != b, 'lt': a < b, 'le': a <= b,
                         'gt': a > b, 'ge': a >= b}[op])

    def eval_bin(self, op, v, w):
        if v[0] == 'int' and w[0] == 'int':
            if v[1] != w[1]:
                raise Stuck()
            return self.eval_int(op, v[1], v[2], w[2])
        if v[0] == 'bool' and w[0] == 'bool' and op in ('eq', 'ne'):
            return ('bool', (v[1] == w[1]) == (op == 'eq'))
        raise Stuck()

    def eval_un(self, op, v):
        if op == 'neg' and v[0] == 'int':
            if v[1] not in SIGNED:
                raise Stuck()
            if 'neg_unchecked' in self.bugs:
                return ('int', v[1], -v[2])
            return self.checked(v[1], -v[2])
        if op == 'not' and v[0] == 'bool':
            return ('bool', not v[1])
        raise Stuck()

    @staticmethod
    def read(v, path):
        for pr in path:
            if pr[0] == 'f':
                if v[0] != 'struct' or pr[1] >= len(v[2]):
                    return None
                v = v[2][pr[1]]
            else:
                if v[0] != 'box':
                    return None
                v = v[1]
        return v

    @staticmethod
    def write(v, path, w):
        if not path:
            return w
        pr = path[0]
        if pr[0] == 'f':
            if v[0] != 'struct' or pr[1] >= len(v[2]):
                return None
            inner = Machine.write(v[2][pr[1]], path[1:], w)
            if inner is None:
                return None
            fs = list(v[2])
            fs[pr[1]] = inner
            return ('struct', v[1], tuple(fs))
        if v[0] != 'box':
            return None
        inner = Machine.write(v[1], path[1:], w)
        return None if inner is None else ('box', inner)

    # ---- handlers
    def call(self, n, f, vs):
        """(handlers P n).call f vs"""
        if n == 0:
            raise Timeout()
        if f >= len(self.P.fns):
            raise Stuck()
        ps, _, body = self.P.fns[f]
        if len(vs) != len(ps):
            raise Stuck()
        H = n - 1
        env = {i: ('live', v) for i, v in enumerate(vs)}
        leftover = None
        returned = False
        try:
            r = self.eval(H, env, body)
        except Exit as ex:
            if ex.kind == 'ret':        # M.catchReturn
                r = ex.v
                returned = True
            else:
                leftover = ex           # M.ensure still cleans up, then M.runIn: stuck
                r = None
        order = range(len(ps)) if 'params_first_to_last' in self.bugs else reversed(range(len(ps)))
        for x in order:
            if x == 0 and 'lower_forgets_param_drop' in self.bugs:
                self.end_clean(env, x)
            elif returned and 'lower_return_forgets_drops' in self.bugs:
                self.end_clean(env, x)
            else:
                self.end_scope(H, env, x)
        if leftover is not None:
            raise Stuck()
        return r

    def end_clean(self, env, x):
        """Drops.endClean: the scope ends with nothing left to drop."""
        s = env.get(x)
        if s is None or (s != 'moved' and needs_drop(s[1])):
            raise Stuck()
        del env[x]

    def drop(self, n, v):
        """(handlers P n).drop v"""
        if n == 0:
            if v[0] == 'hole':
                raise Stuck()
            if val_is_copy(v):
                return
            raise Timeout()
        H = n - 1
        k = v[0]
        if k in ('int', 'bool', 'unit'):
            return
        if k == 'box':
            if 'box_content_not_dropped' in self.bugs:
                return
            self.drop(H, v[1])
            return
        if k == 'hole':
            raise Stuck()
        if k == 'enum':
            self.drop_all(H, v[3])
            return
        sid, fs = v[1], v[2]
        body = self.P.structs[sid][1] if sid < len(self.P.structs) else None
        if body is None:
            self.drop_all(H, fs)
            return
        if 'drop_impl_after_fields' in self.bugs:
            self.drop_all(H, fs)
            self.run_drop_impl(H, body, v)
            return
        new = self.run_drop_impl(H, body, v)
        if new[0] != 'struct':
            raise Stuck()
        self.drop_all(H, fs if 'drop_impl_changes_lost' in self.bugs else new[2])

    def drop_all(self, H, fs):
        order = list(fs)
        if 'fields_drop_reverse' in self.bugs:
            order.reverse()
        for v in order:
            self.drop(H, v)

    def run_drop_impl(self, H, body, self_v):
        """runDropImpl: M.runIn (catchReturn body; drop the result; takeSlot 0)."""
        env = {0: ('live', self_v)}
        try:
            r = self.eval(H, env, body)
        except Exit as ex:
            if ex.kind != 'ret':
                raise Stuck()
            r = ex.v
        self.drop(H, r)
        s = env.get(0)
        if s is None or s == 'moved':
            raise Stuck()
        env[0] = 'moved'
        return s[1]

    # ---- frame operations
    def end_scope(self, H, env, x):
        s = env.get(x)
        if s is None:
            raise Stuck()
        del env[x]
        if s != 'moved':
            self.drop(H, s[1])

    def declare(self, env, x, v):
        if x in env:
            raise Stuck()
        env[x] = ('live', v)

    def take_slot(self, env, x):
        s = env.get(x)
        if s is None or s == 'moved':
            raise Stuck()
        env[x] = 'moved'
        return s[1]

    def assign_to(self, H, env, slot, path, v):
        s = env.get(slot)
        if s == 'moved' and path == ():
            env[slot] = ('live', v)
            return
        if s is None or s == 'moved':
            raise Stuck()
        old = s[1]
        w = self.read(old, path)
        if w is None:
            raise Stuck()
        if path and 'lower_forgets_field_assign_drop' in self.bugs:
            if needs_drop(w):
                raise Stuck()
        elif 'assign_no_drop' not in self.bugs:
            self.drop(H, w)
        new = self.write(old, path, v)
        if new is None:
            raise Stuck()
        env[slot] = ('live', new)

    def ensure(self, H, run, cleanup):
        """M.ensure: cleanup after a normal result or an exit, not after a
        panic, a timeout or stuck."""
        try:
            r = run()
        except Exit:
            cleanup()
            raise
        cleanup()
        return r

    def ensure_exit(self, H, run, cleanup):
        """M.ensure, with the kind of exit (None after a normal result) for the cleanup."""
        try:
            r = run()
        except Exit as ex:
            cleanup(ex.kind)
            raise
        cleanup(None)
        return r

    def end_var(self, H, env, x, kind):
        """End the scope of x, left normally (kind None) or by an exit. With a seeded
        bug of the drop lowering, an exit leaves x undropped, and Drops.endClean is stuck
        if x still holds something that needs dropping."""
        if kind is not None and (('lower_break_forgets_drops' in self.bugs and kind == 'brk')
                                 or ('lower_return_forgets_drops' in self.bugs and kind == 'ret')):
            self.end_clean(env, x)
        else:
            self.end_scope(H, env, x)

    def no_exit(self, H, env, e):
        try:
            return self.eval(H, env, e)
        except Exit:
            raise Stuck()

    def eval_args(self, H, env, args):
        return [self.no_exit(H, env, a) for a in args]

    # ---- the evaluator
    def eval(self, H, env, e):
        k = e[0]
        if k == 'int':
            return ('int', e[1], e[2])
        if k == 'bool':
            return ('bool', e[1])
        if k == 'unit':
            return ('unit',)
        if k == 'copy':
            s = env.get(e[1])
            if s is None or s == 'moved':
                raise Stuck()
            w = self.read(s[1], e[2])
            if w is None or not val_is_copy(w):
                raise Stuck()
            return w
        if k == 'move':
            return self.take_slot(env, e[1])
        if k == 'un':
            return self.eval_un(e[1], self.eval(H, env, e[2]))
        if k == 'bin':
            if 'right_operand_first' in self.bugs:
                w = self.no_exit(H, env, e[3])
                v = self.no_exit(H, env, e[2])
            else:
                v = self.no_exit(H, env, e[2])
                w = self.no_exit(H, env, e[3])
            return self.eval_bin(e[1], v, w)
        if k == 'mk':
            _, sid, order, args = e
            if 'fields_decl_order' in self.bugs:
                vals = [None] * len(args)
                for i in sorted(range(len(args)), key=lambda j: order[j]):
                    vals[i] = self.no_exit(H, env, args[i])
            else:
                vals = self.eval_args(H, env, args)
            if len(order) != len(vals):
                raise Stuck()
            fs = [None] * len(vals)
            for pos, idx in enumerate(order):
                if idx >= len(fs):
                    raise Stuck()
                fs[idx] = vals[pos]
            if any(f is None for f in fs):
                raise Stuck()
            return ('struct', sid, tuple(fs))
        if k == 'mkenum':
            return ('enum', e[1], e[2], tuple(self.eval_args(H, env, e[3])))
        if k == 'box':
            return ('box', self.eval(H, env, e[1]))
        if k == 'unbox':
            v = self.eval(H, env, e[1])
            if v[0] != 'box':
                raise Stuck()
            return v[1]
        if k == 'call':
            args = e[2]
            if 'args_right_to_left' in self.bugs:
                vs = [self.no_exit(H, env, a) for a in reversed(args)]
                vs.reverse()
            else:
                vs = self.eval_args(H, env, args)
            return self.call(H, e[1], vs)
        if k == 'ite':
            c, t, f = e[1], e[2], e[3]
            if f == ('bool', False) and 'and_no_short_circuit' in self.bugs:
                cv = self.eval(H, env, c)
                tv = self.eval(H, env, t)
                if cv[0] != 'bool':
                    raise Stuck()
                return tv if cv[1] else ('bool', False)
            if t == ('bool', True) and 'or_no_short_circuit' in self.bugs:
                cv = self.eval(H, env, c)
                fv = self.eval(H, env, f)
                if cv[0] != 'bool':
                    raise Stuck()
                return ('bool', True) if cv[1] else fv
            cv = self.eval(H, env, c)
            if cv == ('bool', True):
                return self.eval(H, env, t)
            if cv == ('bool', False):
                return self.eval(H, env, f)
            raise Stuck()
        if k == 'let':
            if 'vars_decl_order' in self.bugs:
                return self.eval_spine(H, env, e)
            _, x, _, init, body = e
            v = self.eval(H, env, init)
            self.declare(env, x, v)
            if 'lower_forgets_scope_drop' in self.bugs:
                return self.ensure(H, lambda: self.eval(H, env, body), lambda: self.end_clean(env, x))
            if 'exit_skips_scope_end' in self.bugs:
                r = self.eval(H, env, body)
                self.end_scope(H, env, x)
                return r
            return self.ensure_exit(H, lambda: self.eval(H, env, body), lambda kind: self.end_var(H, env, x, kind))
        if k == 'seq':
            v = self.eval(H, env, e[1])
            if 'flatten_forgets_discard' in self.bugs and needs_drop(v):
                raise Stuck()
            if 'stmt_value_not_dropped' not in self.bugs:
                self.drop(H, v)
            return self.eval(H, env, e[2])
        if k == 'assign':
            _, slot, path, rhs = e
            if 'assign_drop_first' in self.bugs:
                s = env.get(slot)
                if s is not None and s != 'moved':
                    w = self.read(s[1], path)
                    if w is None:
                        raise Stuck()
                    self.drop(H, w)
                v = self.eval(H, env, rhs)
                s = env.get(slot)
                if s == 'moved' and path == ():
                    env[slot] = ('live', v)
                elif s is None or s == 'moved':
                    raise Stuck()
                else:
                    new = self.write(s[1], path, v)
                    if new is None:
                        raise Stuck()
                    env[slot] = ('live', new)
                return ('unit',)
            v = self.eval(H, env, rhs)
            self.assign_to(H, env, slot, path, v)
            return ('unit',)
        if k == 'print':
            v = self.eval(H, env, e[1])
            if v[0] == 'int':
                self.trace.append(str(v[2]))
            elif v[0] == 'bool':
                self.trace.append('true' if v[1] else 'false')
            else:
                raise Stuck()
            return ('unit',)
        if k == 'match':
            _, slot, path, arms = e
            s = env.get(slot)
            if s is None or s == 'moved':
                raise Stuck()
            v = self.read(s[1], path)
            if v is None or v[0] != 'enum':
                raise Stuck()
            return self.eval_arms(H, env, slot, path, v[2], v[3], arms)
        if k == 'loop':
            body = e[2]
            for _ in range(H):          # M.rounds with H.rounds = H
                try:
                    v = self.eval(H, env, body)
                    if v != ('unit',):
                        raise Stuck()
                except Exit as ex:
                    if ex.kind == 'cont':
                        continue
                    if ex.kind == 'brk':
                        return ('unit',)
                    raise
            raise Timeout()
        if k == 'brk':
            raise Exit('brk')
        if k == 'cont':
            raise Exit('brk' if 'continue_is_break' in self.bugs else 'cont')
        if k == 'ret':
            v = self.eval(H, env, e[1])
            raise Exit('ret', v)
        if k == 'coerce':
            self.eval(H, env, e[2])
            raise Stuck()
        raise ValueError(k)

    def eval_arms(self, H, env, slot, path, kk, fs, a):
        while True:
            if a[0] == 'nil':
                raise Stuck()
            if a[0] == 'wild':
                return self.eval(H, env, a[1])
            _, k2, mv, bs, body, rest = a
            if k2 == kk:
                self.open_arm(env, slot, path, fs, mv, bs)

                def close(kind):
                    for _, x in (bs if 'arm_vars_first_to_last' in self.bugs else reversed(bs)):
                        self.end_var(H, env, x, kind)
                if 'flatten_arm_value_lost' in self.bugs:
                    def lost():
                        self.eval(H, env, body)
                        raise Stuck()
                    return self.ensure_exit(H, lost, close)
                return self.ensure_exit(H, lambda: self.eval(H, env, body), close)
            a = rest

    def open_arm(self, env, slot, path, fs, mv, bs):
        if mv:
            bound = [i for i, _ in bs]
            takes = all(i in bound or not needs_drop(fs[i]) for i in range(len(fs)))
            if not (path == () and takes and nodup(bound)):
                raise Stuck()
            self.take_slot(env, slot)
        for i, x in bs:
            if i >= len(fs):
                raise Stuck()
            v = fs[i]
            if not (mv or val_is_copy(v)):
                raise Stuck()
            self.declare(env, x, v)

    def eval_spine(self, H, env, e):
        """Seeded bug: the variables of a chain of `let`s (one block) are
        dropped first to last when the chain ends."""
        declared = []

        def run():
            nonlocal e
            while True:
                if e[0] == 'let':
                    _, x, _, init, body = e
                    v = self.eval(H, env, init)
                    self.declare(env, x, v)
                    declared.append(x)
                    e = body
                elif e[0] == 'seq':
                    v = self.eval(H, env, e[1])
                    if 'flatten_forgets_discard' in self.bugs and needs_drop(v):
                        raise Stuck()
                    if 'stmt_value_not_dropped' not in self.bugs:
                        self.drop(H, v)
                    e = e[2]
                else:
                    return self.eval(H, env, e)

        def cleanup():
            for x in declared:
                self.end_scope(H, env, x)
        return self.ensure(H, run, cleanup)


def run(P, fuel, bugs=()):
    """Returns (status, lines): status in done, panic, timeout, stuck."""
    m = Machine(P, bugs)
    try:
        m.call(fuel, P.main, [])
        return 'done', m.trace
    except Panic:
        return 'panic', m.trace
    except Timeout:
        return 'timeout', m.trace
    except (Stuck, Exit):
        return 'stuck', m.trace


def compile_source(src):
    """Parse, elaborate and check. Raises Reject (with a phase) or returns P."""
    try:
        items = rsast.parse_program(src)
    except rsast.ParseError as ex:
        raise Reject('parse', str(ex))
    except RecursionError:
        raise Reject('parse', 'too deep')
    P = elaborate(items)
    check(P)
    return P
