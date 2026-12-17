#!/usr/bin/env python3
"""Seeded random generator of valid programs of the milestone-2 subset.

  python3 gen.py SEED            print one program
  python3 gen.py SEED --stats    also print what it contains

Programs follow the elaboration and typing rules of RustSpec/Spec/Elab.lean and
Typing.lean, so that both rustc and our compiler accept them: types flow left to
right only (an unsuffixed literal takes the expected type of its position,
`i32` otherwise; after a branch that never finishes, the next one expects only
what the context expects), every variable's type, mutability and move state is
tracked, a variable is usable after an `if` or a `match` only if it is usable
after every branch that finishes, nothing is moved out of a field or `self`,
and `*x` moves the whole box variable.

Loops: every variable that holds a value when a loop starts holds one at every
`continue` and at the end of every round (it is assigned again if it was
moved), except some that are left out on purpose and assigned before use.
After the loop, a variable holds a value if it does at every `break` (and when
the condition fails). Every loop ends after a few rounds: `loop` and `while`
have a counter that goes up first thing in a round, `for` ranges are short,
`while let` walks a list or counts.

Code after `return`, `break` or `continue` is generated too (rustc does not
check moves there; the spec counts everything as holding a value).

Biased toward what decides drop order: structs whose Drop impl prints (and
sometimes changes) a field, nested structs, enums and boxes, moves in one
branch or arm, early exits out of scopes that hold droppable values, arms that
move next to arms that do not, pattern variables, recursive lists and trees,
reassignment after a move, compound assignment whose right side changes its
target, side effects in operands and range bounds, overflow and division by
zero, bounded recursion.
"""
import random
import sys

import rsast
from rsast import N, Block, RANGE, SIGNED, T_BOOL, T_UNIT

MARK_BASE = 900000          # Drop impls print -(MARK_BASE + struct index) first
MAXN = 4                    # largest recursion counter passed from outside
COST_FN = 40                # rough limit on calls made by one function
COST_MAIN = 160
MAX_ROUNDS = 4              # a counted loop goes around at most this often
MAX_LOOP_NEST = 2

VAR_NAMES = ['a', 'b', 'c', 'd', 'e', 'g', 'h', 'k', 'm', 'p', 'q', 'r', 's', 't', 'u',
             'v', 'w', 'x', 'y', 'z', 'acc', 'tmp', 'val', 'obj', 'item', 'cur', 'old']
FIELD_NAMES = ['a', 'b', 'c', 'id', 'val', 'tag', 'inner', 'left', 'right', 'data', 'k',
               'm', 'w', 'flag', 'next', 'cnt', 'hd']
STRUCT_NAMES = ['A', 'B', 'Pt', 'Node', 'Pair', 'Cell', 'Wrap', 'Item', 'Bag', 'Res', 'Tok']
ENUM_NAMES = ['E', 'F', 'Op', 'Kind', 'Msg', 'Sh', 'Ev', 'St', 'Tg', 'Opt', 'Lst', 'Tree']
VARIANT_NAMES = ['A', 'B', 'C', 'D', 'Zero', 'One', 'Two', 'Some', 'None', 'Ok', 'Err', 'Empty',
                 'More', 'Done', 'Val', 'Pair', 'Node']
LIST_NAMES = [('Nil', 'Cons'), ('Empty', 'More'), ('None', 'Some'), ('End', 'Link')]
TREE_NAMES = [('Leaf', 'Node'), ('Nil', 'Fork'), ('Empty', 'Branch')]
FN_PREFIX = ['f', 'g', 'make', 'mix', 'step', 'build', 'take', 'sum', 'pick', 'run', 'eat']


def is_copy(t):
    return t[0] in ('int', 'bool', 'unit')


def I(t):
    return ('int', t)


class Var:
    __slots__ = ('name', 'ty', 'mut', 'init', 'is_self', 'counter', 'locked', 'frozen', 'dmoved')

    def __init__(self, name, ty, mut, init=True, is_self=False, counter=False):
        self.name, self.ty, self.mut, self.init = name, ty, mut, init
        self.is_self, self.counter, self.locked = is_self, counter, False
        self.frozen = False     # neither moved nor assigned (a loop depends on it)
        self.dmoved = False     # moved since the last `return`, `break` or `continue`


class Fn:
    def __init__(self, idx, name, params, ret, rec):
        self.idx, self.name, self.params, self.ret, self.rec = idx, name, params, ret, rec
        self.cost = 1
        self.special = None     # ('list_build', enum) etc.


class Struct:
    def __init__(self, idx, didx, name, fields, has_drop):
        self.idx, self.didx, self.name, self.fields, self.has_drop = idx, didx, name, fields, has_drop
        self.is_enum = False


class Enum:
    def __init__(self, idx, didx, name, variants, kind):
        self.idx, self.didx, self.name, self.variants, self.kind = idx, didx, name, variants, kind
        self.is_enum = True

    def self_ty(self):
        return ('named', self.name)

    def recursive(self, k):
        return any(mentions(t, self.name) for t in self.variants[k][1])

    def base_variants(self):
        return [k for k in range(len(self.variants)) if not self.recursive(k)]


def mentions(t, name):
    if t[0] == 'named':
        return t[1] == name
    if t[0] == 'box':
        return mentions(t[1], name)
    return False


class Hole:
    """A place between two statements, with the variables visible there."""
    __slots__ = ('block', 'pos', 'vars', 'fn', 'in_drop', 'depth', 'in_loop', 'ret', 'loop_vars', 'dead')

    def __init__(self, block, pos, vars_, fn, in_drop, depth, in_loop=False, ret=None, loop_vars=(), dead=False):
        self.block, self.pos, self.vars, self.fn = block, pos, vars_, fn
        self.in_drop, self.depth = in_drop, depth
        self.in_loop, self.ret, self.loop_vars, self.dead = in_loop, ret, loop_vars, dead


class Frame:
    """A loop being generated. `L`: the variables that hold a value at the start
    of every round, so also at every `continue` and at the end of the body."""
    def __init__(self, kind, L, rounds):
        self.kind = kind
        self.L = L
        self.breaks = []
        self.cont_ok = True
        self.rounds = rounds


class Gen:
    def __init__(self, seed, size=1.0):
        self.rng = random.Random(seed)
        self.seed = seed
        self.size = size
        self.structs = []
        self.enums = []
        self.defs = []
        self.fns = []
        self.env = []
        self.dead = False
        self.cur_fn = None
        self.in_drop = None         # struct index while generating its Drop impl
        self.in_drop_didx = None
        self.rec_budget = 0
        self.body_cost = 0
        self.cost_limit = COST_FN
        self.mult = 1               # how often the code being generated may run
        self.tag = 0
        self.holes = []
        self.frames = []
        self.ret_ok = False         # may `return` appear here
        self.loop_frame = None      # the loop that `break`/`continue` leave here
        self.counters = 0
        self.stats = {'cond_move': 0, 'shadow': 0, 'reassign_moved': 0, 'reassign_live': 0,
                      'field_assign': 0, 'deref_assign': 0, 'drop_change': 0, 'recursion': 0,
                      'moved_out_of_block': 0, 'fields_out_of_order': 0, 'droppable_args': 0,
                      'div': 0, 'enum': 0, 'match': 0, 'match_moves': 0, 'match_mixed': 0,
                      'match_value': 0, 'match_unbox': 0, 'match_int': 0, 'if_let': 0,
                      'while_let': 0, 'loop': 0, 'while': 0, 'for': 0, 'break': 0, 'continue': 0,
                      'return': 0, 'unbox': 0, 'op_assign': 0, 'op_assign_changes': 0,
                      'never_branch': 0, 'dead_code': 0, 'drop_return': 0, 'list': 0, 'tree': 0,
                      'move_in_loop': 0, 'exit_with_drops': 0, 'loop_in_arg': 0, 'pattern_drops': 0,
                      'range_edge': 0, 'range_effects': 0}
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

    def def_of(self, t):
        for d in self.defs:
            if d.name == t[1]:
                return d
        raise KeyError(t)

    def struct_of(self, t):
        d = self.def_of(t)
        assert not d.is_enum
        return d

    def is_struct(self, t):
        return t[0] == 'named' and not self.def_of(t).is_enum

    def is_enum(self, t):
        return t[0] == 'named' and self.def_of(t).is_enum

    def visible(self):
        seen, out = set(), []
        for v in reversed(self.env):
            if v.name not in seen:
                seen.add(v.name)
                out.append(v)
        return out

    def find(self, name):
        for v in reversed(self.env):
            if v.name == name:
                return v
        return None

    # Two views of which variables hold a value. `init` is what generated code
    # may use: in dead code, nothing moved before or after the exit. The spec's
    # view (milestone-2.md item 7): after `return`, `break` or `continue` every
    # variable counts as holding a value, minus those moved since (`dmoved`);
    # rustc's view: dead code does not count. After branches, a variable is
    # usable if it is in the spec's view of every branch; that is also enough
    # for rustc, which looks only at the branches that finish.
    def snapshot(self):
        return ([v.init for v in self.env], self.dead, [v.dmoved for v in self.env])

    def restore(self, snap):
        for v, s, m in zip(self.env, snap[0], snap[2]):
            v.init, v.dmoved = s, m
        self.dead = snap[1]

    @staticmethod
    def spec_view(snap, i):
        return (not snap[2][i]) if snap[1] else snap[0][i]

    def join(self, snaps):
        """The state after code that ends in any of snaps."""
        live = [s for s in snaps if not s[1]]
        for i, v in enumerate(self.env):
            ss = [s for s in snaps if i < len(s[0])]
            if not ss:
                continue
            if live:
                v.init, v.dmoved = all(self.spec_view(s, i) for s in ss), False
            else:
                v.init, v.dmoved = all(s[0][i] for s in ss), any(s[2][i] for s in ss)
        self.dead = not live

    def move_var(self, v):
        v.init = False
        if self.dead:
            v.dmoved = True

    def assign_var(self, v):
        v.init, v.dmoved = True, False

    def merge(self, snaps, before=None):
        """After branches: usable only if usable after every branch, also one
        that does not finish (rustc looks only at those that finish, the spec
        also at moves made after `return`, `break` or `continue`, see
        milestone-2.md item 7); dead if no branch finishes."""
        live = [s for s in snaps if not s[1]]
        moved = False
        for i, v in enumerate(self.env):
            if len(set(s[0][i] for s in live if i < len(s[0]))) > 1 and not is_copy(v.ty):
                moved = True
        self.join(snaps)
        if moved:
            self.stats['cond_move'] += 1

    def in_loop_L(self, v):
        return any(v in fr.L for fr in self.frames)

    def can_construct(self, name):
        if self.in_drop_didx is None:
            return True
        for d in self.defs:
            if d.name == name:
                return d.didx < self.in_drop_didx
        return False

    def ty_ok(self, t):
        """Can a value of type t be built here at all?"""
        if t[0] == 'named':
            return self.can_construct(t[1])
        if t[0] == 'box':
            return self.ty_ok(t[1])
        return True

    def add_cost(self, c):
        self.body_cost += c * self.mult

    # ------------------------------------------------------------- types
    def int_ty(self):
        return self.wpick([(5, 'i32'), (2, 'u8'), (2, 'i64'), (2, 'u64')])

    def rand_ty(self, droppable_bias=0.5):
        opts = [(3, 'int'), (1, 'bool'), (0.2, 'unit')]
        avail = [s for s in self.structs if self.can_construct(s.name)]
        eavail = [e for e in self.enums if self.can_construct(e.name)]
        if avail:
            w = 8 * droppable_bias
            opts += [(w * 0.5, 'struct'), (w * 0.2, 'box')]
        if eavail:
            opts += [(8 * droppable_bias * 0.5, 'enum')]
        k = self.wpick(opts)
        if k == 'int':
            return I(self.int_ty())
        if k == 'bool':
            return T_BOOL
        if k == 'unit':
            return T_UNIT
        if k == 'enum':
            return self.pick(eavail).self_ty()
        s = self.pick(avail)
        if k == 'struct':
            return ('named', s.name)
        inner = self.wpick([(4, ('named', s.name)), (1, I(self.int_ty())),
                            (0.5, ('box', ('named', s.name)))] +
                           ([(1.5, self.pick(eavail).self_ty())] if eavail else []))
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
        if self.is_struct(t):
            for f, ft in self.struct_of(t).fields:
                self.sub_places(N('field', place, f), ft, depth - 1, out)
        elif t[0] == 'box':
            inner = t[1]
            if self.is_struct(inner):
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
                if v.init and not is_copy(v.ty) and not v.is_self and not v.locked and not v.frozen
                and not v.counter and (t is None or v.ty == t)
                and (v.mut or not self.in_loop_L(v))]

    def unboxable(self, t):
        """Variables x of type Box<..Box<t>> that `*x` (or `**x`) can take apart."""
        out = []
        for v in self.movable():
            u, n = v.ty, 0
            while u[0] == 'box':
                u, n = u[1], n + 1
                if u == t:
                    out.append((v, n))
        return out

    # ------------------------------------------------------------- control
    def save_ctl(self):
        return (self.ret_ok, self.loop_frame)

    def set_ctl(self, c):
        self.ret_ok, self.loop_frame = c

    def operand(self):
        """Enter an operand, argument or field initializer: no early exit."""
        c = self.save_ctl()
        self.ret_ok, self.loop_frame = False, None
        return c

    # ------------------------------------------------------------- calls
    def callable(self, ret=None):
        if self.in_drop is not None or self.cur_fn is None:
            return []
        out = []
        for f in self.fns:
            if ret is not None and f.ret != ret:
                continue
            if f.idx < self.cur_fn.idx and f.name != 'main':
                if self.body_cost + f.cost * self.mult <= self.cost_limit:
                    out.append(f)
            elif f is self.cur_fn and f.rec and self.rec_budget > 0:
                out.append(f)
        return out

    def call(self, f, d):
        c = self.operand()
        if f is self.cur_fn:
            self.rec_budget -= 1
            args = [N('bin', '-', N('place', N('var', f.params[0][1])), N('int', False, 1, None))]
            rest = f.params[1:]
        else:
            self.add_cost(f.cost)
            args = []
            rest = f.params
            if f.rec or (f.special and f.special[0] in ('list_build', 'tree_build')):
                # a small size: the recursion depth, the length of a list, the height of a tree
                args.append(N('int', False, self.rng.randint(0, MAXN), None if self.chance(0.7) else 'u8'))
                rest = f.params[1:]
        ndrop = 0
        for _, _, t in rest:
            args.append(self.expr(t, True, d - 1))
            ndrop += not is_copy(t)
        if ndrop >= 2:
            self.stats['droppable_args'] += 1
        self.set_ctl(c)
        return N('call', f.name, args)

    # ------------------------------------------------------------- expressions
    def expr(self, t, known, d, need=True):
        """An expression of type t. need: it must have type t itself; if
        False it may also never finish (a branch, a value that is returned)."""
        e = self.expr1(t, known, d, need)
        if self.chance(0.04) and e.k not in rsast.BLOCKLIKE and e.k not in ('return', 'break', 'continue'):
            e.paren = True
        return e

    def exit_expr(self, t):
        """`return`, `break` or `continue` where a value of type t is expected."""
        opts = []
        if self.loop_frame is not None:
            opts += [(2, 'break')]
            if self.loop_frame.cont_ok and self.cont_ready(self.loop_frame):
                opts += [(1.2, 'continue')]
        if self.ret_ok and self.cur_ret is not None and self.ty_ok(self.cur_ret):
            opts += [(1.5, 'return')]
        if not opts:
            return None
        k = self.wpick(opts)
        self.stats['never_branch'] += 1
        return self.exit_node(k)

    def diverge(self):
        self.dead = True
        for v in self.env:
            v.dmoved = False

    def exit_node(self, k):
        if k == 'break':
            self.stats['break'] += 1
            self.loop_frame.breaks.append(self.snapshot())
            self.diverge()
            return N('break')
        if k == 'continue':
            self.stats['continue'] += 1
            self.diverge()
            return N('continue')
        self.stats['return'] += 1
        if self.in_drop is not None:
            self.stats['drop_return'] += 1
        if self.cur_ret == T_UNIT and self.chance(0.7):
            e = None
        else:
            # no `break` or `continue` in the value: a move made just before
            # this `return` would then be seen after the loop
            c = self.save_ctl()
            self.loop_frame = None
            e = self.expr(self.cur_ret, True, 1)
            self.set_ctl(c)
        self.diverge()
        return N('return', e)

    def live_snapshot(self):
        return self.snapshot()

    def round_start(self, entry, L):
        """The state at the start of a round, as a snapshot."""
        n = len(entry[0])
        return ([i and v in L for v, i in zip(self.env, entry[0])], entry[1], [v not in L for v in self.env[:n]])

    def cont_ready(self, fr):
        return all(v.init for v in fr.L)

    def expr1(self, t, known, d, need):
        k = t[0]
        deep = d > 0
        if not need and not self.dead and self.chance(0.05):
            ex = self.exit_expr(t)
            if ex is not None:
                return ex
        if k == 'int':
            places = self.copy_places(t)
            fns = self.callable(t) if deep else []
            opts = [(3, 'lit'), (5 if places else 0, 'place'),
                    (2.5 if deep else 0, 'arith'),
                    (1 if deep and t[1] in SIGNED else 0, 'neg'),
                    (0.015, 'edge'),
                    (3 if fns else 0, 'call'),
                    (1.2 if deep else 0, 'block'), (1 if deep else 0, 'if'),
                    (1.2 if deep and self.enums else 0, 'match'),
                    (0.5 if deep else 0, 'intmatch'),
                    (0.3 if deep and self.enums else 0, 'iflet'),
                    (0.4 if deep and len(self.frames) < MAX_LOOP_NEST else 0, 'loopval')]
            c = self.wpick(opts)
            if c == 'lit':
                return self.int_lit(t[1], known)
            if c == 'place':
                return N('place', self.pick(places))
            if c == 'arith':
                uns = t[1] not in SIGNED
                op = self.wpick([(4, '+'), (1.2 if uns else 3, '-'), (1.5, '*'), (1.2, '/'), (1.2, '%')])
                cc = self.operand()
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
                self.set_ctl(cc)
                return N('bin', op, a, b)
            if c == 'neg':
                return N('un', 'neg', self.expr(t, known, d - 1))
            if c == 'edge':
                return self.edge(t[1])
            if c == 'call':
                return self.call(self.pick(fns), d)
            if c == 'block':
                return N('block', self.block(t, known, d - 1, self.rng.randint(0, 2), need=need))
            if c == 'match':
                return self.match_expr(t, known, d, need)
            if c == 'intmatch':
                return self.int_match(t, known, d, need)
            if c == 'iflet':
                return self.iflet_expr(t, known, d, need)
            if c == 'loopval':
                return self.loop_value(t, known, d)
            return self.if_expr(t, known, d, need)
        if k == 'bool':
            places = self.copy_places(t)
            fns = self.callable(t) if deep else []
            c = self.wpick([(2, 'lit'), (3 if places else 0, 'place'), (5 if deep else 0, 'cmp'),
                            (1 if deep else 0, 'beq'), (1 if deep else 0, 'not'),
                            (2 if deep else 0, 'andor'), (2 if fns else 0, 'call'),
                            (0.5 if deep else 0, 'block'), (0.5 if deep else 0, 'if'),
                            (0.6 if deep and self.enums else 0, 'match')])
            if c == 'lit':
                return N('bool', self.chance(0.5))
            if c == 'place':
                return N('place', self.pick(places))
            if c == 'cmp':
                it = I(self.int_ty())
                op = self.pick(rsast.CMP_OPS)
                cc = self.operand()
                a = self.expr(it, False, d - 1)
                b = self.expr(it, True, d - 1)
                self.set_ctl(cc)
                return N('bin', op, a, b)
            if c == 'beq':
                cc = self.operand()
                a = self.expr(T_BOOL, False, d - 1)
                b = self.expr(T_BOOL, True, d - 1)
                self.set_ctl(cc)
                return N('bin', self.pick(['==', '!=']), a, b)
            if c == 'not':
                return N('un', 'not', self.expr(T_BOOL, True, d - 1))
            if c == 'andor':
                a = self.expr(T_BOOL, True, d - 1)
                before = self.snapshot()
                b = self.expr(T_BOOL, True, d - 1)
                self.merge([before, self.snapshot()])
                return N('bin', self.pick(['&&', '||']), a, b)
            if c == 'call':
                return self.call(self.pick(fns), d)
            if c == 'block':
                return N('block', self.block(t, known, d - 1, self.rng.randint(0, 2), need=need))
            if c == 'match':
                return self.match_expr(t, known, d, need)
            return self.if_expr(t, known, d, need)
        if k == 'unit':
            fns = self.callable(t) if deep else []
            c = self.wpick([(2, 'lit'), (2 if fns else 0, 'call'), (1 if deep else 0, 'block'),
                            (1 if deep else 0, 'print'), (0.5 if deep else 0, 'if'),
                            (0.5 if deep else 0, 'ifonly'),
                            (0.4 if deep and self.enums else 0, 'match')])
            if c == 'lit':
                return N('unit')
            if c == 'call':
                return self.call(self.pick(fns), d)
            if c == 'block':
                return N('block', self.block(t, known, d - 1, self.rng.randint(0, 2), tail=self.chance(0.3),
                                             need=need))
            if c == 'print':
                return N('print', self.expr(I(self.int_ty()) if self.chance(0.8) else T_BOOL, False, d - 1))
            if c == 'if':
                return self.if_expr(t, known, d, need)
            if c == 'match':
                return self.match_expr(t, known, d, need)
            return self.if_only(d)
        # droppable types
        movable = self.movable(t)
        unbox = self.unboxable(t)
        fns = self.callable(t) if deep else []
        if self.is_enum(t):
            ok = self.can_construct(t[1])
            c = self.wpick([(4 if ok else 0, 'lit'), (3 if movable else 0, 'move'),
                            (1.5 if unbox else 0, 'unbox'),
                            (2.5 if fns else 0, 'call'),
                            (1 if deep else 0, 'block'), (0.8 if deep else 0, 'if'),
                            (0.8 if deep else 0, 'match')])
            if c == 'lit':
                return self.variant_lit(t, d)
        elif t[0] == 'named':
            ok = self.can_construct(t[1])
            c = self.wpick([(3 if ok else 0, 'lit'), (4 if movable else 0, 'move'),
                            (1.5 if unbox else 0, 'unbox'),
                            (3 if fns else 0, 'call'),
                            (1.5 if deep else 0, 'block'), (1 if deep else 0, 'if'),
                            (0.5 if deep and self.enums else 0, 'match')])
            if c == 'lit':
                return self.struct_lit(t, d)
        else:
            c = self.wpick([(3 if self.ty_ok(t[1]) else 0, 'lit'), (4 if movable else 0, 'move'),
                            (1 if unbox else 0, 'unbox'),
                            (2 if fns else 0, 'call'),
                            (1 if deep else 0, 'block'), (1 if deep else 0, 'if')])
            if c == 'lit':
                cc = self.save_ctl()
                inner = self.expr(t[1], known, d - 1)       # Box::new(e): e must finish
                self.set_ctl(cc)
                return N('box', inner)
        if c == 'move':
            v = self.pick(movable)
            self.move_var(v)
            if self.frames:
                self.stats['move_in_loop'] += 1
            return N('place', N('var', v.name))
        if c == 'unbox':
            v, n = self.pick(unbox)
            self.move_var(v)
            self.stats['unbox'] += 1
            p = N('var', v.name)
            for _ in range(n):
                p = N('deref', p)
            return N('place', p)
        if c == 'call':
            return self.call(self.pick(fns), d)
        if c == 'block':
            return self.move_block(t, known, d, need)
        if c == 'match':
            return self.match_expr(t, known, d, need)
        return self.if_expr(t, known, d, need)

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
        name = 'e_%d' % self.fresh_tag()
        if op == 'neg':
            # `-(x)` of a variable, not a literal: a literal would be folded
            return N('un', 'neg', N('block', Block([N('let', False, name, ('int', t), lit(a))],
                                                   N('place', N('var', name)))))
        return N('bin', op, N('block', Block([N('let', False, name, ('int', t), lit(a))],
                                             N('place', N('var', name)))), lit(b))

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
        c = self.operand()
        for i in idx:
            f, ft = fields[i]
            if f == first_int and self.chance(0.85):
                tagv = self.fresh_tag()
                tg = ft[1]
                tagv = tagv % (RANGE[tg][1] + 1)
                out.append([f, N('int', False, tagv, None if self.chance(0.8) else tg)])
            else:
                out.append([f, self.expr(ft, True, d - 1)])
        self.set_ctl(c)
        return N('struct', st.name, out)

    def variant_lit(self, t, d, k=None):
        en = self.def_of(t)
        self.stats['enum'] += 1
        if k is None:
            ks = list(range(len(en.variants)))
            if d <= 1:
                ks = en.base_variants() or ks
            ks = [k for k in ks if all(self.ty_ok(ft) for ft in en.variants[k][1])] or en.base_variants()
            k = self.pick(ks)
        vn, fts = en.variants[k]
        c = self.operand()
        args = []
        for ft in fts:
            if ft[0] == 'int' and self.chance(0.5):
                tg = ft[1]
                args.append(N('int', False, self.fresh_tag() % (RANGE[tg][1] + 1), None))
            else:
                args.append(self.expr(ft, True, d - 1))
        self.set_ctl(c)
        return N('variant', en.name, vn, args)

    def fresh_value(self, t, depth=2):
        """A value of type t that moves nothing and calls nothing."""
        k = t[0]
        if k == 'int':
            return N('int', False, self.rng.randint(0, 9), None)
        if k == 'bool':
            return N('bool', self.chance(0.5))
        if k == 'unit':
            return N('unit')
        if k == 'box':
            return N('box', self.fresh_value(t[1], depth - 1))
        d = self.def_of(t)
        if d.is_enum:
            ks = d.base_variants() if depth <= 0 else list(range(len(d.variants)))
            ks = [k for k in ks if not d.recursive(k)] or ks
            k = self.pick(ks)
            vn, fts = d.variants[k]
            return N('variant', d.name, vn, [self.fresh_value(ft, depth - 1) for ft in fts])
        fs = []
        for f, ft in d.fields:
            if ft[0] == 'int':
                fs.append([f, N('int', False, self.fresh_tag() % (RANGE[ft[1]][1] + 1), None)])
            else:
                fs.append([f, self.fresh_value(ft, depth - 1)])
        return N('struct', d.name, fs)

    def move_block(self, t, known, d, need=True):
        """`{ let a = ..; let b = ..; a }`: a block whose value moves a local out."""
        mark = len(self.env)
        stmts = []
        n = self.rng.randint(1, 3)
        for _ in range(n):
            if self.chance(0.6):
                stmts.append(self.let_stmt(d - 1, ty=t))
            else:
                stmts.append(self.stmt(d - 1))
        inner = [v for v in self.env[mark:] if v.init and v.ty == t and v in self.visible()]
        if inner and self.chance(0.85) and not self.dead:
            v = self.pick(inner)
            self.move_var(v)
            tail = N('place', N('var', v.name))
            self.stats['moved_out_of_block'] += 1
        else:
            tail = self.expr(t, known, d - 1, need=need)
        del self.env[mark:]
        return N('block', Block(stmts, tail))

    def if_expr(self, t, known, d, need=True):
        c = self.cond(d)
        before = self.snapshot()
        must = self.rng.randint(0, 1) if need else -1
        tb = self.block(t, known, d - 1, self.rng.randint(0, 2), need=(must == 0), may_exit=True)
        s1 = self.snapshot()
        self.restore(before)
        known2 = known or not s1[1]
        if self.chance(0.2) and d > 1:
            # else if
            eb = Block([], self.if_expr(t, known2, d - 1, need=(must == 1)))
        else:
            eb = self.block(t, known2, d - 1, self.rng.randint(0, 2), need=(must == 1), may_exit=True)
        s2 = self.snapshot()
        self.merge([s1, s2], before)
        return N('if', c, tb, eb)

    def if_only(self, d):
        c = self.cond(d)
        before = self.snapshot()
        tb = self.block(T_UNIT, True, d - 1, self.rng.randint(1, 3), tail=False, need=False, may_exit=True)
        self.merge([self.snapshot(), before], before)
        return N('if', c, tb, None)

    def cond(self, d):
        c = self.expr(T_BOOL, True, d - 1)
        if c.k in ('if', 'block', 'match'):
            c.paren = True
        return c

    def loop_value(self, t, known, d):
        """A block that computes a value with a loop: `{ let mut acc = ..; for .. { acc += .. } acc }`."""
        name = self.counter_name('acc')
        mark = len(self.env)
        init = self.int_lit(t[1], True)
        self.env.append(Var(name, t, True, counter=True))     # not shadowed, moved or assigned
        st = [N('let', True, name, t, init)]
        loop = self.loop_stmt(d - 1, acc=self.env[-1])
        if loop is not None:
            st.append(loop)
        del self.env[mark:]
        if self.operand_depth():
            self.stats['loop_in_arg'] += 1
        return N('block', Block(st, N('place', N('var', name))))

    def operand_depth(self):
        return self.loop_frame is None and not self.ret_ok and self.cur_fn is not None

    # ------------------------------------------------------------- match
    def scrut_options(self, need_enum=None):
        """Candidate scrutinees: (kind, ...)."""
        out = []
        for v in self.visible():
            if not v.init:
                continue
            ps = []
            self.sub_places(N('var', v.name), v.ty, 2, ps)
            for p, pt in ps:
                if not self.is_enum(pt) or (need_enum is not None and pt != need_enum):
                    continue
                whole = p.k == 'var' and not v.is_self
                derefs = []
                q = p
                while q.k == 'deref':
                    q = q.a[0]
                    derefs.append(q)
                unbox = (p.k == 'deref' and q.k == 'var' and not v.is_self and not v.locked and not v.frozen
                         and (v.mut or not self.in_loop_L(v)) and not v.counter)
                movable = whole and not v.locked and not v.frozen and (v.mut or not self.in_loop_L(v))
                out.append(('place', p, pt, v, movable, unbox))
        return out

    def match_expr(self, t, known, d, need=True, scrut=None):
        """A `match` whose arms give a value of type t."""
        en = None
        opts = self.scrut_options()
        ens = [e for e in self.enums if self.can_construct(e.name)]
        if not opts and not ens:
            return self.if_expr(t, known, d, need)
        kind = self.wpick([(4 if opts else 0, 'place'), (3 if ens else 0, 'value')])
        self.stats['match'] += 1
        if kind == 'place':
            _, p, pt, v, movable, unbox = self.pick(opts)
            en = self.def_of(pt)
            mode = 'place'
            if unbox and self.chance(0.5):
                mode = 'unbox'
            arms_plan = self.plan_arms(en, 'movable' if (movable and mode == 'place') else
                                       ('owned' if mode == 'unbox' else 'fixed'))
            if mode == 'unbox':
                if not any(m for _, _, m in arms_plan):
                    mode = 'place'
                    arms_plan = self.plan_arms(en, 'fixed')
                else:
                    self.stats['match_unbox'] += 1
                    self.move_var(v)          # the box is moved out before any arm
            scrut_e = N('place', p)
            scrut_var = v if mode == 'place' else None
        else:
            en = self.pick(ens)
            self.stats['match_value'] += 1
            scrut_e = self.expr(en.self_ty(), False, d - 1)
            if scrut_e.k in ('if', 'match', 'block') and self.chance(0.5):
                scrut_e.paren = True
            arms_plan = self.plan_arms(en, 'owned')
            scrut_var = None
        return self.gen_arms(en, scrut_e, arms_plan, scrut_var, t, known, d, need)

    def plan_arms(self, en, mode):
        """Patterns for the arms: list of (k or None for `_`, binds, moves).
        mode: 'movable' (a whole variable: an arm may move), 'fixed' (no arm
        may move), 'owned' (a temporary: every arm takes every field that is
        not Copy)."""
        n = len(en.variants)
        order = list(range(n))
        self.rng.shuffle(order)
        plan = []
        use_wild = self.chance(0.35)
        covered = []
        for k in order:
            fts = en.variants[k][1]
            if use_wild and covered and self.chance(0.4):
                continue
            moves_ok = mode == 'movable' and self.chance(0.6)
            takes = mode == 'owned' or moves_ok
            if mode in ('fixed',) or (mode == 'movable' and not takes):
                # bind only Copy fields
                bs = [(self.chance(0.2), self.binding_name()) if is_copy(ft) and self.chance(0.6) else (False, None)
                      for ft in fts]
            else:
                bs = [(self.chance(0.2), self.binding_name()) if (not is_copy(ft) or self.chance(0.6))
                      else (False, None) for ft in fts]
            # names distinct within the pattern
            seen = set()
            bs2 = []
            for m, x in bs:
                if x is not None and x in seen:
                    x = None
                    m = False
                if x is not None:
                    seen.add(x)
                bs2.append((m if x is not None else False, x))
            bs = bs2
            if not takes and any(x is not None and not is_copy(ft) for (m, x), ft in zip(bs, fts)):
                bs = [(m, x) if is_copy(ft) else (False, None) for (m, x), ft in zip(bs, fts)]
            if takes and any(x is None and not is_copy(ft) for (m, x), ft in zip(bs, fts)):
                # an arm that moves has to bind every field that is not Copy
                if mode == 'owned':
                    bs2 = []
                    for (m, x), ft in zip(bs, fts):
                        if x is None and not is_copy(ft):
                            m, x = False, self.unique_name(bs + bs2)
                        bs2.append((m, x))
                    bs = bs2
                else:
                    bs = [(m, x) if is_copy(ft) else (False, None) for (m, x), ft in zip(bs, fts)]
            moves = any(x is not None and not is_copy(ft) for (m, x), ft in zip(bs, fts))
            plan.append((k, bs, moves))
            covered.append(k)
        if use_wild and len(covered) < n:
            wild_ok = True
            if mode == 'owned':
                wild_ok = all(all(is_copy(ft) for ft in en.variants[k][1]) for k in range(n) if k not in covered)
            if wild_ok:
                plan.append((None, [], False))
                return plan
        # cover every variant
        for k in order:
            if k not in covered:
                fts = en.variants[k][1]
                if mode == 'owned':
                    bs = [(False, self.unique_name([])) if not is_copy(ft) else (False, None) for ft in fts]
                    seen = set()
                    bs2 = []
                    for m, x in bs:
                        if x in seen:
                            x = x + '_%d' % len(bs2)
                        if x is not None:
                            seen.add(x)
                        bs2.append((m, x))
                    bs = bs2
                    plan.append((k, bs, any(x is not None and not is_copy(ft) for (_, x), ft in zip(bs, fts))))
                else:
                    plan.append((k, [(False, None)] * len(fts), False))
        if mode != 'owned' and self.chance(0.15) and len(plan) < n + 1:
            plan.append((None, [], False))      # a `_` that is never reached
        # wild must be last: if there is a `_` before the end, cut after it
        for i, (k, _, _) in enumerate(plan):
            if k is None:
                return plan[:i + 1]
        return plan

    def unique_name(self, bs):
        taken = {x for _, x in bs if x is not None}
        for _ in range(20):
            x = self.binding_name()
            if x not in taken:
                return x
        return 'zq%d' % self.fresh_tag()

    def binding_name(self):
        vis = [v for v in self.visible() if not v.is_self and not v.counter and not self.in_loop_L(v)
               and not v.frozen and not v.locked]
        if vis and self.chance(0.2):
            self.stats['shadow'] += 1
            return self.pick(vis).name
        return self.pick(VAR_NAMES)

    def gen_arms(self, en, scrut_e, plan, scrut_var, t, known, d, need):
        before = self.snapshot()
        arms = []
        snaps = []
        must = self.rng.randrange(len(plan)) if need else -1
        any_moves = any(m for _, _, m in plan)
        if any_moves:
            self.stats['match_moves'] += 1
            if not all(m for _, _, m in plan):
                self.stats['match_mixed'] += 1
        known_now = known
        for i, (k, bs, moves) in enumerate(plan):
            self.restore(before)
            mark = len(self.env)
            if k is None:
                pat = N('pwild')
            else:
                vn, fts = en.variants[k]
                if moves and scrut_var is not None:
                    self.move_var(scrut_var)
                for (m, x), ft in zip(bs, fts):
                    if x is not None:
                        self.env.append(Var(x, ft, m))
                        if not is_copy(ft):
                            self.stats['pattern_drops'] += 1
                pat = N('pvariant', en.name, vn, list(bs))
            if self.chance(0.4):
                body = N('block', self.block(t, known_now, d - 1, self.rng.randint(0, 2), need=(i == must),
                                             may_exit=True))
            else:
                body = self.expr(t, known_now, d - 1, need=(i == must))
            del self.env[mark:]
            s = self.snapshot()
            snaps.append(s)
            if not s[1]:
                known_now = True
            arms.append([pat, body])
        self.merge(snaps, before)
        return N('match', scrut_e, arms)

    def int_match(self, t, known, d, need=True):
        it = I(self.int_ty())
        self.stats['match_int'] += 1
        sc = self.expr(it, False, d - 1)
        if sc.k in ('if', 'match', 'block'):
            sc.paren = True
        lo, hi = RANGE[it[1]]
        vals = set()
        for _ in range(self.rng.randint(1, 4)):
            v = self.pick([0, 1, 2, 3, -1, -2, 7, 10, hi, lo])
            if lo <= v <= hi:
                vals.add(v)
        vals = list(vals)
        self.rng.shuffle(vals)
        before = self.snapshot()
        arms, snaps = [], []
        must = self.rng.randrange(len(vals) + 1) if need else -1
        known_now = known
        for i, v in enumerate(vals + [None]):
            self.restore(before)
            pat = N('pwild') if v is None else N('pint', v < 0, abs(v))
            body = self.expr(t, known_now, d - 1, need=(i == must))
            s = self.snapshot()
            snaps.append(s)
            if not s[1]:
                known_now = True
            arms.append([pat, body])
        self.merge(snaps, before)
        return N('match', sc, arms)

    def iflet_expr(self, t, known, d, need=True):
        """`if let P = s { .. } else { .. }`, a match with two arms."""
        opts = self.scrut_options()
        if opts and self.chance(0.6):
            _, p, pt, v, movable, unbox = self.pick(opts)
            en = self.def_of(pt)
            mode = 'movable' if movable else 'fixed'
            scrut_var = v
        else:
            ens = [e for e in self.enums if self.can_construct(e.name)]
            if not ens:
                return self.if_expr(t, known, d, need)
            en = self.pick(ens)
            mode = 'owned'
            scrut_var = None
        # decide the pattern before generating anything
        plan = self.plan_arms(en, mode)
        first = [x for x in plan if x[0] is not None]
        if not first:
            return self.if_expr(t, known, d, need)
        k, bs, moves = first[0]
        # the `_` arm covers the rest
        if mode == 'owned':
            if not all(all(is_copy(ft) for ft in en.variants[j][1]) for j in range(len(en.variants)) if j != k):
                return self.if_expr(t, known, d, need)
        self.stats['if_let'] += 1
        if mode == 'owned':
            scrut_e = self.expr(en.self_ty(), False, d - 1)
            if scrut_e.k in ('if', 'match', 'block'):
                scrut_e.paren = True
        else:
            scrut_e = N('place', p)
        before = self.snapshot()
        must = self.rng.randint(0, 1) if need else -1
        mark = len(self.env)
        vn, fts = en.variants[k]
        if moves and scrut_var is not None:
            self.move_var(scrut_var)
        for (m, x), ft in zip(bs, fts):
            if x is not None:
                self.env.append(Var(x, ft, m))
        tb = self.block(t, known, d - 1, self.rng.randint(0, 2), need=(must == 0), may_exit=True)
        del self.env[mark:]
        s1 = self.snapshot()
        self.restore(before)
        known2 = known or not s1[1]
        if t == T_UNIT and self.chance(0.4) and must != 1:
            eb = None
            s2 = self.snapshot()
        else:
            eb = self.block(t, known2, d - 1, self.rng.randint(0, 2), need=(must == 1), may_exit=True)
            s2 = self.snapshot()
        self.merge([s1, s2], before)
        return N('iflet', N('pvariant', en.name, vn, list(bs)), scrut_e, tb, eb)

    # ------------------------------------------------------------- statements
    def block(self, t, known, d, n, tail=True, need=True, may_exit=False):
        """A block of n statements and a tail of type t. need: the block itself
        must have type t (no `never` from a statement that does not finish)."""
        mark = len(self.env)
        b = Block()
        for _ in range(n):
            self.record_hole(b)
            b.stmts.append(self.stmt(d))
        if may_exit and not self.dead and self.chance(0.12):
            st = self.exit_stmt(d)
            if st is not None:
                self.record_hole(b)
                b.stmts.append(st)
                if self.chance(0.5):
                    self.stats['dead_code'] += 1
                    self.record_hole(b)
                    b.stmts.append(self.stmt(max(d - 1, 0)))
        self.record_hole(b)
        if t != T_UNIT or tail:
            b.tail = self.expr(t, known, d, need=need)
        elif self.dead and need:
            b.tail = N('unit')
        del self.env[mark:]
        return b

    def record_hole(self, b):
        vis = [(v.name, v.ty, v.mut, v.init, v.is_self, v.counter) for v in self.visible()]
        L = tuple(v.name for v in self.loop_frame.L) if self.loop_frame is not None else ()
        self.holes.append(Hole(b, len(b.stmts), vis, self.cur_fn, self.in_drop, 0,
                               in_loop=self.loop_frame is not None,
                               ret=self.cur_ret if self.ret_ok else None, loop_vars=L, dead=self.dead))

    def new_name(self, shadow_ok=True):
        vis = [v for v in self.visible() if not v.is_self and not v.counter and not self.in_loop_L(v)
               and not v.frozen and not v.locked]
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

    def counter_name(self, base='ct'):
        self.counters += 1
        return '%s%d' % (base, self.counters)

    def let_stmt(self, d, ty=None):
        t = ty if ty is not None else self.rand_ty(0.6)
        annotate = self.chance(0.45)
        if not annotate and t == T_UNIT:
            annotate = self.chance(0.5)
        movable = self.movable(t)
        if movable and not is_copy(t) and self.chance(0.3):
            v = self.pick(movable)
            self.move_var(v)
            if self.frames:
                self.stats['move_in_loop'] += 1
            e = N('place', N('var', v.name))
        else:
            e = self.expr(t, annotate, d, need=not annotate)
        mut = self.chance(0.65 if not is_copy(t) else 0.4)
        name = self.new_name()
        self.env.append(Var(name, t, mut))
        return N('let', mut, name, t if annotate else None, e)

    def assign_targets(self):
        """(var, place, type) for every place that may be assigned here."""
        out = []
        for v in self.visible():
            if not v.mut or v.counter or v.frozen:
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
            e = self.expr(t, True, d, need=False)
            self.assign_var(v)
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

    def op_assign_stmt(self, d):
        """`p op= e` on an integer place; e may change p first."""
        targets = [(v, p, t) for v, p, t in self.assign_targets() if t[0] == 'int' and v.init]
        if not targets:
            return None
        v, p, t = self.pick(targets)
        op = self.wpick([(5, '+'), (3, '-'), (1.5, '*'), (1, '/'), (1, '%')])
        self.stats['op_assign'] += 1
        was = v.locked
        v.locked = True
        if self.chance(0.25):
            # the right side assigns the target first
            self.stats['op_assign_changes'] += 1
            val = self.int_lit(t[1], True, self.rng.randint(1, 20) if t[1] not in SIGNED else self.rng.randint(-5, 20))
            rhs_v = self.rng.randint(1, 3)
            e = N('block', Block([N('expr', N('assign', p, val), True)], N('int', False, rhs_v, None)))
        elif op in ('/', '%'):
            vv = self.int_value(t[1])
            e = self.int_lit(t[1], True, vv if vv != 0 else self.rng.randint(1, 5))
        elif op == '*':
            e = self.int_lit(t[1], True, self.rng.randint(0, 3))
        else:
            e = self.expr(t, True, max(d - 1, 0))
        v.locked = was
        return N('expr', N('opassign', op, p, e), True)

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
        self.move_var(v)
        if self.frames:
            self.stats['move_in_loop'] += 1
        e = N('place', N('var', v.name))
        fns = [f for f in self.callable() if any(pt == v.ty for _, _, pt in f.params)]
        c = self.wpick([(3, 'let'), (2 if fns else 0, 'call'), (1, 'stmt'), (1, 'box')])
        if c == 'let':
            name = self.new_name(shadow_ok=False)
            self.env.append(Var(name, v.ty, False))
            return N('let', False, name, None, e)
        if c == 'call':
            f = self.pick(fns)
            v.init, v.dmoved = True, False      # moved below, as an argument
            args = []
            used = False
            cc = self.operand()
            if f is self.cur_fn:
                self.rec_budget -= 1
                args.append(N('bin', '-', N('place', N('var', f.params[0][1])), N('int', False, 1, None)))
                ps = f.params[1:]
            else:
                self.add_cost(f.cost)
                ps = f.params
                if f.rec:
                    args.append(N('int', False, self.rng.randint(0, MAXN), None))
                    ps = f.params[1:]
            for _, _, pt in ps:
                if not used and pt == v.ty and v.init:
                    self.move_var(v)
                    used = True
                    args.append(N('place', N('var', v.name)))
                else:
                    args.append(self.expr(pt, True, d - 1))
            self.set_ctl(cc)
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
        exit_side = self.rng.randint(0, 1) if self.chance(0.3) else -1
        for i in range(2):
            self.restore(before)
            mark = len(self.env)
            b = Block()
            n = self.rng.randint(0, 3)
            pos = self.rng.randint(0, n)
            for j in range(n + 1):
                if (target is not None and i == side and j == pos and target.init
                        and target in self.visible() and not self.dead):
                    self.record_hole(b)
                    b.stmts.append(self.consume_stmt(target, d - 1))
                if j < n:
                    self.record_hole(b)
                    b.stmts.append(self.stmt(d - 1))
            if i == exit_side and not self.dead:
                st = self.exit_stmt(d - 1)
                if st is not None:
                    self.record_hole(b)
                    b.stmts.append(st)
            self.record_hole(b)
            del self.env[mark:]
            blocks.append(b)
            snaps.append(self.snapshot())
        self.merge(snaps, before)
        if not blocks[1].stmts and self.chance(0.7):
            return N('expr', N('if', c, blocks[0], None), self.chance(0.2))
        return N('expr', N('if', c, blocks[0], blocks[1]), self.chance(0.2))

    def exit_stmt(self, d):
        """`break;`, `continue;` or `return e;`, maybe after moving something."""
        opts = []
        fr = self.loop_frame
        if fr is not None:
            opts.append((3, 'break'))
            if fr.cont_ok:
                opts.append((2, 'continue'))
        if self.ret_ok and self.cur_ret is not None and self.ty_ok(self.cur_ret):
            opts.append((2, 'return'))
        if not opts:
            return None
        k = self.wpick(opts)
        stmts = []
        if any(not is_copy(v.ty) and v.init for v in self.env):
            self.stats['exit_with_drops'] += 1
        if k in ('break', 'return'):
            # moving something right before leaving: fine even for a variable
            # the loop needs, since this round does not end normally
            outer = self.frames[:self.frames.index(fr)] if k == 'break' else []
            cands = [v for v in self.visible() if v.init and not is_copy(v.ty) and not v.is_self
                     and not v.locked and not v.frozen and not v.counter
                     and (v.mut or not any(v in f.L for f in outer))]
            if cands and self.chance(0.3):
                v = self.pick(cands)
                self.move_var(v)
                name = self.new_name(shadow_ok=False)
                stmts.append(N('let', False, name, None, N('place', N('var', v.name))))
                self.stats['move_in_loop'] += bool(self.frames)
        if k == 'continue':
            fix = self.reinit_stmts(fr)
            if fix is None:
                k = 'break'
            else:
                stmts += fix
        node = self.exit_node(k)
        if not stmts:
            return N('expr', node, True)
        stmts.append(N('expr', node, True))
        return N('expr', N('block', Block(stmts)), False)

    def reinit_stmts(self, fr):
        """Assign again every variable the loop needs that was moved. None if
        one of them cannot be assigned."""
        out = []
        for v in fr.L:
            if (not v.dmoved) if self.dead else v.init:
                continue
            if not v.mut or v.frozen or self.find(v.name) is not v:
                return None
            out.append(N('expr', N('assign', N('var', v.name), self.fresh_value(v.ty)), True))
            self.assign_var(v)
            self.stats['reassign_moved'] += 1
        return out

    def stmt(self, d):
        d = max(d, 0)
        has_targets = bool(self.assign_targets())
        moved_mut = any(not v.init and v.mut and not v.is_self for v in self.visible())
        droppable = bool(self.movable())
        loops_ok = d > 0 and len(self.frames) < MAX_LOOP_NEST and self.cost_ok()
        has_int_target = any(t[0] == 'int' and v.init for v, _, t in self.assign_targets()) if has_targets else False
        c = self.wpick([(6, 'let'), (5 if has_targets else 0, 'assign'),
                        (4 if moved_mut else 0, 'assign'),
                        (4, 'print'), (3 if self.callable() else 0, 'call'),
                        (4 if d > 0 else 0, 'if'), (1 if d > 0 else 0, 'block'),
                        (1 if droppable else 0, 'drop'), (0.6, 'tmp'),
                        (2.5 if has_int_target else 0, 'opassign'),
                        (2.5 if d > 0 and self.enums else 0, 'match'),
                        (1 if d > 0 and self.enums else 0, 'iflet'),
                        (2.5 if loops_ok else 0, 'loop'),
                        (1 if (self.loop_frame is not None or self.ret_ok) and not self.dead else 0, 'exit')])
        if c == 'let':
            return self.let_stmt(d)
        if c == 'assign':
            st = self.assign_stmt(d)
            if st is not None:
                return st
            return self.let_stmt(d)
        if c == 'opassign':
            st = self.op_assign_stmt(d)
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
                                                      tail=False, need=False, may_exit=True)), self.chance(0.3))
            return N('expr', N('block', self.block(t, False, d - 1, self.rng.randint(1, 3), need=False,
                                                  may_exit=True)), True)
        if c == 'drop':
            v = self.pick(self.movable())
            return self.consume_stmt(v, d)
        if c == 'match':
            t = T_UNIT if self.chance(0.6) else self.rand_ty()
            e = self.match_expr(t, t == T_UNIT, d, need=False)
            if t == T_UNIT and e.k == 'match':
                return N('expr', e, self.chance(0.3))
            return N('expr', e, True)
        if c == 'iflet':
            e = self.iflet_expr(T_UNIT, True, d, need=False)
            return N('expr', e, self.chance(0.3))
        if c == 'loop':
            st = self.loop_stmt(d)
            if st is not None:
                return st
            return self.let_stmt(d)
        if c == 'exit':
            st = self.exit_stmt(d)
            if st is not None:
                self.stats['dead_code'] += 1
                return st
            return self.let_stmt(d)
        # a temporary that is dropped at the end of the statement
        t = self.rand_ty(1.0)
        return N('expr', self.expr(t, False, d), True)

    def cost_ok(self):
        return self.body_cost + self.mult * (MAX_ROUNDS + 1) <= self.cost_limit * 4

    # ------------------------------------------------------------- loops
    def loop_stmt(self, d, acc=None):
        """`loop`, `while`, `for` or `while let`, ending after a few rounds."""
        lists = [e for e in self.enums if e.kind == 'list' and self.can_construct(e.name)]
        kind = self.wpick([(3, 'loop'), (3, 'while'), (4, 'for'), (2.5 if lists else 0, 'whilelet'),
                           (1 if self.enums else 0, 'whilelet_count')])
        if kind == 'whilelet':
            return self.while_let_list(d, self.pick(lists), acc)
        if kind == 'whilelet_count':
            st = self.while_let_count(d, acc)
            if st is not None:
                return st
            kind = 'while'
        if kind == 'for':
            return self.for_loop(d, acc)
        self.stats[kind] += 1
        rounds = self.rng.randint(0, MAX_ROUNDS)
        pre = []
        # a counter that goes up first thing in every round
        ct = self.counter_name()
        cty = self.pick(['i32', 'u8', 'i64', 'u64'])
        cv = Var(ct, I(cty), True, counter=True)
        pre.append(N('let', True, ct, I(cty) if self.chance(0.5) else None,
                     N('int', False, 0, None if self.chance(0.5) else cty)))
        if pre[-1].a[2] is None and pre[-1].a[3].a[2] is None:
            cty = 'i32'
            cv.ty = I('i32')
        self.env.append(cv)
        cond = None
        if kind == 'while':
            cond = N('bin', '<', N('place', N('var', ct)), N('int', False, rounds, None))
            if self.chance(0.3):
                # evaluated every round: it moves nothing and leaves no loop
                c2 = self.frozen_expr(T_BOOL, 1)
                if c2.k in rsast.BLOCKLIKE:
                    c2.paren = True
                cond = N('bin', '&&', cond, c2)
        head = [N('expr', N('opassign', '+', N('var', ct), N('int', False, 1, None)), True)]
        if kind == 'loop':
            check = N('expr', N('if', N('bin', '>', N('place', N('var', ct)), N('int', False, rounds, None)),
                                Block([N('expr', N('break'), True)]), None), False)
            head = head + [check] if self.chance(0.5) else [N('expr', N('if', N('bin', '>=', N('place', N('var', ct)),
                                                                              N('int', False, rounds, None)),
                                                                     Block([N('expr', N('break'), True)]), None),
                                                            False)] + head
        loop = self.loop_body(kind, d, cond, head, rounds, acc)
        self.env.remove(cv)
        return N('expr', N('block', Block(pre + [loop])), False) if self.chance(0.3) else \
            self.wrap_pre(pre, loop, cv)

    def frozen_expr(self, t, d, make=None):
        """An expression that is evaluated every round: it moves and assigns
        no variable from outside and leaves no loop."""
        c = self.save_ctl()
        self.loop_frame = None
        self.ret_ok = False
        was = [(v, v.frozen) for v in self.env]
        for v in self.env:
            v.frozen = True
        e = make() if make is not None else self.expr(t, True, d)
        for v, l in was:
            v.frozen = l
        self.set_ctl(c)
        return e

    def wrap_pre(self, pre, loop, cv):
        # the counter's `let` stays in the current block: return a block-free
        # sequence by nesting it in a block (the counter is not used after)
        return N('expr', N('block', Block(pre + [loop])), False)

    def loop_body(self, kind, d, cond, head, rounds, acc, pattern=None, scrut=None, extra_head=None,
                  frozen=(), locked=()):
        """Generate the loop statement itself, with the move bookkeeping."""
        entry = self.snapshot()
        L = [v for v in self.env if (not v.dmoved if self.dead else v.init)]
        # some variables are left out of L on purpose: the body assigns them before use
        out = []
        for v in L:
            if not is_copy(v.ty) and v.mut and v.init and not v.frozen and not v.counter and self.chance(0.1) \
                    and self.find(v.name) is v and v not in frozen:
                out.append(v)
        L = [v for v in L if v not in out]
        fr = Frame(kind, L, rounds)
        for v in out:
            v.init = False
        saved_ctl = self.save_ctl()
        self.frames.append(fr)
        old_mult = self.mult
        self.mult = self.mult * (rounds + 1)
        cond_snap = None
        if cond is not None:
            # the condition: no break/continue (E0590), return is fine
            self.loop_frame = None
            cond_snap = self.snapshot()
        self.loop_frame = fr
        for v in frozen:
            v.frozen = True
        for v in locked:
            v.locked = True
        b = Block(list(head))
        mark = len(self.env)
        if extra_head is not None:
            extra_head(b)
        n = self.rng.randint(1, 4)
        for _ in range(n):
            self.record_hole(b)
            b.stmts.append(self.stmt(d - 1))
        if acc is not None and acc.init and not self.dead:
            self.record_hole(b)
            b.stmts.append(N('expr', N('opassign', self.pick(['+', '-']) if acc.ty[1] in SIGNED else '+',
                                       N('var', acc.name), self.int_lit(acc.ty[1], True, self.rng.randint(0, 3))),
                              True))
        if self.chance(0.25) and not self.dead:
            st = self.exit_stmt(d - 1)
            if st is not None:
                self.record_hole(b)
                b.stmts.append(st)
        for v in locked:
            v.locked = False
        # also in dead code: the spec checks it (milestone-2.md item 7)
        fix = self.reinit_stmts(fr)
        if fix is None:
            raise AssertionError('a variable the loop needs cannot be assigned again')
        b.stmts += fix
        self.record_hole(b)
        del self.env[mark:]
        for v in frozen:
            v.frozen = False
        self.frames.pop()
        self.mult = old_mult
        self.set_ctl(saved_ctl)
        # after the loop: every break, and the exit when the condition fails
        exits = list(fr.breaks)
        if kind in ('while', 'for_body', 'whilelet', 'loop'):
            # the round starts with L
            exits.append(self.round_start(entry, L))
        self.restore(entry)
        if exits:
            self.join(exits)
        else:
            for v in self.env:
                v.init = v.init and v in L
            self.diverge()
        if kind == 'loop':
            return N('expr', N('loop', b), False)
        if kind == 'while':
            return N('expr', N('while', cond, b), False)
        if kind == 'whilelet':
            return N('expr', N('whilelet', pattern, scrut, b), False)
        return b

    def for_loop(self, d, acc):
        t = self.wpick([(5, 'i32'), (2, 'u8'), (2, 'i64'), (1, 'u64')])
        r = self.rng.random()
        if r < 0.15:
            # at the edge of the type
            self.stats['range_edge'] += 1
            lo, hi = RANGE[t]
            if self.chance(0.5):
                a, b = hi - self.rng.randint(0, 4), hi
            else:
                a, b = lo, lo + self.rng.randint(0, 4)
            lo_e = N('int', a < 0, abs(a), None if self.chance(0.6) else t)
            hi_e = N('int', b < 0, abs(b), t)
            if a < 0 and lo_e.a[2] is None:
                pass
        elif r < 0.35:
            # empty or backwards
            a = self.rng.randint(0, 5)
            b = a - self.rng.randint(0, 3)
            if t not in SIGNED:
                b = max(b, 0)
            lo_e = N('int', a < 0, abs(a), None)
            hi_e = N('int', b < 0, abs(b), t if self.chance(0.6) else None)
            if hi_e.a[2] is None:
                t = 'i32'
        elif r < 0.6:
            # bounds with side effects: (e % k)
            self.stats['range_effects'] += 1
            cc = self.operand()
            k = self.rng.randint(2, 5)
            lo_e = self.side_bound(t, k, d, known=False)
            hi_e = self.side_bound(t, k, d, known=True)
            self.set_ctl(cc)
        else:
            a = self.rng.randint(0, 3)
            b = a + self.rng.randint(0, MAX_ROUNDS)
            lo_e = N('int', False, a, None)
            hi_e = N('int', False, b, t if self.chance(0.5) else None)
            if hi_e.a[2] is None:
                t = 'i32'
        rounds = MAX_ROUNDS + 2
        x = self.new_name(shadow_ok=True) if self.chance(0.85) else None
        mut = x is not None and self.chance(0.3)
        self.stats['for'] += 1
        mark = len(self.env)

        def extra(b):
            if x is not None:
                self.env.append(Var(x, I(t), mut))
                if mut and self.chance(0.4):
                    b.stmts.append(N('expr', N('opassign', '+', N('var', x), N('int', False, 1, None)), True))
        body = self.loop_body('for_body', d, None, [], rounds, acc, extra_head=extra)
        del self.env[mark:]
        return N('expr', N('for', mut, x, lo_e, hi_e, body), False)

    def side_bound(self, t, k, d, known):
        """`(e % k)` with an e that may print or call: a short range."""
        if self.chance(0.4):
            v = self.rng.randint(0, 9)
            e = N('block', Block([N('expr', N('print', N('int', False, self.fresh_tag() % 1000, None)), True)],
                                 N('int', False, v, None if known else t)))
        else:
            e = self.expr(I(t), known, min(d, 2))
        return N('bin', '%', e, N('int', False, k, None))

    def while_let_list(self, d, en, acc):
        """`while let L::Cons(x, next) = cur { cur = *next; .. }` over a list."""
        self.stats['while_let'] += 1
        self.stats['list'] += 1
        cons = [k for k in range(len(en.variants)) if en.recursive(k)][0]
        vn, fts = en.variants[cons]
        name = self.counter_name('cur')
        pre = [N('let', True, name, en.self_ty() if self.chance(0.5) else None, self.list_value(en, d))]
        cur = Var(name, en.self_ty(), True, counter=True)
        self.env.append(cur)
        bs = []
        nxt = None
        taken = set()
        for ft in fts:
            if mentions(ft, en.name) and nxt is None:
                nxt = self.counter_name('nx')
                bs.append((False, nxt))
            elif not is_copy(ft) or self.chance(0.7):
                x = self.unique_name([(False, y) for y in taken])
                while x in taken or x == nxt:
                    x = x + '_'
                taken.add(x)
                bs.append((self.chance(0.2), x))
            else:
                bs.append((False, None))
        pat = N('pvariant', en.name, vn, bs)
        advance_first = self.chance(0.7)
        before = self.snapshot()

        def extra(b):
            # the pattern moves cur: bind the fields
            self.move_var(cur)
            for (m, x), ft in zip(bs, fts):
                if x is not None:
                    self.env.append(Var(x, ft, m, counter=(x == nxt)))
            nv = self.find(nxt)
            if advance_first:
                b.stmts.append(N('expr', N('assign', N('var', name), N('place', N('deref', N('var', nxt)))), True))
                self.assign_var(cur)
                self.move_var(nv)
                cur.frozen = True
            else:
                nv.locked = True
                cur.frozen = True
                adv.append((name, nxt))
        adv = []
        fr_cont = advance_first
        loop = self.loop_body_wl(d, pat, N('place', N('var', name)), extra, fr_cont, acc, cur, adv)
        self.env.remove(cur)
        return N('expr', N('block', Block(pre + [loop])), False)

    def loop_body_wl(self, d, pat, scrut, extra, cont_ok, acc, cur, adv=()):
        """adv: filled by extra() with (cur, next) if the body ends with `cur = *next`."""
        entry = self.snapshot()
        L = [v for v in self.env if (not v.dmoved if self.dead else v.init)]
        fr = Frame('whilelet', L, MAX_ROUNDS * 3)
        fr.cont_ok = cont_ok
        saved_ctl = self.save_ctl()
        self.frames.append(fr)
        old_mult = self.mult
        self.mult = self.mult * (MAX_ROUNDS * 2)
        self.loop_frame = fr
        b = Block()
        mark = len(self.env)
        extra(b)
        for _ in range(self.rng.randint(1, 3)):
            self.record_hole(b)
            b.stmts.append(self.stmt(d - 1))
        if acc is not None and acc.init and not self.dead:
            b.stmts.append(N('expr', N('opassign', '+', N('var', acc.name), N('int', False, 1, None)), True))
        if self.chance(0.2) and not self.dead:
            st = self.exit_stmt(d - 1)
            if st is not None:
                b.stmts.append(st)
        for name, nxt in adv:
            nv = self.find(nxt)
            assert nv is not None and nv.init and not nv.dmoved
            nv.locked = False
            b.stmts.append(N('expr', N('assign', N('var', name), N('place', N('deref', N('var', nxt)))), True))
            self.assign_var(cur)
            self.move_var(nv)
        if True:
            fix = self.reinit_stmts(fr)
            if fix is None:
                raise AssertionError('a variable the loop needs cannot be assigned again')
            b.stmts += fix
        self.record_hole(b)
        del self.env[mark:]
        cur.frozen = False
        self.frames.pop()
        self.mult = old_mult
        self.set_ctl(saved_ctl)
        exits = list(fr.breaks) + [self.round_start(entry, L)]
        self.restore(entry)
        self.join(exits)
        return N('expr', N('whilelet', pat, scrut, b), False)

    def while_let_count(self, d, acc):
        """`while let E::V(..) = if ct < n { E::V(..) } else { E::W } { ct += 1; .. }`."""
        cands = []
        for en in self.enums:
            if not self.can_construct(en.name):
                continue
            plain = [k for k in range(len(en.variants)) if all(is_copy(ft) for ft in en.variants[k][1])]
            for k in range(len(en.variants)):
                others = [j for j in range(len(en.variants)) if j != k]
                if others and all(j in plain for j in others) and all(self.ty_ok(ft) for ft in en.variants[k][1]):
                    cands.append((en, k))
        if not cands:
            return None
        en, k = self.pick(cands)
        stop = self.pick([j for j in range(len(en.variants)) if j != k])
        self.stats['while_let'] += 1
        rounds = self.rng.randint(0, MAX_ROUNDS)
        ct = self.counter_name()
        cv = Var(ct, I('i32'), True, counter=True)
        pre = [N('let', True, ct, None, N('int', False, 0, None))]
        self.env.append(cv)
        go = self.frozen_expr(None, 2, lambda: self.variant_lit(en.self_ty(), 2, k))
        scrut = N('if', N('bin', '<', N('place', N('var', ct)), N('int', False, rounds, None)),
                  Block([], go), Block([], self.fresh_value_variant(en, stop)))
        vn, fts = en.variants[k]
        bs = []
        taken = set()
        for ft in fts:
            if not is_copy(ft) or self.chance(0.6):
                x = self.unique_name([(False, y) for y in taken])
                while x in taken:
                    x = x + '_'
                taken.add(x)
                bs.append((self.chance(0.2), x))
            else:
                bs.append((False, None))
        pat = N('pvariant', en.name, vn, bs)

        def extra(b):
            for (m, x), ft in zip(bs, fts):
                if x is not None:
                    self.env.append(Var(x, ft, m))
            b.stmts.append(N('expr', N('opassign', '+', N('var', ct), N('int', False, 1, None)), True))
        loop = self.loop_body_wl(d, pat, scrut, extra, True, acc, cv)
        self.env.remove(cv)
        return N('expr', N('block', Block(pre + [loop])), False)

    def fresh_value_variant(self, en, k):
        vn, fts = en.variants[k]
        return N('variant', en.name, vn, [self.fresh_value(ft) for ft in fts])

    def list_value(self, en, d):
        """A list of a few elements, written out or built by a function."""
        builders = [f for f in self.callable(en.self_ty()) if f.special and f.special[0] == 'list_build']
        if builders and self.chance(0.6):
            f = self.pick(builders)
            self.add_cost(f.cost)
            return N('call', f.name, [N('int', False, self.rng.randint(0, MAXN), None)])
        n = self.rng.randint(0, 3)
        nil = en.base_variants()[0]
        cons = [k for k in range(len(en.variants)) if en.recursive(k)][0]
        vn, fts = en.variants[cons]
        # generated in the order they run: the outermost cell first
        cells = []
        cc = self.operand()
        for _ in range(n):
            cells.append([None if mentions(ft, en.name) else self.expr(ft, True, min(d, 1)) for ft in fts])
        self.set_ctl(cc)
        e = N('variant', en.name, en.variants[nil][0], [self.fresh_value(ft) for ft in en.variants[nil][1]])
        if mentions(fts[0], en.name):
            cells.reverse()     # `Cons(Box::new(rest), x)` runs the innermost cell first
        for args in reversed(cells):
            e = N('variant', en.name, vn, [N('box', e) if a is None else a for a in args])
        return e

    # ------------------------------------------------------------- items
    def gen_types(self):
        n = self.rng.randint(2, 5)
        snames = self.rng.sample(STRUCT_NAMES, n)
        enames = self.rng.sample(ENUM_NAMES, n)
        si = ei = 0
        kinds = ['struct'] + [self.wpick([(5, 'struct'), (4, 'enum')]) for _ in range(n - 1)]
        if 'enum' not in kinds and self.chance(0.8):
            kinds[-1] = 'enum'
        for didx, kind in enumerate(kinds):
            if kind == 'struct':
                self.gen_struct(si, didx, snames[si])
                si += 1
            else:
                self.gen_enum(ei, didx, enames[ei])
                ei += 1

    def field_ty(self, prev):
        opts = [(3, 'int'), (1, 'bool'), (0.15, 'unit')]
        if prev:
            opts += [(3, 'named'), (1.5, 'box')]
        else:
            opts += [(0.7, 'boxint')]
        k = self.wpick(opts)
        if k == 'int':
            return I(self.int_ty())
        if k == 'bool':
            return T_BOOL
        if k == 'unit':
            return T_UNIT
        if k == 'boxint':
            return ('box', I(self.int_ty()))
        if k == 'named':
            return ('named', self.pick(prev).name)
        inner = self.wpick([(4, ('named', self.pick(prev).name)), (1, I(self.int_ty())),
                            (0.5, ('box', ('named', self.pick(prev).name)))])
        return ('box', inner)

    def gen_struct(self, i, didx, name):
        nf = self.rng.randint(1, 4)
        fnames = self.rng.sample(FIELD_NAMES, nf)
        fields = []
        for j, f in enumerate(fnames):
            if j == 0:
                t = I(self.wpick([(5, 'i32'), (1, 'u8'), (1, 'i64'), (1, 'u64')]))
            else:
                t = self.field_ty(list(self.defs))
            fields.append((f, t))
        st = Struct(i, didx, name, fields, self.chance(0.75))
        self.structs.append(st)
        self.defs.append(st)

    def gen_enum(self, i, didx, name):
        prev = list(self.defs)
        self_t = ('named', name)
        kind = self.wpick([(5, 'plain'), (3, 'list'), (1.5, 'tree')])
        if kind == 'list':
            nil, cons = self.pick(LIST_NAMES)
            elem = self.field_ty(prev)
            fts = [elem, ('box', self_t)] if self.chance(0.8) else [('box', self_t), elem]
            variants = [(nil, []), (cons, fts)]
            if self.chance(0.4):
                variants.reverse()
            self.stats['list'] += 1
        elif kind == 'tree':
            leaf, node = self.pick(TREE_NAMES)
            mid = self.field_ty(prev) if self.chance(0.4) else I(self.int_ty())
            variants = [(leaf, []), (node, [('box', self_t), mid, ('box', self_t)])]
            if self.chance(0.3):
                variants[0] = (leaf, [I(self.int_ty())])
            self.stats['tree'] += 1
        else:
            nv = self.rng.randint(1, 4)
            vnames = self.rng.sample(VARIANT_NAMES, nv)
            variants = []
            for vn in vnames:
                if self.chance(0.3):
                    variants.append((vn, []))
                else:
                    variants.append((vn, [self.field_ty(prev) for _ in range(self.rng.randint(1, 3))]))
        en = Enum(i, didx, name, variants, kind)
        self.enums.append(en)
        self.defs.append(en)

    def gen_drop(self, st):
        self.in_drop = st.idx
        self.in_drop_didx = st.didx
        self.env = [Var('self', ('named', st.name), True, is_self=True)]
        self.cur_fn = None
        self.cur_ret = T_UNIT
        self.ret_ok = True
        self.loop_frame = None
        self.dead = False
        b = Block()
        if self.chance(0.92):
            b.stmts.append(N('expr', N('print', N('int', True, MARK_BASE + st.idx, None)), True))
        first = st.fields[0][0]
        b.stmts.append(N('expr', N('print', N('place', N('field', N('var', 'self'), first))), True))
        n = self.rng.randint(0, 3)
        for _ in range(n):
            c = self.wpick([(3, 'print'), (2, 'assigncopy'), (2, 'assigndrop'), (1, 'stmt'), (1, 'ret')])
            if c == 'ret' and not self.dead:
                # an early return, in a branch
                self.stats['drop_return'] += 1
                ps = [(p, pt) for p, pt in self.all_self_places() if pt[0] == 'int']
                p, pt = self.pick(ps)
                b.stmts.append(N('expr', N('if', N('bin', self.pick(['>', '<', '==']), N('place', p),
                                                   self.int_lit(pt[1], True, self.rng.randint(0, 5))),
                                           Block([N('expr', N('return', None), True)]), None), False))
                continue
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
                    if self.chance(0.3):
                        b.stmts.append(N('expr', N('opassign', self.pick(['+', '-']), p,
                                                   N('int', False, self.rng.randint(1, 3), None)), True))
                    elif self.chance(0.5):
                        e = N('bin', self.pick(['+', '-']), N('place', p), N('int', False, self.rng.randint(1, 3), None))
                        b.stmts.append(N('expr', N('assign', p, e), True))
                    else:
                        b.stmts.append(N('expr', N('assign', p, self.int_lit(pt[1], True)), True))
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
        if self.chance(0.3) and not self.dead:
            b.stmts.append(N('expr', N('print', N('place', N('field', N('var', 'self'), first))), True))
        self.in_drop = None
        self.in_drop_didx = None
        self.env = []
        self.ret_ok = False
        self.dead = False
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
        ret = self.wpick([(3, 'int'), (2, 'struct'), (0.7, 'box'), (1, 'bool'), (2, 'unit'),
                          (2 if self.enums else 0, 'enum')])
        if ret == 'int':
            r = I(self.int_ty())
        elif ret == 'bool':
            r = T_BOOL
        elif ret == 'enum':
            r = self.pick(self.enums).self_ty()
        elif ret == 'unit' or not self.structs:
            r = T_UNIT
        elif ret == 'struct':
            r = ('named', self.pick(self.structs).name)
        else:
            r = ('box', ('named', self.pick(self.structs).name))
        return Fn(idx, name, params, r, rec)

    def begin_fn(self, f, is_main):
        self.cur_fn = f
        self.cur_ret = f.ret
        self.in_drop = None
        self.in_drop_didx = None
        self.body_cost = 0
        self.mult = 1
        self.dead = False
        self.ret_ok = True
        self.loop_frame = None
        self.frames = []
        self.cost_limit = COST_MAIN if is_main else (COST_FN // (MAXN + 1) if f.rec else COST_FN)
        self.env = []
        for m, x, t in f.params:
            self.env.append(Var(x, t, m, counter=(f.rec and x == 'n')))

    def gen_fn(self, f, is_main=False):
        self.begin_fn(f, is_main)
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
            base = self.block(f.ret, True, d - 1, self.rng.randint(0, 2), need=False, may_exit=True)
            s1 = self.snapshot()
            self.restore(before)
            self.rec_budget = 1
            mark = len(self.env)
            recb = Block()
            n = self.rng.randint(1, 3)
            pos = self.rng.randint(0, n)
            for j in range(n + 1):
                if j == pos and self.rec_budget > 0 and not self.dead:
                    self.record_hole(recb)
                    recb.stmts.append(N('expr', self.call(f, d), True))
                if j < n:
                    self.record_hole(recb)
                    recb.stmts.append(self.stmt(d - 1))
            self.record_hole(recb)
            if f.ret != T_UNIT or self.chance(0.3):
                recb.tail = self.expr(f.ret, True, d - 1, need=False)
            del self.env[mark:]
            s2 = self.snapshot()
            self.merge([s1, s2], before)
            if cond.a[0] == '>':
                base, recb = recb, base
            pre.tail = N('if', cond, base, recb)
            body = pre
            self.rec_budget = 0
            f.cost = (self.body_cost + 1) * (MAXN + 1)
        else:
            if is_main:
                body = self.block(T_UNIT, True, d, nstmt, tail=False, need=False, may_exit=True)
            else:
                body = self.block(f.ret, True, d, nstmt, tail=(f.ret != T_UNIT or self.chance(0.3)), need=False,
                                  may_exit=True)
            f.cost = self.body_cost + 1
        self.cur_fn = None
        return N('fn', f.name, f.params, None if (f.ret == T_UNIT and self.chance(0.8)) else f.ret, body)

    # ------------------------------------------------------------- special functions
    def gen_list_builder(self, idx, en):
        """fn buildN(n: u8) -> L { let mut l = L::Nil; for i in 0..n { l = L::Cons(.., Box::new(l)); } l }"""
        f = Fn(idx, 'build%d' % idx, [(False, 'n', I('u8'))], en.self_ty(), False)
        f.special = ('list_build', en)
        self.begin_fn(f, False)
        nil = en.base_variants()[0]
        cons = [k for k in range(len(en.variants)) if en.recursive(k)][0]
        lv = 'l'
        self.env.append(Var(lv, en.self_ty(), True))
        stmts = [N('let', True, lv, None, self.fresh_value_variant(en, nil))]
        iv = Var('i', I('u8'), False)
        self.env.append(iv)
        vn, fts = en.variants[cons]
        args = []
        cc = self.operand()
        self.env[-2].init = False       # `l` is moved by `Box::new(l)`
        self.env[-2].frozen = True
        for ft in fts:
            if mentions(ft, en.name):
                args.append(N('box', N('place', N('var', lv))))
            elif ft == I('u8'):
                args.append(N('place', N('var', 'i')))
            else:
                args.append(self.expr(ft, True, 1))
        self.set_ctl(cc)
        body = Block([N('expr', N('assign', N('var', lv), N('variant', en.name, vn, args)), True)])
        if self.chance(0.4):
            body.stmts.insert(0, N('expr', N('print', N('place', N('var', 'i'))), True))
        self.env.remove(iv)
        stmts.append(N('expr', N('for', False, 'i', N('int', False, 0, None), N('place', N('var', 'n')), body), False))
        f.cost = (self.body_cost + 1) * (MAXN + 1)
        self.cur_fn = None
        return f, N('fn', f.name, f.params, f.ret, Block(stmts, N('place', N('var', lv))))

    def gen_list_consumer(self, idx, en):
        """fn sumN(l: L) -> i32 { match l { L::Nil => 0, L::Cons(x, rest) => .. + sumN(*rest) } }"""
        f = Fn(idx, 'walk%d' % idx, [(False, 'l', en.self_ty())], I('i32'), False)
        f.special = ('list_walk', en)
        self.begin_fn(f, False)
        arms = []
        for k, (vn, fts) in enumerate(en.variants):
            if not en.recursive(k):
                bs = [(False, None)] * len(fts)
                if any(not is_copy(ft) for ft in fts):
                    bs = [(False, 'w%d' % j) if not is_copy(ft) else (False, None) for j, ft in enumerate(fts)]
                arms.append([N('pvariant', en.name, vn, bs), N('int', False, self.rng.randint(0, 9), None)])
                continue
            bs = []
            stmts = []
            rest = None
            mark = len(self.env)
            for j, ft in enumerate(fts):
                if mentions(ft, en.name) and rest is None:
                    rest = 'rest'
                    bs.append((False, rest))
                    self.env.append(Var(rest, ft, False))
                else:
                    x = 'x%d' % j
                    bs.append((self.chance(0.2), x))
                    self.env.append(Var(x, ft, bs[-1][0]))
                    if ft[0] == 'int':
                        stmts.append(N('expr', N('print', N('place', N('var', x))), True))
            for v in self.env[mark:]:
                if v.name == rest:
                    v.locked = True
            self.env[0].init = False        # the arm moved `l` apart
            for _ in range(self.rng.randint(0, 2)):
                stmts.append(self.stmt(1))
            self.env[0].init = True
            for v in self.env[mark:]:
                v.locked = False
            call = N('call', f.name, [N('place', N('deref', N('var', rest)))])
            if self.chance(0.5):
                tail = N('bin', '+', call, N('int', False, 1, None))
            else:
                tail = N('bin', '+', N('int', False, 1, None), call)
            del self.env[mark:]
            arms.append([N('pvariant', en.name, vn, bs), N('block', Block(stmts, tail))])
        self.rng.shuffle(arms)
        f.cost = 30
        self.cur_fn = None
        return f, N('fn', f.name, f.params, f.ret, Block([], N('match', N('place', N('var', 'l')), arms)))

    def gen_tree_builder(self, idx, en):
        """fn treeN(n: u8) -> T { if n == 0 { T::Leaf } else { T::Node(Box::new(treeN(n - 1)), .., ..) } }"""
        f = Fn(idx, 'tree%d' % idx, [(False, 'n', I('u8'))], en.self_ty(), False)
        f.special = ('tree_build', en)
        self.begin_fn(f, False)
        leaf = en.base_variants()[0]
        node = [k for k in range(len(en.variants)) if en.recursive(k)][0]
        vn, fts = en.variants[node]
        args = []
        cc = self.operand()
        for ft in fts:
            if mentions(ft, en.name):
                args.append(N('box', N('call', f.name, [N('bin', '-', N('place', N('var', 'n')),
                                                             N('int', False, 1, None))])))
            elif ft == I('u8'):
                args.append(N('place', N('var', 'n')))
            else:
                args.append(self.expr(ft, True, 1))
        self.set_ctl(cc)
        body = N('if', N('bin', '==', N('place', N('var', 'n')), N('int', False, 0, None)),
                 Block([], self.fresh_value_variant(en, leaf)),
                 Block([], N('variant', en.name, vn, args)))
        f.cost = 40
        self.cur_fn = None
        return f, N('fn', f.name, f.params, f.ret, Block([], body))

    def gen_tree_consumer(self, idx, en):
        """Walk a tree: by value, with `match *b` on the children."""
        f = Fn(idx, 'count%d' % idx, [(False, 't', en.self_ty())], I('i64'), False)
        f.special = ('tree_walk', en)
        self.begin_fn(f, False)
        arms = []
        for k, (vn, fts) in enumerate(en.variants):
            if not en.recursive(k):
                bs = [(False, 'w%d' % j) if not is_copy(ft) else (False, None) for j, ft in enumerate(fts)]
                arms.append([N('pvariant', en.name, vn, bs), N('int', False, 0, None)])
                continue
            bs = []
            parts = []
            for j, ft in enumerate(fts):
                x = 'c%d' % j
                bs.append((False, x))
                if mentions(ft, en.name):
                    parts.append(N('call', f.name, [N('place', N('deref', N('var', x)))]))
                elif ft[0] == 'int':
                    parts.append(N('block', Block([N('expr', N('print', N('place', N('var', x))), True)],
                                                  N('int', False, 1, None))))
            e = parts[0]
            for p in parts[1:]:
                e = N('bin', '+', e, p)
            arms.append([N('pvariant', en.name, vn, bs), e])
        self.rng.shuffle(arms)
        f.cost = 60
        self.cur_fn = None
        return f, N('fn', f.name, f.params, f.ret, Block([], N('match', N('place', N('var', 't')), arms)))

    def program(self):
        self.gen_types()
        items = []
        for d in self.defs:
            if d.is_enum:
                items.append(N('enumdef', d.name, d.variants))
            else:
                items.append(N('structdef', d.name, d.fields))
        nf = self.rng.randint(1, 5)
        fn_items = []
        idx = 0
        for en in self.enums:
            if en.kind == 'list' and self.chance(0.8):
                f, it = self.gen_list_builder(idx, en)
                self.fns.append(f)
                fn_items.append(it)
                idx += 1
                if self.chance(0.7):
                    f, it = self.gen_list_consumer(idx, en)
                    self.fns.append(f)
                    fn_items.append(it)
                    idx += 1
            if en.kind == 'tree' and self.chance(0.8):
                f, it = self.gen_tree_builder(idx, en)
                self.fns.append(f)
                fn_items.append(it)
                idx += 1
                if self.chance(0.8):
                    f, it = self.gen_tree_consumer(idx, en)
                    self.fns.append(f)
                    fn_items.append(it)
                    idx += 1
        for i in range(nf):
            f = self.gen_fn_sig(idx)
            self.fns.append(f)
            fn_items.append(self.gen_fn(f))
            idx += 1
        main = self.gen_fn_sig(idx, is_main=True)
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
