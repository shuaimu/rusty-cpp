#!/usr/bin/env python3
"""Seeded random generator of valid programs of the milestone-1 subset.

  python3 gen.py SEED            print one program
  python3 gen.py SEED --stats    also print what it contains

Programs follow the elaboration rules of RustSpec/Spec/Elab.lean, so that both
rustc and our compiler accept them: types flow left to right only (an
unsuffixed literal takes the expected type of its position, `i32` otherwise),
every variable's type, mutability and move state is tracked, a variable is
usable after an `if` only if it is usable after both branches, and nothing is
moved out of a field, a box or `self`.

Biased toward what decides drop order: structs whose Drop impl prints (and
sometimes changes) a field, nested structs and boxes, moves in one branch,
reassignment after a move and of live values, assignment to fields and
through `*b`, shadowing, blocks whose value moves a local out, calls with
several droppable arguments, side effects inside operands, overflow and
division by zero, bounded recursion, struct literals with fields out of order.
"""
import random
import sys

import rsast
from rsast import N, Block, RANGE, SIGNED, T_BOOL, T_UNIT

MARK_BASE = 900000          # Drop impls print -(MARK_BASE + struct index) first
MAXN = 4                    # largest recursion counter passed from outside
COST_FN = 40                # rough limit on calls made by one function
COST_MAIN = 120

VAR_NAMES = ['a', 'b', 'c', 'd', 'e', 'g', 'h', 'k', 'm', 'p', 'q', 'r', 's', 't', 'u',
             'v', 'w', 'x', 'y', 'z', 'acc', 'tmp', 'val', 'obj', 'item', 'cur', 'old']
FIELD_NAMES = ['a', 'b', 'c', 'id', 'val', 'tag', 'inner', 'left', 'right', 'data', 'k',
               'm', 'w', 'flag', 'next', 'cnt', 'hd']
STRUCT_NAMES = ['A', 'B', 'Pt', 'Node', 'Pair', 'Cell', 'Wrap', 'Item', 'Bag', 'Res', 'Tok']
FN_PREFIX = ['f', 'g', 'make', 'mix', 'step', 'build', 'take', 'sum', 'pick', 'run', 'eat']


def is_copy(t):
    return t[0] in ('int', 'bool', 'unit')


def I(t):
    return ('int', t)


class Var:
    __slots__ = ('name', 'ty', 'mut', 'init', 'is_self', 'counter', 'locked')

    def __init__(self, name, ty, mut, init=True, is_self=False, counter=False):
        self.name, self.ty, self.mut, self.init = name, ty, mut, init
        self.is_self, self.counter, self.locked = is_self, counter, False


class Fn:
    def __init__(self, idx, name, params, ret, rec):
        self.idx, self.name, self.params, self.ret, self.rec = idx, name, params, ret, rec
        self.cost = 1


class Struct:
    def __init__(self, idx, name, fields, has_drop):
        self.idx, self.name, self.fields, self.has_drop = idx, name, fields, has_drop


class Hole:
    """A place between two statements, with the variables visible there."""
    __slots__ = ('block', 'pos', 'vars', 'fn', 'in_drop', 'depth')

    def __init__(self, block, pos, vars_, fn, in_drop, depth):
        self.block, self.pos, self.vars, self.fn = block, pos, vars_, fn
        self.in_drop, self.depth = in_drop, depth


class Gen:
    def __init__(self, seed, size=1.0):
        self.rng = random.Random(seed)
        self.seed = seed
        self.size = size
        self.structs = []
        self.fns = []
        self.env = []
        self.cur_fn = None
        self.in_drop = None         # struct index while generating its Drop impl
        self.rec_budget = 0
        self.body_cost = 0
        self.cost_limit = COST_FN
        self.tag = 0
        self.holes = []
        self.stats = {'cond_move': 0, 'shadow': 0, 'reassign_moved': 0, 'reassign_live': 0,
                      'field_assign': 0, 'deref_assign': 0, 'drop_change': 0, 'recursion': 0,
                      'moved_out_of_block': 0, 'fields_out_of_order': 0, 'droppable_args': 0,
                      'div': 0}
        self.used_names = set()

    # ------------------------------------------------------------- utilities
    def chance(self, p):
        return self.rng.random() < p

    def pick(self, xs):
        return xs[self.rng.randrange(len(xs))]

    def wpick(self, options):
        """options: list of (weight, value); weight 0 entries are skipped."""
        total = sum(w for w, _ in options if w > 0)
        r = self.rng.random() * total
        for w, v in options:
            if w <= 0:
                continue
            r -= w
            if r < 0:
                return v
        return [v for w, v in options if w > 0][-1]

    def fresh_tag(self):
        self.tag += 1
        return self.tag

    def struct_of(self, t):
        return self.structs[[s.name for s in self.structs].index(t[1])]

    def visible(self):
        seen, out = set(), []
        for v in reversed(self.env):
            if v.name not in seen:
                seen.add(v.name)
                out.append(v)
        return out

    def snapshot(self):
        return [v.init for v in self.env]

    def restore(self, snap):
        for v, s in zip(self.env, snap):
            v.init = s

    def merge(self, before, s1, s2):
        """After an `if`: usable only if usable after both branches."""
        moved = False
        for v, b, x, y in zip(self.env, before, s1, s2):
            v.init = x and y
            if x != y and not is_copy(v.ty):
                moved = True
        if moved:
            self.stats['cond_move'] += 1

    def can_construct(self, name):
        if self.in_drop is None:
            return True
        return [s.name for s in self.structs].index(name) < self.in_drop

    def ty_ok(self, t):
        """Can a value of type t be built here at all?"""
        if t[0] == 'named':
            return self.can_construct(t[1])
        if t[0] == 'box':
            return self.ty_ok(t[1])
        return True

    # ------------------------------------------------------------- types
    def int_ty(self):
        return self.wpick([(5, 'i32'), (2, 'u8'), (2, 'i64'), (2, 'u64')])

    def rand_ty(self, droppable_bias=0.5):
        opts = [(3, 'int'), (1, 'bool'), (0.2, 'unit')]
        avail = [s for s in self.structs if self.can_construct(s.name)]
        if avail:
            w = 8 * droppable_bias
            opts += [(w * 0.75, 'struct'), (w * 0.25, 'box')]
        k = self.wpick(opts)
        if k == 'int':
            return I(self.int_ty())
        if k == 'bool':
            return T_BOOL
        if k == 'unit':
            return T_UNIT
        s = self.pick(avail)
        if k == 'struct':
            return ('named', s.name)
        inner = self.wpick([(4, ('named', s.name)), (1, I(self.int_ty())),
                            (0.5, ('box', ('named', s.name)))])
        return ('box', inner)

    # ------------------------------------------------------------- literals
    def int_value(self, t):
        lo, hi = RANGE[t]
        signed = t in SIGNED
        r = self.rng.random()
        if r < 0.7:
            v = self.rng.randint(0, 10)
            if signed and self.chance(0.25):
                v = -v
        elif r < 0.94:
            v = self.rng.randint(0, 100)
            if signed and self.chance(0.3):
                v = -v
        elif r < 0.97:
            v = self.pick([hi, hi - 1, lo, lo + 1, 0, 1, hi // 2] + ([-1] if signed else []))
        else:
            v = self.rng.randint(lo, hi)
        return max(lo, min(hi, v))

    def int_lit(self, t, known, value=None):
        v = self.int_value(t) if value is None else value
        if known:
            suf = None if self.chance(0.8) else t
        else:
            suf = None if (t == 'i32' and self.chance(0.8)) else t
        return N('int', v < 0, abs(v), suf)

    # ------------------------------------------------------------- places
    def sub_places(self, place, t, depth, out, through_box=True):
        out.append((place, t))
        if depth == 0:
            return
        if t[0] == 'named':
            for f, ft in self.struct_of(t).fields:
                self.sub_places(N('field', place, f), ft, depth - 1, out)
        elif t[0] == 'box':
            inner = t[1]
            if inner[0] == 'named':
                # field access through the box without writing `*`, or with it
                st = self.struct_of(inner)
                for f, ft in st.fields:
                    base = place if self.chance(0.8) else N('deref', place)
                    self.sub_places(N('field', base, f), ft, depth - 1, out)
            self.sub_places(N('deref', place), inner, depth - 1, out)

    def copy_places(self, t):
        out = []
        for v in self.visible():
            if not v.init:
                continue
            ps = []
            self.sub_places(N('var', v.name), v.ty, 3, ps)
            out += [p for p, pt in ps if pt == t]
        return out

    def movable(self, t=None):
        return [v for v in self.visible()
                if v.init and not is_copy(v.ty) and not v.is_self and not v.locked
                and not v.counter and (t is None or v.ty == t)]

    # ------------------------------------------------------------- calls
    def callable(self, ret=None):
        if self.in_drop is not None or self.cur_fn is None:
            return []
        out = []
        for f in self.fns:
            if ret is not None and f.ret != ret:
                continue
            if f.idx < self.cur_fn.idx and f.name != 'main':
                if self.body_cost + f.cost <= self.cost_limit:
                    out.append(f)
            elif f is self.cur_fn and f.rec and self.rec_budget > 0:
                out.append(f)
        return out

    def call(self, f, d):
        if f is self.cur_fn:
            self.rec_budget -= 1
            args = [N('bin', '-', N('place', N('var', f.params[0][1])), N('int', False, 1, None))]
            rest = f.params[1:]
        else:
            self.body_cost += f.cost
            args = []
            rest = f.params
            if f.rec:
                args.append(N('int', False, self.rng.randint(0, MAXN), None if self.chance(0.7) else 'u8'))
                rest = f.params[1:]
        ndrop = 0
        for _, _, t in rest:
            args.append(self.expr(t, True, d - 1))
            ndrop += not is_copy(t)
        if ndrop >= 2:
            self.stats['droppable_args'] += 1
        return N('call', f.name, args)

    # ------------------------------------------------------------- expressions
    def expr(self, t, known, d):
        e = self.expr1(t, known, d)
        if self.chance(0.04) and e.k not in ('if', 'block'):
            e.paren = True
        return e

    def expr1(self, t, known, d):
        k = t[0]
        deep = d > 0
        if k == 'int':
            places = self.copy_places(t)
            fns = self.callable(t) if deep else []
            opts = [(3, 'lit'), (5 if places else 0, 'place'),
                    (2.5 if deep else 0, 'arith'),
                    (1 if deep and t[1] in SIGNED else 0, 'neg'),
                    (0.015, 'edge'),
                    (3 if fns else 0, 'call'),
                    (1.2 if deep else 0, 'block'), (1 if deep else 0, 'if')]
            c = self.wpick(opts)
            if c == 'lit':
                return self.int_lit(t[1], known)
            if c == 'place':
                return N('place', self.pick(places))
            if c == 'arith':
                uns = t[1] not in SIGNED
                op = self.wpick([(4, '+'), (1.2 if uns else 3, '-'), (1.5, '*'), (1.2, '/'), (1.2, '%')])
                a = self.expr(t, known, d - 1)
                if op in ('-', '*') and self.chance(0.7):
                    b = self.int_lit(t[1], True, self.rng.randint(0, 3))
                elif op in ('/', '%'):
                    self.stats['div'] += 1
                    if self.chance(0.75):
                        v = self.int_value(t[1])
                        if v == 0:
                            v = self.rng.randint(1, 9)
                        b = self.int_lit(t[1], True, v)
                    else:
                        b = self.expr(t, True, d - 1)
                else:
                    b = self.expr(t, True, d - 1)
                return N('bin', op, a, b)
            if c == 'neg':
                return N('un', 'neg', self.expr(t, known, d - 1))
            if c == 'edge':
                return self.edge(t[1])
            if c == 'call':
                return self.call(self.pick(fns), d)
            if c == 'block':
                return N('block', self.block(t, known, d - 1, self.rng.randint(0, 2)))
            return self.if_expr(t, known, d)
        if k == 'bool':
            places = self.copy_places(t)
            fns = self.callable(t) if deep else []
            c = self.wpick([(2, 'lit'), (3 if places else 0, 'place'), (5 if deep else 0, 'cmp'),
                            (1 if deep else 0, 'beq'), (1 if deep else 0, 'not'),
                            (2 if deep else 0, 'andor'), (2 if fns else 0, 'call'),
                            (0.5 if deep else 0, 'block'), (0.5 if deep else 0, 'if')])
            if c == 'lit':
                return N('bool', self.chance(0.5))
            if c == 'place':
                return N('place', self.pick(places))
            if c == 'cmp':
                it = I(self.int_ty())
                op = self.pick(rsast.CMP_OPS)
                a = self.expr(it, False, d - 1)
                b = self.expr(it, True, d - 1)
                return N('bin', op, a, b)
            if c == 'beq':
                a = self.expr(T_BOOL, False, d - 1)
                b = self.expr(T_BOOL, True, d - 1)
                return N('bin', self.pick(['==', '!=']), a, b)
            if c == 'not':
                return N('un', 'not', self.expr(T_BOOL, True, d - 1))
            if c == 'andor':
                a = self.expr(T_BOOL, True, d - 1)
                before = self.snapshot()
                b = self.expr(T_BOOL, True, d - 1)
                self.merge(before, before, self.snapshot())
                return N('bin', self.pick(['&&', '||']), a, b)
            if c == 'call':
                return self.call(self.pick(fns), d)
            if c == 'block':
                return N('block', self.block(t, known, d - 1, self.rng.randint(0, 2)))
            return self.if_expr(t, known, d)
        if k == 'unit':
            fns = self.callable(t) if deep else []
            c = self.wpick([(2, 'lit'), (2 if fns else 0, 'call'), (1 if deep else 0, 'block'),
                            (1 if deep else 0, 'print'), (0.5 if deep else 0, 'if'),
                            (0.5 if deep else 0, 'ifonly')])
            if c == 'lit':
                return N('unit')
            if c == 'call':
                return self.call(self.pick(fns), d)
            if c == 'block':
                return N('block', self.block(t, known, d - 1, self.rng.randint(0, 2), tail=self.chance(0.3)))
            if c == 'print':
                return N('print', self.expr(I(self.int_ty()) if self.chance(0.8) else T_BOOL, False, d - 1))
            if c == 'if':
                return self.if_expr(t, known, d)
            return self.if_only(d)
        # droppable types
        movable = self.movable(t)
        fns = self.callable(t) if deep else []
        if k == 'named':
            ok = self.can_construct(t[1])
            c = self.wpick([(3 if ok else 0, 'lit'), (4 if movable else 0, 'move'),
                            (3 if fns else 0, 'call'),
                            (1.5 if deep else 0, 'block'), (1 if deep else 0, 'if')])
            if c == 'lit':
                return self.struct_lit(t, d)
        else:
            c = self.wpick([(3 if self.ty_ok(t[1]) else 0, 'lit'), (4 if movable else 0, 'move'),
                            (2 if fns else 0, 'call'),
                            (1 if deep else 0, 'block'), (1 if deep else 0, 'if')])
            if c == 'lit':
                return N('box', self.expr(t[1], known, d - 1))
        if c == 'move':
            v = self.pick(movable)
            v.init = False
            return N('place', N('var', v.name))
        if c == 'call':
            return self.call(self.pick(fns), d)
        if c == 'block':
            return self.move_block(t, known, d)
        return self.if_expr(t, known, d)

    def edge(self, t):
        """Arithmetic at the edges of the range: some of it panics."""
        lo, hi = RANGE[t]
        self.stats['edge'] = self.stats.get('edge', 0) + 1
        lit = lambda v: self.int_lit(t, True, v)  # noqa: E731
        opts = [('+', hi, 0), ('+', hi, 1), ('-', lo, 0), ('-', lo, 1), ('*', hi, 1), ('*', hi, 2),
                ('/', hi, 1), ('%', hi, hi), ('/', 0, 1)]
        if t in SIGNED:
            opts += [('/', lo, -1), ('%', lo, -1), ('/', lo, 1), ('%', lo, 1), ('%', lo, 2),
                     ('/', hi, -1), ('%', -7, 3), ('%', 7, -3), ('/', -7, 2), ('neg', lo, 0), ('neg', hi, 0)]
        op, a, b = self.pick(opts)
        if op == 'neg':
            # `-(x)` of a variable, not a literal: a literal would be folded
            return N('un', 'neg', N('block', Block([N('let', False, 'e_0', ('int', t), lit(a))],
                                                   N('place', N('var', 'e_0')))))
        return N('bin', op, N('block', Block([N('let', False, 'e_0', ('int', t), lit(a))],
                                             N('place', N('var', 'e_0')))), lit(b))

    def struct_lit(self, t, d):
        st = self.struct_of(t)
        fields = list(st.fields)
        idx = list(range(len(fields)))
        if self.chance(0.5) and len(fields) > 1:
            self.rng.shuffle(idx)
            if idx != sorted(idx):
                self.stats['fields_out_of_order'] += 1
        out = []
        first_int = next((f for f, ft in fields if ft[0] == 'int'), None)
        for i in idx:
            f, ft = fields[i]
            if f == first_int and self.chance(0.85):
                tagv = self.fresh_tag()
                tg = ft[1]
                tagv = tagv % (RANGE[tg][1] + 1)
                out.append([f, N('int', False, tagv, None if self.chance(0.8) else tg)])
            else:
                out.append([f, self.expr(ft, True, d - 1)])
        return N('struct', st.name, out)

    def move_block(self, t, known, d):
        """`{ let a = ..; let b = ..; a }`: a block whose value moves a local out."""
        self.env_mark = len(self.env)
        mark = len(self.env)
        stmts = []
        n = self.rng.randint(1, 3)
        for _ in range(n):
            if self.chance(0.6):
                stmts.append(self.let_stmt(d - 1, ty=t))
            else:
                stmts.append(self.stmt(d - 1))
        inner = [v for v in self.env[mark:] if v.init and v.ty == t and v in self.visible()]
        if inner and self.chance(0.85):
            v = self.pick(inner)
            v.init = False
            tail = N('place', N('var', v.name))
            self.stats['moved_out_of_block'] += 1
        else:
            tail = self.expr(t, known, d - 1)
        del self.env[mark:]
        return N('block', Block(stmts, tail))

    def if_expr(self, t, known, d):
        c = self.cond(d)
        before = self.snapshot()
        tb = self.block(t, known, d - 1, self.rng.randint(0, 2))
        s1 = self.snapshot()
        self.restore(before)
        if self.chance(0.2) and d > 1:
            # else if
            eb = Block([], self.if_expr(t, True, d - 1))
        else:
            eb = self.block(t, True, d - 1, self.rng.randint(0, 2))
        s2 = self.snapshot()
        self.merge(before, s1, s2)
        return N('if', c, tb, eb)

    def if_only(self, d):
        c = self.cond(d)
        before = self.snapshot()
        tb = self.block(T_UNIT, True, d - 1, self.rng.randint(1, 3), tail=False)
        self.merge(before, self.snapshot(), before)
        return N('if', c, tb, None)

    def cond(self, d):
        c = self.expr(T_BOOL, True, d - 1)
        if c.k in ('if', 'block'):
            c.paren = True
        return c

    # ------------------------------------------------------------- statements
    def block(self, t, known, d, n, tail=True):
        mark = len(self.env)
        b = Block()
        for _ in range(n):
            self.record_hole(b)
            b.stmts.append(self.stmt(d))
        self.record_hole(b)
        if t != T_UNIT or tail:
            if t == T_UNIT and not tail:
                pass
            else:
                b.tail = self.expr(t, known, d)
        del self.env[mark:]
        return b

    def record_hole(self, b):
        vis = [(v.name, v.ty, v.mut, v.init, v.is_self, v.counter) for v in self.visible()]
        self.holes.append(Hole(b, len(b.stmts), vis, self.cur_fn, self.in_drop, 0))

    def new_name(self, shadow_ok=True):
        vis = [v for v in self.visible() if not v.is_self and not v.counter]
        if shadow_ok and vis and self.chance(0.22):
            self.stats['shadow'] += 1
            return self.pick(vis).name
        taken = {v.name for v in self.env}
        free = [x for x in VAR_NAMES if x not in taken]
        if free and self.chance(0.9):
            return self.pick(free)
        i = 1
        while True:
            x = '%s_%d' % (self.pick(VAR_NAMES), i)
            if x not in taken:
                return x
            i += 1

    def let_stmt(self, d, ty=None):
        t = ty if ty is not None else self.rand_ty(0.6)
        annotate = self.chance(0.45)
        if not annotate and t == T_UNIT:
            annotate = self.chance(0.5)
        movable = self.movable(t)
        if movable and not is_copy(t) and self.chance(0.3):
            v = self.pick(movable)
            v.init = False
            e = N('place', N('var', v.name))
        else:
            e = self.expr(t, annotate, d)
        mut = self.chance(0.65 if not is_copy(t) else 0.4)
        name = self.new_name()
        self.env.append(Var(name, t, mut))
        return N('let', mut, name, t if annotate else None, e)

    def assign_targets(self):
        """(var, place, type) for every place that may be assigned here."""
        out = []
        for v in self.visible():
            if not v.mut or v.counter:
                continue
            if not v.is_self:
                out.append((v, N('var', v.name), v.ty))
            if v.init and not is_copy(v.ty):
                ps = []
                self.sub_places(N('var', v.name), v.ty, 3, ps)
                for p, pt in ps[1:]:
                    if self.ty_ok(pt):
                        out.append((v, p, pt))
        return out

    def assign_stmt(self, d):
        targets = self.assign_targets()
        if not targets:
            return None
        # prefer reassigning a variable that was moved out
        moved = [x for x in targets if x[1].k == 'var' and not x[0].init]
        if moved and self.chance(0.6):
            v, p, t = self.pick(moved)
        else:
            v, p, t = self.pick(targets)
        if p.k == 'var':
            if not is_copy(t):
                self.stats['reassign_moved' if not v.init else 'reassign_live'] += 1
            e = self.expr(t, True, d)
            v.init = True
        else:
            if not is_copy(v.ty):
                if any(x.k == 'deref' for x in self.place_nodes(p)):
                    self.stats['deref_assign'] += 1
                else:
                    self.stats['field_assign'] += 1
            was = v.locked
            v.locked = True
            e = self.expr(t, True, d)
            v.locked = was
        return N('expr', N('assign', p, e), True)

    @staticmethod
    def place_nodes(p):
        out = []
        while True:
            out.append(p)
            if p.k == 'var':
                return out
            p = p.a[0]

    def consume_stmt(self, v, d):
        """A statement that moves variable v."""
        v.init = False
        e = N('place', N('var', v.name))
        fns = [f for f in self.callable() if any(pt == v.ty for _, _, pt in f.params)]
        c = self.wpick([(3, 'let'), (2 if fns else 0, 'call'), (1, 'stmt'), (1, 'box')])
        if c == 'let':
            name = self.new_name(shadow_ok=False)
            self.env.append(Var(name, v.ty, False))
            return N('let', False, name, None, e)
        if c == 'call':
            f = self.pick(fns)
            v.init = True
            args = []
            used = False
            if f is self.cur_fn:
                self.rec_budget -= 1
                args.append(N('bin', '-', N('place', N('var', f.params[0][1])), N('int', False, 1, None)))
                ps = f.params[1:]
            else:
                self.body_cost += f.cost
                ps = f.params
                if f.rec:
                    args.append(N('int', False, self.rng.randint(0, MAXN), None))
                    ps = f.params[1:]
            for _, _, pt in ps:
                if not used and pt == v.ty and v.init:
                    v.init = False
                    used = True
                    args.append(N('place', N('var', v.name)))
                else:
                    args.append(self.expr(pt, True, d - 1))
            return N('expr', N('call', f.name, args), True)
        if c == 'box':
            return N('expr', N('box', e), True)
        return N('expr', e, True)

    def if_stmt(self, d):
        c = self.cond(d)
        before = self.snapshot()
        cands = [v for v in self.movable() if v.mut or self.chance(0.5)]
        target = self.pick(cands) if cands and self.chance(0.65) else None
        side = self.rng.randint(0, 1)
        blocks = []
        snaps = []
        for i in range(2):
            self.restore(before)
            mark = len(self.env)
            b = Block()
            n = self.rng.randint(0, 3)
            pos = self.rng.randint(0, n)
            for j in range(n + 1):
                if (target is not None and i == side and j == pos and target.init
                        and target in self.visible()):
                    self.record_hole(b)
                    b.stmts.append(self.consume_stmt(target, d - 1))
                if j < n:
                    self.record_hole(b)
                    b.stmts.append(self.stmt(d - 1))
            self.record_hole(b)
            del self.env[mark:]
            blocks.append(b)
            snaps.append(self.snapshot())
        self.merge(before, snaps[0], snaps[1])
        if not blocks[1].stmts and self.chance(0.7):
            return N('expr', N('if', c, blocks[0], None), self.chance(0.2))
        return N('expr', N('if', c, blocks[0], blocks[1]), self.chance(0.2))

    def stmt(self, d):
        d = max(d, 0)
        has_targets = bool(self.assign_targets())
        moved_mut = any(not v.init and v.mut and not v.is_self for v in self.visible())
        droppable = bool(self.movable())
        c = self.wpick([(6, 'let'), (5 if has_targets else 0, 'assign'),
                        (4 if moved_mut else 0, 'assign'),
                        (4, 'print'), (3 if self.callable() else 0, 'call'),
                        (4 if d > 0 else 0, 'if'), (1 if d > 0 else 0, 'block'),
                        (1 if droppable else 0, 'drop'), (0.6, 'tmp')])
        if c == 'let':
            return self.let_stmt(d)
        if c == 'assign':
            st = self.assign_stmt(d)
            if st is not None:
                return st
            return self.let_stmt(d)
        if c == 'print':
            t = I(self.int_ty()) if self.chance(0.8) else T_BOOL
            return N('expr', N('print', self.expr(t, False, d)), True)
        if c == 'call':
            f = self.pick(self.callable())
            return N('expr', self.call(f, d), True)
        if c == 'if':
            return self.if_stmt(d)
        if c == 'block':
            t = T_UNIT if self.chance(0.6) else self.rand_ty()
            if t == T_UNIT:
                return N('expr', N('block', self.block(T_UNIT, True, d - 1, self.rng.randint(1, 3),
                                                      tail=False)), self.chance(0.3))
            return N('expr', N('block', self.block(t, False, d - 1, self.rng.randint(1, 3))), True)
        if c == 'drop':
            v = self.pick(self.movable())
            return self.consume_stmt(v, d)
        # a temporary that is dropped at the end of the statement
        t = self.rand_ty(1.0)
        if is_copy(t):
            return N('expr', self.expr(t, False, d), True)
        return N('expr', self.expr(t, False, d), True)

    # ------------------------------------------------------------- items
    def gen_structs(self):
        n = self.rng.randint(1, 4)
        names = self.rng.sample(STRUCT_NAMES, n)
        for i in range(n):
            nf = self.rng.randint(1, 4)
            fnames = self.rng.sample(FIELD_NAMES, nf)
            fields = []
            for j, f in enumerate(fnames):
                if j == 0:
                    t = I(self.wpick([(5, 'i32'), (1, 'u8'), (1, 'i64'), (1, 'u64')]))
                else:
                    prev = self.structs
                    opts = [(3, 'int'), (1, 'bool'), (0.15, 'unit')]
                    if prev:
                        opts += [(3, 'struct'), (1.5, 'box')]
                    else:
                        opts += [(0.7, 'boxint')]
                    k = self.wpick(opts)
                    if k == 'int':
                        t = I(self.int_ty())
                    elif k == 'bool':
                        t = T_BOOL
                    elif k == 'unit':
                        t = T_UNIT
                    elif k == 'boxint':
                        t = ('box', I(self.int_ty()))
                    elif k == 'struct':
                        t = ('named', self.pick(prev).name)
                    else:
                        inner = self.wpick([(4, ('named', self.pick(prev).name)), (1, I(self.int_ty())),
                                            (0.5, ('box', ('named', self.pick(prev).name)))])
                        t = ('box', inner)
                fields.append((f, t))
            self.structs.append(Struct(i, names[i], fields, self.chance(0.75)))

    def gen_drop(self, st):
        self.in_drop = st.idx
        self.env = [Var('self', ('named', st.name), True, is_self=True)]
        self.cur_fn = None
        b = Block()
        if self.chance(0.92):
            b.stmts.append(N('expr', N('print', N('int', True, MARK_BASE + st.idx, None)), True))
        first = st.fields[0][0]
        b.stmts.append(N('expr', N('print', N('place', N('field', N('var', 'self'), first))), True))
        n = self.rng.randint(0, 3)
        for _ in range(n):
            c = self.wpick([(3, 'print'), (2, 'assigncopy'), (2, 'assigndrop'), (1, 'stmt')])
            if c == 'print':
                ps = []
                for p, pt in self.all_self_places():
                    if pt[0] in ('int', 'bool'):
                        ps.append(p)
                if ps:
                    b.stmts.append(N('expr', N('print', N('place', self.pick(ps))), True))
                    continue
            if c == 'assigncopy':
                ps = [(p, pt) for p, pt in self.all_self_places() if pt[0] == 'int']
                if ps:
                    p, pt = self.pick(ps)
                    if self.chance(0.5):
                        e = N('bin', self.pick(['+', '-']), N('place', p), N('int', False, self.rng.randint(1, 3), None))
                    else:
                        e = self.int_lit(pt[1], True)
                    b.stmts.append(N('expr', N('assign', p, e), True))
                    self.stats['drop_change'] += 1
                    continue
            if c == 'assigndrop':
                ps = [(p, pt) for p, pt in self.all_self_places() if not is_copy(pt) and self.ty_ok(pt)
                      and p.k != 'var']
                if ps:
                    p, pt = self.pick(ps)
                    b.stmts.append(N('expr', N('assign', p, self.expr(pt, True, 1)), True))
                    self.stats['drop_change'] += 1
                    continue
            self.record_hole(b)
            b.stmts.append(self.stmt(1))
        if self.chance(0.3):
            b.stmts.append(N('expr', N('print', N('place', N('field', N('var', 'self'), first))), True))
        self.in_drop = None
        self.env = []
        return N('drop', st.name, b)

    def all_self_places(self):
        ps = []
        self.sub_places(N('var', 'self'), self.env[0].ty, 3, ps)
        return ps

    def gen_fn_sig(self, idx, is_main=False):
        if is_main:
            return Fn(idx, 'main', [], T_UNIT, False)
        name = '%s%d' % (self.pick(FN_PREFIX), idx)
        rec = self.chance(0.3)
        params = []
        names = self.rng.sample(VAR_NAMES, 6)
        if rec:
            params.append((False, 'n', I('u8')))
        for j in range(self.rng.randint(0, 3 if rec else 4)):
            t = self.rand_ty(0.65)
            params.append((self.chance(0.35), names[j], t))
        ret = self.wpick([(3, 'int'), (2, 'struct'), (0.7, 'box'), (1, 'bool'), (2, 'unit')])
        if ret == 'int':
            r = I(self.int_ty())
        elif ret == 'bool':
            r = T_BOOL
        elif ret == 'unit' or not self.structs:
            r = T_UNIT
        elif ret == 'struct':
            r = ('named', self.pick(self.structs).name)
        else:
            r = ('box', ('named', self.pick(self.structs).name))
        return Fn(idx, name, params, r, rec)

    def gen_fn(self, f, is_main=False):
        self.cur_fn = f
        self.in_drop = None
        self.body_cost = 0
        self.cost_limit = COST_MAIN if is_main else (COST_FN // (MAXN + 1) if f.rec else COST_FN)
        self.env = []
        for m, x, t in f.params:
            self.env.append(Var(x, t, m, counter=(f.rec and x == 'n')))
        nstmt = int(self.rng.randint(6, 16) * self.size) if is_main else self.rng.randint(1, 6)
        d = 3
        if f.rec:
            self.stats['recursion'] += 1
            self.rec_budget = 0
            pre = Block()
            for _ in range(self.rng.randint(0, 2)):
                self.record_hole(pre)
                pre.stmts.append(self.stmt(d))
            cond = N('bin', '==', N('place', N('var', 'n')), N('int', False, 0, None))
            if self.chance(0.3):
                cond = N('bin', '>', N('place', N('var', 'n')), N('int', False, 0, None))
            before = self.snapshot()
            base = self.block(f.ret, True, d - 1, self.rng.randint(0, 2))
            s1 = self.snapshot()
            self.restore(before)
            self.rec_budget = 1
            mark = len(self.env)
            recb = Block()
            n = self.rng.randint(1, 3)
            pos = self.rng.randint(0, n)
            for j in range(n + 1):
                if j == pos and self.rec_budget > 0:
                    self.record_hole(recb)
                    recb.stmts.append(N('expr', self.call(f, d), True))
                if j < n:
                    self.record_hole(recb)
                    recb.stmts.append(self.stmt(d - 1))
            self.record_hole(recb)
            if f.ret != T_UNIT or self.chance(0.3):
                recb.tail = self.expr(f.ret, True, d - 1)
            del self.env[mark:]
            s2 = self.snapshot()
            self.merge(before, s1, s2)
            if cond.a[0] == '>':
                base, recb = recb, base
            pre.tail = N('if', cond, base, recb)
            body = pre
            self.rec_budget = 0
            f.cost = (self.body_cost + 1) * (MAXN + 1)
        else:
            if is_main:
                body = self.block(T_UNIT, True, d, nstmt, tail=False)
            else:
                body = self.block(f.ret, True, d, nstmt, tail=(f.ret != T_UNIT or self.chance(0.3)))
            f.cost = self.body_cost + 1
        self.cur_fn = None
        return N('fn', f.name, f.params, None if (f.ret == T_UNIT and self.chance(0.8)) else f.ret, body)

    def program(self):
        self.gen_structs()
        items = []
        for st in self.structs:
            items.append(N('structdef', st.name, st.fields))
        nf = self.rng.randint(1, 5)
        fn_items = []
        for i in range(nf):
            f = self.gen_fn_sig(i)
            self.fns.append(f)
            fn_items.append(self.gen_fn(f))
        main = self.gen_fn_sig(nf, is_main=True)
        self.fns.append(main)
        fn_items.append(self.gen_fn(main, is_main=True))
        for st in self.structs:
            if st.has_drop:
                items.append(self.gen_drop(st))
        items += fn_items
        order = list(range(len(items)))
        if self.chance(0.5):
            self.rng.shuffle(order)
        return [items[i] for i in order]


def generate(seed, size=1.0):
    """Returns (items, gen) for this seed."""
    g = Gen(seed, size)
    return g.program(), g


def source(seed, size=1.0):
    items, g = generate(seed, size)
    return rsast.print_program(items, '// generated: gen.py %d\n' % seed), g


if __name__ == '__main__':
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 1
    src, g = source(seed)
    sys.stdout.write(src)
    if '--stats' in sys.argv:
        sys.stderr.write(repr(g.stats) + '\n')
