"""A Python transcription of the milestone-1 spec, used as a stand-in compiler.

  elaborate  RustSpec/Spec/Elab.lean     (Surface -> Core, left-to-right types)
  check      RustSpec/Spec/Typing.lean   (HasTy: types and use after move)
  run        RustSpec/Spec/Core.lean     (Core.eval, handlers by fuel)
             RustSpec/Spec/Basic.lean    (evalInt, checked, buildStruct, dropGlue)

It is only a stand-in: the real reference is the Lean spec. `leancheck.py`
prints the Core programs made here as Lean terms and runs `Core.run` on them,
so the two can be compared.

Core terms (tuples):
  ('int', t, i) ('bool', b) ('unit',) ('copy', slot, path) ('move', x)
  ('un', op, e) ('bin', op, a, b) ('mk', sid, order, [args]) ('box', e)
  ('call', f, [args]) ('ite', c, t, e) ('let', x, ty, init, body) ('seq', a, b)
  ('assign', slot, path, e) ('print', e)
paths: tuples of ('f', i) / ('d',)
types: ('int', t) ('bool',) ('unit',) ('struct', sid) ('box', T)

Seeded bugs: `bugs` is a set of names (see BUGS); each mirrors one patch in
difftest/seeded/.
"""
import rsast
from rsast import RANGE, SIGNED

ARITH = ('+', '-', '*', '/', '%')
OPNAME = {'+': 'add', '-': 'sub', '*': 'mul', '/': 'div', '%': 'rem', '==': 'eq',
          '!=': 'ne', '<': 'lt', '<=': 'le', '>': 'gt', '>=': 'ge'}


class Reject(Exception):
    def __init__(self, phase, msg):
        Exception.__init__(self, '%s: %s' % (phase, msg))
        self.phase = phase


def rej(msg):
    raise Reject('elaborate', msg)


def is_copy(t):
    return t[0] in ('int', 'bool', 'unit')


def in_range(t, i):
    lo, hi = RANGE[t]
    return lo <= i <= hi


RESERVED = ["Box", "Drop", "bool", "u8", "i32", "i64", "u64", "i8", "i16", "u16", "u32",
            "i128", "u128", "isize", "usize", "f32", "f64", "str", "char", "String", "Self", "self"]


# ----------------------------------------------------------------------------
# Elaboration (Elab.lean)

class Globals:
    def __init__(self, structs, fns):
        self.structs = structs      # [(name, [(f, Ty)])]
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


def resolve_ty(names, t):
    k = t[0]
    if k == 'int':
        return t
    if k in ('bool', 'unit'):
        return t
    if k == 'named':
        if t[1] in names:
            return ('struct', names.index(t[1]))
        return None
    if k == 'box':
        r = resolve_ty(names, t[1])
        return None if r is None else ('box', r)
    return None


def mentions(t):
    if t[0] == 'struct':
        return t[1]
    if t[0] == 'box':
        return mentions(t[1])
    return None


def acyclic(structs):
    n = len(structs)

    def bottoms(k, s):
        if k == 0:
            return False
        if s >= len(structs):
            return True
        for _, t in structs[s][1]:
            m = mentions(t)
            if m is not None and not bottoms(k - 1, m):
                return False
        return True
    return all(bottoms(n + 1, s) for s in range(n))


def nodup(xs):
    return len(xs) == len(set(xs))


def globals_of(prog):
    sn = [it.a[0] for it in prog if it.k == 'structdef']
    fnn = [it.a[0] for it in prog if it.k == 'fn']
    drops = [it.a[0] for it in prog if it.k == 'drop']
    if not (nodup(sn) and nodup(fnn) and nodup(drops)):
        rej('duplicate item names')
    if any(s in RESERVED for s in sn):
        rej('reserved struct name')
    if any(d not in sn for d in drops):
        rej('Drop impl for an unknown struct')
    structs = []
    for it in prog:
        if it.k == 'structdef':
            name, fields = it.a
            if not nodup([f for f, _ in fields]):
                rej('duplicate field')
            fs = []
            for f, t in fields:
                r = resolve_ty(sn, t)
                if r is None:
                    rej('unknown type in struct %s' % name)
                fs.append((f, r))
            structs.append((name, fs))
    fns = []
    for it in prog:
        if it.k == 'fn':
            name, params, ret, _ = it.a
            if not nodup([x for _, x, _ in params]):
                rej('duplicate parameter')
            ps = []
            for _, _, t in params:
                r = resolve_ty(sn, t)
                if r is None:
                    rej('unknown parameter type')
                ps.append(r)
            r = resolve_ty(sn, ret if ret is not None else rsast.T_UNIT)
            if r is None:
                rej('unknown return type')
            fns.append((name, ps, r))
    if not acyclic(structs):
        rej('recursive struct')
    return Globals(structs, fns)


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


class Elab:
    def __init__(self, G):
        self.G = G
        self.snames = [s for s, _ in G.structs]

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
        rej('field access on a non-struct')

    def place(self, delta, sp):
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

    def expr(self, delta, exp, s):
        k, a = s.k, s.a
        if k == 'int':
            neg, n, suf = a
            if suf is not None:
                t = suf
            elif exp is not None and exp[0] == 'int':
                t = exp[1]
            else:
                t = 'i32'
            val = -n if neg else n
            if not in_range(t, val):
                rej('literal out of range')
            if neg and t not in SIGNED:
                rej('negative unsigned literal')
            return ('int', t, val), ('int', t)
        if k == 'bool':
            return ('bool', a[0]), rsast.T_BOOL
        if k == 'unit':
            return ('unit',), rsast.T_UNIT
        if k == 'place':
            v, slot, path, t = self.place(delta, a[0])
            if is_copy(t):
                return ('copy', slot, path), t
            if path != () or v.name == 'self':
                rej('move out of a field, a box or self')
            return ('move', slot), t
        if k == 'un':
            op, e = a
            if op == 'neg':
                c, t = self.expr(delta, exp, e)
                if t[0] != 'int' or t[1] not in SIGNED:
                    rej('negation of a non-signed value')
                return ('un', 'neg', c), t
            c, t = self.expr(delta, rsast.T_BOOL, e)
            if t != rsast.T_BOOL:
                rej('! on a non-bool')
            return ('un', 'not', c), t
        if k == 'bin':
            op, x, y = a
            if op in ARITH:
                ca, ta = self.expr(delta, exp, x)
                if ta[0] != 'int':
                    rej('arithmetic on a non-integer')
                cb, tb = self.expr(delta, ta, y)
                if tb != ta:
                    rej('operand types differ')
                return ('bin', OPNAME[op], ca, cb), ta
            if op in ('&&', '||'):
                ca, ta = self.expr(delta, rsast.T_BOOL, x)
                cb, tb = self.expr(delta, rsast.T_BOOL, y)
                if ta != rsast.T_BOOL or tb != rsast.T_BOOL:
                    rej('&&/|| on a non-bool')
                if op == '&&':
                    return ('ite', ca, cb, ('bool', False)), rsast.T_BOOL
                return ('ite', ca, ('bool', True), cb), rsast.T_BOOL
            ca, ta = self.expr(delta, None, x)
            if ta[0] == 'int':
                cb, tb = self.expr(delta, ta, y)
                if tb != ta:
                    rej('comparison of different types')
                return ('bin', OPNAME[op], ca, cb), rsast.T_BOOL
            if ta == rsast.T_BOOL and op in ('==', '!='):
                cb, tb = self.expr(delta, rsast.T_BOOL, y)
                if tb != rsast.T_BOOL:
                    rej('comparison of different types')
                return ('bin', OPNAME[op], ca, cb), rsast.T_BOOL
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
                c, t = self.expr(delta, ft, e)
                if t != ft:
                    rej('field type mismatch')
                order.append(idx)
                args.append(c)
            if not nodup(order) or len(order) != len(dfields):
                rej('missing or repeated field')
            return ('mk', sid, tuple(order), args), ('struct', sid)
        if k == 'box':
            inner_exp = exp[1] if exp is not None and exp[0] == 'box' else None
            c, t = self.expr(delta, inner_exp, a[0])
            return ('box', c), ('box', t)
        if k == 'call':
            f, args = a
            if find(delta, f) is not None:
                rej('call of a local variable')
            i = self.G.fn_idx(f)
            if i is None:
                rej('unknown function %s' % f)
            _, ps, ret = self.G.fns[i]
            if len(ps) != len(args):
                rej('wrong number of arguments')
            cargs = []
            for pt, e in zip(ps, args):
                c, t = self.expr(delta, pt, e)
                if t != pt:
                    rej('argument type mismatch')
                cargs.append(c)
            return ('call', i, cargs), ret
        if k == 'if':
            c, tb, eb = a
            cc, ct = self.expr(delta, rsast.T_BOOL, c)
            if ct != rsast.T_BOOL:
                rej('non-bool condition')
            if eb is None:
                cthen, tt = self.block(delta, rsast.T_UNIT, tb)
                if tt != rsast.T_UNIT:
                    rej('if without else must be ()')
                return ('ite', cc, cthen, ('unit',)), rsast.T_UNIT
            cthen, tt = self.block(delta, exp, tb)
            celse, te = self.block(delta, exp if exp is not None else tt, eb)
            if te != tt:
                rej('if branches differ')
            return ('ite', cc, cthen, celse), tt
        if k == 'block':
            return self.block(delta, exp, a[0])
        if k == 'assign':
            sp, e = a
            v, slot, path, t = self.place(delta, sp)
            if not v.mut:
                rej('assignment to an immutable variable')
            if v.name == 'self' and path == ():
                rej('assignment to self')
            c, te = self.expr(delta, t, e)
            if te != t:
                rej('assignment type mismatch')
            return ('assign', slot, path, c), rsast.T_UNIT
        if k == 'print':
            c, t = self.expr(delta, None, a[0])
            if t[0] not in ('int', 'bool'):
                rej('println of a non-printable value')
            return ('print', c), rsast.T_UNIT
        raise ValueError(k)

    def block(self, delta, exp, b):
        return self.stmts(delta, exp, b.stmts, 0, b.tail)

    def stmts(self, delta, exp, stmts, i, tail):
        if i == len(stmts):
            if tail is None:
                return ('unit',), rsast.T_UNIT
            return self.expr(delta, exp, tail)
        st = stmts[i]
        if st.k == 'let':
            m, x, ann, e = st.a
            if x == 'self':
                rej('let self')
            if ann is None:
                c, t = self.expr(delta, None, e)
            else:
                t = resolve_ty(self.snames, ann)
                if t is None:
                    rej('unknown type')
                c, te = self.expr(delta, t, e)
                if te != t:
                    rej('let type mismatch')
            cr, tr = self.stmts(push(delta, x, t, m), exp, stmts, i + 1, tail)
            return ('let', len(delta), t, c, cr), tr
        e, semi = st.a
        if semi:
            c, _ = self.expr(delta, None, e)
        else:
            c, t = self.expr(delta, rsast.T_UNIT, e)
            if t != rsast.T_UNIT:
                rej('statement without `;` must be ()')
        cr, tr = self.stmts(delta, exp, stmts, i + 1, tail)
        return ('seq', c, cr), tr


class Program:
    def __init__(self, structs, fns, main):
        self.structs = structs   # [([Ty], drop_body|None)]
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
            c, t = E.block([Local('self', 0, ('struct', sid), True)], rsast.T_UNIT, drops[name])
            if t != rsast.T_UNIT:
                rej('Drop body must be ()')
            body = c
        structs.append(([t for _, t in fields], body))
    fns = []
    for it, (name, ps, ret) in zip([i for i in prog if i.k == 'fn'], G.fns):
        params = it.a[1]
        if any(x == 'self' for _, x, _ in params):
            rej('parameter named self')
        delta = []
        for (m, x, _), t in zip(params, ps):
            delta = push(delta, x, t, m)
        c, t = E.block(delta, ret, it.a[3])
        if t != ret:
            rej('function %s returns the wrong type' % name)
        fns.append((ps, ret, c))
    main = G.fn_idx('main')
    if main is None:
        rej('no main')
    if G.fns[main][1] != [] or G.fns[main][2] != rsast.T_UNIT:
        rej('main must take nothing and return ()')
    return Program(structs, fns, main)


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
        return A if op in ('add', 'sub', 'mul', 'div', 'rem') else rsast.T_BOOL
    if A == rsast.T_BOOL and op in ('eq', 'ne'):
        return rsast.T_BOOL
    cfail('operator type')


def has_ty(P, G, I, e):
    """Returns (type, inits after). G: dict slot->Ty, I: frozenset of slots."""
    k = e[0]
    if k == 'int':
        if not in_range(e[1], e[2]):
            cfail('literal range')
        return ('int', e[1]), I
    if k == 'bool':
        return rsast.T_BOOL, I
    if k == 'unit':
        return rsast.T_UNIT, I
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
        t, I1 = has_ty(P, G, I, e[2])
        if e[1] == 'neg':
            if t[0] != 'int' or t[1] not in SIGNED:
                cfail('neg')
        elif t != rsast.T_BOOL:
            cfail('not')
        return t, I1
    if k == 'bin':
        ta, I1 = has_ty(P, G, I, e[2])
        tb, I2 = has_ty(P, G, I1, e[3])
        if ta != tb:
            cfail('operand types')
        return bin_ty(e[1], ta), I2
    if k == 'mk':
        _, sid, order, args = e
        if sid >= len(P.structs):
            cfail('struct')
        fs = P.structs[sid][0]
        if not nodup(order) or len(order) != len(fs) or len(args) != len(order):
            cfail('struct fields')
        for i, a in zip(order, args):
            if i >= len(fs):
                cfail('struct field index')
            t, I = has_ty(P, G, I, a)
            if t != fs[i]:
                cfail('field type')
        return ('struct', sid), I
    if k == 'box':
        t, I1 = has_ty(P, G, I, e[1])
        return ('box', t), I1
    if k == 'call':
        _, f, args = e
        if f >= len(P.fns):
            cfail('fn')
        ps, ret, _ = P.fns[f]
        if len(ps) != len(args):
            cfail('arity')
        for pt, a in zip(ps, args):
            t, I = has_ty(P, G, I, a)
            if t != pt:
                cfail('arg type')
        return ret, I
    if k == 'ite':
        tc, I0 = has_ty(P, G, I, e[1])
        if tc != rsast.T_BOOL:
            cfail('cond')
        t1, I1 = has_ty(P, G, I0, e[2])
        t2, I2 = has_ty(P, G, I0, e[3])
        if t1 != t2:
            cfail('branches')
        return t1, I1 & I2
    if k == 'let':
        _, x, T, init, body = e
        if x in G:
            cfail('slot reused')
        t, I1 = has_ty(P, G, I, init)
        if t != T:
            cfail('let type')
        G2 = dict(G)
        G2[x] = T
        r, I2 = has_ty(P, G2, I1 | {x}, body)
        return r, I2 - {x}
    if k == 'seq':
        _, I1 = has_ty(P, G, I, e[1])
        return has_ty(P, G, I1, e[2])
    if k == 'assign':
        _, x, path, rhs = e
        if x not in G:
            cfail('assign to unknown')
        T = path_ty(P, G[x], path)
        t, I1 = has_ty(P, G, I, rhs)
        if t != T:
            cfail('assign type')
        if path == ():
            return rsast.T_UNIT, I1 | {x}
        if x not in I1:
            cfail('assignment to a field of a moved variable')
        return rsast.T_UNIT, I1
    if k == 'print':
        t, I1 = has_ty(P, G, I, e[1])
        if t[0] not in ('int', 'bool'):
            cfail('print')
        return rsast.T_UNIT, I1
    raise ValueError(k)


def keeps_self(e):
    k = e[0]
    if k in ('int', 'bool', 'unit', 'copy'):
        return True
    if k == 'move':
        return e[1] != 0
    if k in ('un',):
        return keeps_self(e[2])
    if k in ('box', 'print'):
        return keeps_self(e[1])
    if k == 'bin':
        return keeps_self(e[2]) and keeps_self(e[3])
    if k == 'seq':
        return keeps_self(e[1]) and keeps_self(e[2])
    if k == 'let':
        return keeps_self(e[3]) and keeps_self(e[4])
    if k in ('mk',):
        return all(keeps_self(a) for a in e[3])
    if k == 'call':
        return all(keeps_self(a) for a in e[2])
    if k == 'ite':
        return keeps_self(e[1]) and keeps_self(e[2]) and keeps_self(e[3])
    if k == 'assign':
        return (e[1] != 0 or e[2] != ()) and keeps_self(e[3])
    raise ValueError(k)


def check(P):
    for ps, ret, body in P.fns:
        G = {i: t for i, t in enumerate(ps)}
        t, _ = has_ty(P, G, frozenset(range(len(ps))), body)
        if t != ret:
            cfail('return type')
    for sid, (_, body) in enumerate(P.structs):
        if body is not None:
            t, _ = has_ty(P, {0: ('struct', sid)}, frozenset([0]), body)
            if t != rsast.T_UNIT:
                cfail('drop body type')
            if not keeps_self(body):
                cfail('drop body moves self')
    if P.main >= len(P.fns) or P.fns[P.main][0] != [] or P.fns[P.main][1] != rsast.T_UNIT:
        cfail('main')


# ----------------------------------------------------------------------------
# Running (Core.lean, Basic.lean)

class Panic(Exception):
    pass


class Timeout(Exception):
    pass


class Stuck(Exception):
    pass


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
}


def bug_levels(name):
    return {'Core': ('core',), 'Basic': ('core', 'drops', 'flat'),
            'Lower': ('drops', 'flat'), 'Flat': ('flat',)}[BUGS[name]]


def needs_drop(v):
    return v[0] in ('struct', 'box')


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
        if n == 0:
            raise Timeout()
        if f >= len(self.P.fns):
            raise Stuck()
        ps, _, body = self.P.fns[f]
        if len(vs) != len(ps):
            raise Stuck()
        env = {i: ('live', v) for i, v in enumerate(vs)}
        r = self.eval(n - 1, env, body)
        order = range(len(ps)) if 'params_first_to_last' in self.bugs else reversed(range(len(ps)))
        for x in order:
            if x == 0 and 'lower_forgets_param_drop' in self.bugs:
                self.end_clean(env, x)
            else:
                self.end_scope(n - 1, env, x)
        return r

    def end_clean(self, env, x):
        """Drops.endClean: the scope ends with nothing left to drop."""
        s = env.get(x)
        if s is None or (s != 'moved' and needs_drop(s[1])):
            raise Stuck()
        del env[x]

    def drop(self, n, v):
        if n == 0:
            if v[0] == 'hole':
                raise Stuck()
            if v[0] in ('int', 'bool', 'unit'):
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
        env = {0: ('live', self_v)}
        r = self.eval(H, env, body)
        self.drop(H, r)
        s = env.get(0)
        if s is None or s[0] != 'live':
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
            if w is None or w[0] not in ('int', 'bool', 'unit'):
                raise Stuck()
            return w
        if k == 'move':
            s = env.get(e[1])
            if s is None or s == 'moved':
                raise Stuck()
            env[e[1]] = 'moved'
            return s[1]
        if k == 'un':
            return self.eval_un(e[1], self.eval(H, env, e[2]))
        if k == 'bin':
            if 'right_operand_first' in self.bugs:
                w = self.eval(H, env, e[3])
                v = self.eval(H, env, e[2])
            else:
                v = self.eval(H, env, e[2])
                w = self.eval(H, env, e[3])
            return self.eval_bin(e[1], v, w)
        if k == 'mk':
            _, sid, order, args = e
            if 'fields_decl_order' in self.bugs:
                vals = [None] * len(args)
                for i in sorted(range(len(args)), key=lambda j: order[j]):
                    vals[i] = self.eval(H, env, args[i])
            else:
                vals = [self.eval(H, env, a) for a in args]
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
        if k == 'box':
            return ('box', self.eval(H, env, e[1]))
        if k == 'call':
            args = e[2]
            if 'args_right_to_left' in self.bugs:
                vs = [self.eval(H, env, a) for a in reversed(args)]
                vs.reverse()
            else:
                vs = [self.eval(H, env, a) for a in args]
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
            if x in env:
                raise Stuck()
            env[x] = ('live', v)
            r = self.eval(H, env, body)
            if 'lower_forgets_scope_drop' in self.bugs:
                self.end_clean(env, x)
            else:
                self.end_scope(H, env, x)
            return r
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
        raise ValueError(k)

    def eval_spine(self, H, env, e):
        """Seeded bug: the variables of a chain of `let`s (one block) are
        dropped first to last when the chain ends."""
        declared = []
        while True:
            if e[0] == 'let':
                _, x, _, init, body = e
                v = self.eval(H, env, init)
                if x in env:
                    raise Stuck()
                env[x] = ('live', v)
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
                r = self.eval(H, env, e)
                break
        for x in declared:
            self.end_scope(H, env, x)
        return r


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
    except Stuck:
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
