#!/usr/bin/env python3
"""Break valid programs: the second generator.

  python3 mutate.py SEED      print one mutant (the mutation is in a comment)

Takes a program from gen.py and applies one mutation. Most mutants are invalid
Rust (use after move, wrong type, missing `mut`, unknown or duplicate names,
missing fields, wrong argument count, moving out of a field, a box or `self`,
a missing or duplicate arm, a wrong pattern, `break` outside a loop, a wrong
return value, use after move in a loop, a recursive enum without `Box`, ...);
some stay valid (renaming a variable to `Box` or a struct's name, swapping
statements that do not interact, a literal written in hex), and some are
valid Rust that milestone 2 leaves out (guards, `|`, labels, `..=`, early exits
out of operands). The check in harness.py is one-sided: whatever rustspec
accepts, rustc must accept, and both must behave the same.

Two kinds of mutation:
  * state-aware: gen.py records, between any two statements, the variables
    visible there with their type, mutability and move state; a statement that
    breaks a rule is inserted there.
  * syntactic: on the tree (rename, duplicate, delete, swap, drop `mut`, ...).
"""
import copy
import random
import re
import sys

import gen
import rsast
from rsast import N, Block, T_BOOL, T_UNIT

PRELUDE_NAMES = ['Some', 'None', 'Ok', 'Err', 'Box', 'Drop', 'drop', 'String', 'Option', 'i32',
                 'u8', 'bool', 'main', 'Vec', 'self', '_', 'Self', 'str']


def is_copy(t):
    return t[0] in ('int', 'bool', 'unit')


class Mut:
    def __init__(self, seed):
        self.rng = random.Random(seed * 7919 + 17)
        self.items, self.g = gen.generate(seed + 10_000_000)
        self.structs = {s.name: s for s in self.g.structs}
        self.enums = {e.name: e for e in self.g.enums}

    def pick(self, xs):
        return xs[self.rng.randrange(len(xs))]

    # ---- small typed expressions
    def simple(self, t, depth=0):
        k = t[0]
        if k == 'int':
            v = self.rng.randint(0, 9)
            return N('int', False, v, t[1])
        if k == 'bool':
            return N('bool', self.rng.random() < 0.5)
        if k == 'unit':
            return N('unit')
        if k == 'named' and t[1] in self.enums:
            en = self.enums[t[1]]
            ks = en.base_variants() or [0]
            vn, fts = en.variants[self.pick(ks)]
            return N('variant', en.name, vn, [self.simple(ft, depth + 1) for ft in fts])
        if k == 'named':
            st = self.structs[t[1]]
            return N('struct', st.name, [[f, self.simple(ft, depth + 1)] for f, ft in st.fields])
        return N('box', self.simple(t[1], depth + 1))

    def other_type(self, t):
        cands = [('int', 'u8'), ('int', 'i32'), ('int', 'i64'), ('int', 'u64'), T_BOOL, T_UNIT]
        cands += [('named', s) for s in self.structs]
        cands += [('box', ('named', s)) for s in self.structs]
        cands += [('named', e) for e in self.enums]
        cands = [c for c in cands if c != t]
        return self.pick(cands)

    def copy_paths(self, name, t, depth=3):
        out = []

        def go(p, t, d):
            if is_copy(t):
                out.append((p, t))
            if d == 0:
                return
            if t[0] == 'named' and t[1] in self.structs:
                for f, ft in self.structs[t[1]].fields:
                    go(N('field', p, f), ft, d - 1)
            elif t[0] == 'box':
                go(N('deref', p), t[1], d - 1)
        go(N('var', name), t, depth)
        return out

    def insert(self, hole, st):
        hole.block.stmts.insert(hole.pos, st)

    # ---- state-aware mutations: each returns a description or None
    def holes(self, pred=None):
        hs = [h for h in self.g.holes if pred is None or pred(h)]
        return hs

    def m_use_after_move(self):
        hs = [(h, v) for h in self.g.holes for v in h.vars if not v[3] and not is_copy(v[1]) and not v[4]]
        if not hs:
            return None
        h, (name, t, _, _, _, _) = self.pick(hs)
        c = self.rng.randint(0, 2)
        if c == 0:
            st = N('let', False, 'zz', None, N('place', N('var', name)))
        elif c == 1:
            ps = self.copy_paths(name, t)
            ps = [p for p, pt in ps if pt[0] in ('int', 'bool')]
            if not ps:
                return None
            st = N('expr', N('print', N('place', self.pick(ps))), True)
        else:
            st = N('expr', N('place', N('var', name)), True)
        self.insert(h, st)
        return 'use_after_move'

    def m_missing_mut(self):
        hs = [(h, v) for h in self.g.holes for v in h.vars if not v[2] and not v[4] and not v[5]]
        if not hs:
            return None
        h, (name, t, _, init, _, _) = self.pick(hs)
        p = N('var', name)
        if init and not is_copy(t) and self.rng.random() < 0.5:
            ps = self.copy_paths(name, t)
            if len(ps) > 0:
                p, t = self.pick(ps)
        self.insert(h, N('expr', N('assign', p, self.simple(t)), True))
        return 'missing_mut'

    def m_assign_moved_field(self):
        hs = [(h, v) for h in self.g.holes for v in h.vars
              if not v[3] and v[2] and v[1][0] in ('named', 'box') and not v[4]]
        if not hs:
            return None
        h, (name, t, _, _, _, _) = self.pick(hs)
        ps = [x for x in self.copy_paths(name, t) if x[0].k != 'var']
        if not ps:
            return None
        p, pt = self.pick(ps)
        self.insert(h, N('expr', N('assign', p, self.simple(pt)), True))
        return 'assign_moved_field'

    def m_wrong_type(self):
        hs = [(h, v) for h in self.g.holes for v in h.vars if v[3]]
        if not hs:
            return None
        h, (name, t, _, _, _, _) = self.pick(hs)
        t2 = self.other_type(t)
        e = N('place', N('var', name)) if self.rng.random() < 0.5 else self.simple(t)
        self.insert(h, N('let', False, 'zz', t2, e))
        return 'wrong_type'

    def m_unknown_name(self):
        if not self.g.holes:
            return None
        h = self.pick(self.g.holes)
        self.insert(h, N('expr', N('print', N('place', N('var', 'undefined_zz'))), True))
        return 'unknown_name'

    def m_move_out_of_field(self):
        hs = []
        for h in self.g.holes:
            for v in h.vars:
                if v[3] and v[1][0] in ('named', 'box'):
                    hs.append((h, v))
        if not hs:
            return None
        h, (name, t, _, _, _, _) = self.pick(hs)
        paths = []

        def go(p, t, d):
            if d > 0 and not is_copy(t) and p.k != 'var':
                paths.append(p)
            if d >= 3:
                return
            if t[0] == 'named' and t[1] in self.structs:
                for f, ft in self.structs[t[1]].fields:
                    go(N('field', p, f), ft, d + 1)
            elif t[0] == 'box':
                go(N('deref', p), t[1], d + 1)
        go(N('var', name), t, 0)
        if not paths:
            return None
        p = self.pick(paths)
        self.insert(h, N('let', False, 'zz', None, N('place', p)))
        return 'move_out_of_box' if p.k == 'deref' else 'move_out_of_field'

    def m_move_self(self):
        hs = [h for h in self.g.holes if h.in_drop is not None]
        if not hs:
            return None
        h = self.pick(hs)
        c = self.rng.randint(0, 2)
        if c == 0:
            st = N('let', False, 'zz', None, N('place', N('var', 'self')))
        elif c == 1:
            st = N('expr', N('place', N('var', 'self')), True)
        else:
            name = self.structs and [s for s in self.g.structs if s.idx == h.in_drop][0].name
            st = N('expr', N('assign', N('var', 'self'), self.simple(('named', name))), True)
        self.insert(h, st)
        return 'move_or_replace_self'

    def m_shadow_fn(self):
        fns = [f for f in self.g.fns if f.name != 'main']
        if not fns or not self.g.holes:
            return None
        f = self.pick(fns)
        h = self.pick(self.g.holes)
        self.insert(h, N('let', False, f.name, None, N('int', False, 5, None)))
        return 'local_hides_fn'

    # ---- syntactic mutations
    def all_lets(self):
        out = []
        for b in rsast.walk_blocks(self.items):
            for st in b.stmts:
                if st.k == 'let':
                    out.append(st)
        return out

    def m_rename_prelude(self):
        """Rename one variable, everywhere it occurs in one function, to a
        name with a meaning of its own."""
        fns = [it for it in self.items if it.k in ('fn', 'drop')]
        if not fns:
            return None
        it = self.pick(fns)
        names = set(bound_names(it))
        if it.k == 'fn':
            for _, x, _ in it.a[1]:
                names.add(x)
        if not names:
            return None
        old = self.pick(sorted(names))
        pool = list(PRELUDE_NAMES) + [s.name for s in self.g.structs] + [f.name for f in self.g.fns]
        new = self.pick(pool)
        rename_var(it, old, new)
        return 'rename_to_' + ('struct' if new in self.structs else
                               'fn' if new in [f.name for f in self.g.fns] and new != 'main' else new)

    def m_drop_mut(self):
        cands = [st for st in self.all_lets() if st.a[0]]
        params = [(it, i) for it in self.items if it.k == 'fn' for i, p in enumerate(it.a[1]) if p[0]]
        if not cands and not params:
            return None
        if cands and (not params or self.rng.random() < 0.7):
            self.pick(cands).a[0] = False
        else:
            it, i = self.pick(params)
            m, x, t = it.a[1][i]
            it.a[1][i] = (False, x, t)
        return 'drop_mut'

    def m_dup_stmt(self):
        bs = [b for b in rsast.walk_blocks(self.items) if b.stmts]
        if not bs:
            return None
        b = self.pick(bs)
        i = self.rng.randrange(len(b.stmts))
        b.stmts.insert(i + 1, copy.deepcopy(b.stmts[i]))
        return 'duplicate_stmt'

    def m_swap_stmts(self):
        bs = [b for b in rsast.walk_blocks(self.items) if len(b.stmts) >= 2]
        if not bs:
            return None
        b = self.pick(bs)
        i = self.rng.randrange(len(b.stmts) - 1)
        b.stmts[i], b.stmts[i + 1] = b.stmts[i + 1], b.stmts[i]
        return 'swap_stmts'

    def m_delete_let(self):
        cands = [(b, i) for b in rsast.walk_blocks(self.items) for i, st in enumerate(b.stmts) if st.k == 'let']
        if not cands:
            return None
        b, i = self.pick(cands)
        del b.stmts[i]
        return 'delete_let'

    def m_struct_literal(self):
        lits = [e for e, _ in rsast.walk_exprs(self.items) if e.k == 'struct']
        if not lits:
            return None
        e = self.pick(lits)
        fields = e.a[1]
        c = self.rng.randint(0, 2)
        if c == 0 and fields:
            del fields[self.rng.randrange(len(fields))]
            return 'missing_field'
        if c == 1 and fields:
            f = self.pick(fields)
            fields.insert(self.rng.randrange(len(fields) + 1), [f[0], copy.deepcopy(f[1])])
            return 'duplicate_field'
        fields.append(['nofield', N('int', False, 1, None)])
        return 'unknown_field'

    def m_arg_count(self):
        calls = [e for e, _ in rsast.walk_exprs(self.items) if e.k == 'call']
        if not calls:
            return None
        e = self.pick(calls)
        if e.a[1] and self.rng.random() < 0.5:
            del e.a[1][self.rng.randrange(len(e.a[1]))]
        else:
            e.a[1].append(N('int', False, 1, None))
        return 'arg_count'

    def m_duplicate_item(self):
        c = self.rng.randint(0, 5)
        structs = [it for it in self.items if it.k == 'structdef']
        fns = [it for it in self.items if it.k == 'fn']
        drops = [it for it in self.items if it.k == 'drop']
        if c == 4 and drops:
            self.items.append(copy.deepcopy(self.pick(drops)))
            return 'duplicate_drop_impl'
        if c == 5 and structs:
            # a struct that hides a prelude name (the trait `Drop`, `Box`, ...)
            st = copy.deepcopy(self.pick(structs))
            st.a[0] = self.pick(['Drop', 'Box', 'String', 'Option', 'drop', 'i32', 'bool'])
            self.items.append(st)
            return 'struct_named_' + st.a[0]
        if c == 0 and structs:
            self.items.append(copy.deepcopy(self.pick(structs)))
            return 'duplicate_struct'
        if c == 1:
            self.items.append(copy.deepcopy(self.pick(fns)))
            return 'duplicate_fn'
        if c == 2 and structs:
            st = self.pick(structs)
            if st.a[1]:
                st.a[1].append(st.a[1][0])
                return 'duplicate_field_def'
        withp = [f for f in fns if f.a[1]]
        if withp:
            f = self.pick(withp)
            f.a[1].append(f.a[1][0])
            return 'duplicate_param'
        return None

    def m_literal_suffix(self):
        lits = [e for e, _ in rsast.walk_exprs(self.items) if e.k == 'int']
        if not lits:
            return None
        e = self.pick(lits)
        e.a[2] = self.pick(['u8', 'i32', 'i64', 'u64', None])
        return 'literal_suffix'

    def m_swap_comparison(self):
        cmps = [e for e, _ in rsast.walk_exprs(self.items) if e.k == 'bin' and e.a[0] in rsast.CMP_OPS]
        if not cmps:
            return None
        e = self.pick(cmps)
        flip = {'<': '>', '>': '<', '<=': '>=', '>=': '<=', '==': '==', '!=': '!='}
        e.a[0] = flip[e.a[0]]
        e.a[1], e.a[2] = e.a[2], e.a[1]
        return 'swap_comparison'

    def m_remove_else(self):
        ifs = [e for e, _ in rsast.walk_exprs(self.items) if e.k == 'if' and e.a[2] is not None]
        if not ifs:
            return None
        self.pick(ifs).a[2] = None
        return 'remove_else'

    def m_semicolon(self):
        sts = [(b, st) for b in rsast.walk_blocks(self.items) for st in b.stmts if st.k == 'expr']
        if not sts:
            return None
        b, st = self.pick(sts)
        st.a[1] = not st.a[1]
        return 'flip_semicolon'

    def m_operator(self):
        bins = [e for e, _ in rsast.walk_exprs(self.items) if e.k in ('bin', 'un')]
        if not bins:
            return None
        e = self.pick(bins)
        if e.k == 'un':
            e.a[0] = 'neg' if e.a[0] == 'not' else 'not'
        else:
            e.a[0] = self.pick(list(rsast.BIN_PREC))
        return 'change_operator'

    def m_return_type(self):
        fns = [it for it in self.items if it.k == 'fn' and it.a[0] != 'main']
        if not fns:
            return None
        f = self.pick(fns)
        f.a[2] = self.other_type(f.a[2] if f.a[2] is not None else T_UNIT)
        return 'return_type'

    def m_recursive_struct(self):
        structs = [it for it in self.items if it.k == 'structdef' and it.a[1]]
        if not structs:
            return None
        st = self.pick(structs)
        f, _ = st.a[1][-1]
        st.a[1][-1] = (f, ('box', ('named', st.a[0])) if self.rng.random() < 0.7 else ('named', st.a[0]))
        return 'recursive_struct'

    def m_deref_change(self):
        places = [(e, s) for e, s in rsast.walk_exprs(self.items) if e.k == 'place']
        if not places:
            return None
        e, setter = self.pick(places)
        p = e.a[0]
        if p.k == 'deref':
            e.a[0] = p.a[0]
        else:
            e.a[0] = N('deref', p)
        return 'deref_change'

    def m_text_rewrite(self):
        return 'text_rewrite'

    # ---- milestone 2: match, patterns, loops, early exits
    def exprs(self, *kinds):
        return [(e, st) for e, st in rsast.walk_exprs(self.items) if e.k in kinds]

    def patterns(self):
        """Every variant pattern: (holder list, index) so holder[index] is it."""
        out = []
        for e, _ in self.exprs('match'):
            for arm in e.a[1]:
                out.append((arm, 0))
        for e, _ in self.exprs('iflet', 'whilelet'):
            out.append((e.a, 0))
        return [(h, i) for h, i in out if h[i].k == 'pvariant']

    def m_arm_delete(self):
        ms = [e for e, _ in self.exprs('match') if len(e.a[1]) > 1]
        if not ms:
            return None
        arms = self.pick(ms).a[1]
        del arms[self.rng.randrange(len(arms))]
        return 'missing_arm'

    def m_arm_duplicate(self):
        ms = [e for e, _ in self.exprs('match')]
        if not ms:
            return None
        arms = self.pick(ms).a[1]
        i = self.rng.randrange(len(arms))
        arms.insert(self.rng.randrange(len(arms) + 1), copy.deepcopy(arms[i]))
        return 'duplicate_arm'

    def m_wild_early(self):
        ms = [e for e, _ in self.exprs('match') if len(e.a[1]) > 1]
        if not ms:
            return None
        arms = self.pick(ms).a[1]
        wild = [i for i, a in enumerate(arms) if a[0].k == 'pwild']
        if wild:
            arm = arms.pop(wild[0])
            arms.insert(self.rng.randrange(len(arms)), arm)
            return 'wildcard_before_arms'
        i = self.rng.randrange(len(arms) - 1)
        arms[i][0] = N('pwild')
        return 'wildcard_replaces_arm'

    def m_arm_order(self):
        ms = [e for e, _ in self.exprs('match') if len(e.a[1]) > 1]
        if not ms:
            return None
        arms = self.pick(ms).a[1]
        self.rng.shuffle(arms)
        return 'shuffle_arms'

    def m_pattern_arity(self):
        ps = self.patterns()
        if not ps:
            return None
        h, i = self.pick(ps)
        bs = h[i].a[2]
        if bs and self.rng.random() < 0.5:
            del bs[self.rng.randrange(len(bs))]
        else:
            bs.insert(self.rng.randrange(len(bs) + 1), (False, None if self.rng.random() < 0.5 else 'zz'))
        return 'pattern_arity'

    def m_pattern_names(self):
        ps = [(h, i) for h, i in self.patterns() if sum(1 for _, x in h[i].a[2] if x) >= 1]
        if not ps:
            return None
        h, i = self.pick(ps)
        bs = h[i].a[2]
        named = [j for j, (_, x) in enumerate(bs) if x]
        if len(named) >= 2 and self.rng.random() < 0.6:
            j, k = self.rng.sample(named, 2)
            bs[k] = (bs[k][0], bs[j][1])
            return 'pattern_duplicate_name'
        j = self.pick(named)
        bs[j] = (bs[j][0], self.pick(['self', 'Some', 'None', 'Ok', 'Err', 'Box', 'main', 'drop']))
        return 'pattern_reserved_name'

    def m_pattern_binding(self):
        """Bind a field that was `_`, or leave out one that was bound: a move
        may now leave part of the value behind, or happen in another arm."""
        ps = self.patterns()
        if not ps:
            return None
        h, i = self.pick(ps)
        bs = h[i].a[2]
        if not bs:
            return None
        j = self.rng.randrange(len(bs))
        m, x = bs[j]
        if x is None:
            bs[j] = (self.rng.random() < 0.3, 'zz')
            return 'pattern_binds_field'
        bs[j] = (False, None)
        return 'pattern_drops_field'

    def m_pattern_mut(self):
        ps = [(h, i) for h, i in self.patterns() if any(x for _, x in h[i].a[2])]
        if not ps:
            return None
        h, i = self.pick(ps)
        bs = h[i].a[2]
        j = self.pick([j for j, (_, x) in enumerate(bs) if x])
        bs[j] = (not bs[j][0], bs[j][1])
        return 'pattern_mut'

    def m_pattern_enum(self):
        ps = self.patterns()
        if not ps or len(self.enums) < 2:
            return None
        h, i = self.pick(ps)
        p = h[i]
        others = [e for e in self.enums.values() if e.name != p.a[0]]
        same = [e for e in others if any(vn == p.a[1] for vn, _ in e.variants)]
        en = self.pick(same or others)
        h[i] = N('pvariant', en.name, p.a[1] if same else self.pick(en.variants)[0], p.a[2])
        return 'pattern_other_enum'

    def m_int_pattern(self):
        ps = [arm for e, _ in self.exprs('match') for arm in e.a[1] if arm[0].k == 'pint']
        if not ps:
            return None
        arm = self.pick(ps)
        c = self.rng.randint(0, 2)
        if c == 0:
            # out of range for every integer type of the subset (the scrutinee's
            # type is not known here); rustc wraps it under --cap-lints allow
            arm[0] = N('pint', False, self.pick([2**64, 2**64 + 1, 2**65, 2**100]))
            return 'int_pattern_out_of_range'
        if c == 1:
            arm[0] = N('pint', True, self.rng.randint(1, 5))
            return 'int_pattern_negative'
        en = self.pick(list(self.enums.values())) if self.enums else None
        if en is None:
            return None
        vn, fts = en.variants[0]
        arm[0] = N('pvariant', en.name, vn, [(False, None)] * len(fts))
        return 'variant_pattern_on_integer'

    def m_variant_lit(self):
        vs = [e for e, _ in self.exprs('variant')]
        if not vs:
            return None
        e = self.pick(vs)
        c = self.rng.randint(0, 2)
        if c == 0:
            if e.a[2] and self.rng.random() < 0.6:
                del e.a[2][self.rng.randrange(len(e.a[2]))]
            else:
                e.a[2].append(N('int', False, 1, None))
            return 'variant_arg_count'
        if c == 1 and len(self.enums) > 1:
            others = [x for x in self.enums.values() if x.name != e.a[0]]
            en = self.pick(others)
            e.a[0] = en.name
            return 'variant_of_other_enum'
        e.a[1] = self.pick(['Zz', 'Some', 'None'])
        return 'unknown_variant'

    def m_recursive_enum(self):
        rec = [it for it in self.items if it.k == 'enumdef'
               and any(any(t == ('box', ('named', it.a[0])) for t in ts) for _, ts in it.a[1])]
        if rec and self.rng.random() < 0.7:
            it = self.pick(rec)
            vs = [(i, j) for i, (_, ts) in enumerate(it.a[1]) for j, t in enumerate(ts)
                  if t == ('box', ('named', it.a[0]))]
            i, j = self.pick(vs)
            it.a[1][i][1][j] = ('named', it.a[0])
            return 'recursive_enum_without_box'
        es = [it for it in self.items if it.k == 'enumdef']
        if not es:
            return None
        it = self.pick(es)
        vn, ts = self.pick(it.a[1])
        ts.append(('named', it.a[0]) if self.rng.random() < 0.5 else ('box', ('named', it.a[0])))
        return 'variant_field_of_own_type'

    def m_exit_outside_loop(self):
        hs = [h for h in self.g.holes if not h.in_loop]
        if not hs:
            return None
        h = self.pick(hs)
        k = self.pick(['break', 'continue'])
        self.insert(h, N('expr', N(k), True))
        return k + '_outside_loop'

    def m_exit_in_condition(self):
        ws = [e for e, _ in self.exprs('while', 'whilelet')]
        if not ws:
            return None
        e = self.pick(ws)
        i = 0 if e.k == 'while' else 1
        k = self.pick(['break', 'continue'])
        e.a[i] = N('block', Block([N('expr', N(k), True)], e.a[i]))
        return k + '_in_while_condition'

    def m_exit_in_operand(self):
        """Valid Rust that milestone 2 leaves out: an early exit inside an
        operand, an argument or a field initializer."""
        cands = []
        for e, _ in rsast.walk_exprs(self.items):
            if e.k == 'bin':
                cands += [(e.a, 1), (e.a, 2)]
            elif e.k in ('call', 'variant'):
                lst = e.a[1] if e.k == 'call' else e.a[2]
                cands += [(lst, j) for j in range(len(lst))]
            elif e.k == 'struct':
                cands += [(fe, 1) for fe in e.a[1]]
        if not cands:
            return None
        c, key = self.pick(cands)
        # `return` with no value is right only in a function returning (), and
        # `break` only in a loop: wrong ones are rejected by rustc too
        k = self.pick(['break', 'continue', 'return'])
        c[key] = N('block', Block([N('expr', N(k) if k != 'return' else N('return', None), True)], c[key]))
        return 'exit_in_operand'

    def m_return_value(self):
        hs = [h for h in self.g.holes if h.ret is not None]
        if not hs:
            return None
        h = self.pick(hs)
        c = self.rng.randint(0, 2)
        if c == 0 and h.ret != T_UNIT:
            self.insert(h, N('expr', N('return', None), True))
            return 'return_without_value'
        if c == 1:
            self.insert(h, N('expr', N('return', self.simple(self.other_type(h.ret))), True))
            return 'return_wrong_type'
        self.insert(h, N('expr', N('return', self.simple(h.ret)), True))
        return 'early_return'

    def m_remove_tail(self):
        fns = [it for it in self.items if it.k == 'fn' and it.a[3].tail is not None]
        if not fns:
            return None
        it = self.pick(fns)
        it.a[3].tail = None
        return 'missing_return_value'

    def m_dead_code(self):
        hs = [h for h in self.g.holes if h.dead]
        if not hs:
            return None
        h = self.pick(hs)
        c = self.rng.randint(0, 2)
        if c == 0:
            self.insert(h, N('let', False, 'zz', T_BOOL, N('int', False, 1, None)))
            return 'type_error_in_dead_code'
        movable = [v for v in h.vars if not is_copy(v[1]) and not v[4]]
        if c == 1 and movable:
            name = self.pick(movable)[0]
            self.insert(h, N('let', False, 'zz', None, N('place', N('var', name))))
            self.insert(h, N('let', False, 'zy', None, N('place', N('var', name))))
            return 'moves_in_dead_code'
        self.insert(h, N('expr', N('print', N('place', N('var', 'undefined_zz'))), True))
        return 'unknown_name_in_dead_code'

    def m_move_in_loop(self):
        hs = [(h, v) for h in self.g.holes if h.in_loop for v in h.vars
              if v[0] in h.loop_vars and v[3] and not is_copy(v[1]) and not v[4]]
        if not hs:
            return None
        h, v = self.pick(hs)
        self.insert(h, N('let', False, 'zz', None, N('place', N('var', v[0]))))
        return 'move_in_loop'

    def m_op_assign(self):
        ops = [e for e, _ in self.exprs('opassign')]
        if not ops:
            return None
        e = self.pick(ops)
        c = self.rng.randint(0, 2)
        if c == 0:
            e.a[2] = self.simple(self.other_type(('int', 'i32')))
            return 'op_assign_type'
        if c == 1:
            e.a[0] = self.pick(['+', '-', '*', '/', '%'])
            return 'op_assign_operator'
        e.a[2] = N('int', False, 0, None)
        return 'op_assign_zero'

    def m_for_bounds(self):
        fs = [e for e, _ in self.exprs('for')]
        if not fs:
            return None
        e = self.pick(fs)
        i = self.pick([2, 3])
        e.a[i] = N('int', False, self.rng.randint(0, 3), self.pick(['u8', 'i32', 'i64', 'u64']))
        return 'for_bound_type'

    def m_loop_var_mut(self):
        fs = [e for e, _ in self.exprs('for') if e.a[1] is not None]
        if not fs:
            return None
        e = self.pick(fs)
        e.a[0] = not e.a[0]
        return 'for_variable_mut'

    def m_deref_move(self):
        """`*x` for a variable that is not a box, or `x` for `*x`."""
        ps = [(e, st) for e, st in rsast.walk_exprs(self.items)
              if e.k == 'place' and e.a[0].k == 'var']
        if not ps:
            return None
        e, _ = self.pick(ps)
        e.a[0] = N('deref', e.a[0])
        return 'deref_variable'

    KINDS = [
        (6, 'm_use_after_move'), (4, 'm_missing_mut'), (2, 'm_assign_moved_field'), (4, 'm_wrong_type'),
        (1.5, 'm_unknown_name'), (3, 'm_move_out_of_field'), (2, 'm_move_self'), (1.5, 'm_shadow_fn'),
        (5, 'm_rename_prelude'), (2, 'm_drop_mut'), (3, 'm_dup_stmt'), (3, 'm_swap_stmts'),
        (1.5, 'm_delete_let'), (3, 'm_struct_literal'), (2, 'm_arg_count'), (2, 'm_duplicate_item'),
        (2, 'm_literal_suffix'), (2, 'm_swap_comparison'), (1, 'm_remove_else'), (1.5, 'm_semicolon'),
        (2, 'm_operator'), (1, 'm_return_type'), (1, 'm_recursive_struct'), (1.5, 'm_deref_change'),
        (1.5, 'm_text_rewrite'),
        (1.5, 'm_arm_delete'), (1.5, 'm_arm_duplicate'), (1, 'm_wild_early'), (1, 'm_arm_order'),
        (1.5, 'm_pattern_arity'), (1, 'm_pattern_names'), (2, 'm_pattern_binding'), (1, 'm_pattern_mut'),
        (1, 'm_pattern_enum'), (1, 'm_int_pattern'), (1.5, 'm_variant_lit'), (1, 'm_recursive_enum'),
        (1, 'm_exit_outside_loop'), (1, 'm_exit_in_condition'), (1, 'm_exit_in_operand'),
        (1.5, 'm_return_value'), (1, 'm_remove_tail'), (1.5, 'm_dead_code'), (3, 'm_move_in_loop'),
        (1, 'm_op_assign'), (1, 'm_for_bounds'), (0.5, 'm_loop_var_mut'), (1, 'm_deref_move'),
    ]

    def run(self):
        for _ in range(30):
            total = sum(w for w, _ in self.KINDS)
            r = self.rng.random() * total
            for w, name in self.KINDS:
                r -= w
                if r < 0:
                    break
            desc = getattr(self, name)()
            if desc is not None:
                src = rsast.print_program(self.items)
                if desc == 'text_rewrite':
                    src, desc = text_rewrite(src, self.rng)
                return src, desc
        return rsast.print_program(self.items), 'none'


def text_rewrite(src, rng):
    """Valid-Rust spellings that the subset may or may not accept, and
    spellings of what milestone 2 leaves out."""
    c = rng.randint(0, 10)
    if c == 5:
        m = re.search(r'(for (?:mut )?\w+ in [^{\n]*?)\.\.', src)
        if m:
            return src[:m.end()] + '=' + src[m.end():], 'inclusive_range'
    if c == 6:
        m = re.search(r'\bloop \{', src)
        if m:
            src = src[:m.start()] + "'a: " + src[m.start():]
            k = src.find('break;', m.end())
            if k >= 0 and rng.random() < 0.7:
                src = src[:k] + "break 'a;" + src[k + len('break;'):]
            return src, 'loop_label'
    if c == 7:
        arms = list(re.finditer(r'(\n\s+)([A-Z]\w*::\w+(?:\([^()]*\))?|_|-?\d+) =>', src))
        if arms:
            m = rng.choice(arms)
            k = rng.randint(0, 2)
            if k == 0:
                new = '%s%s if true =>' % (m.group(1), m.group(2))
                return src[:m.start()] + new + src[m.end():], 'match_guard'
            if k == 1:
                new = '%s%s | %s =>' % (m.group(1), m.group(2), m.group(2))
                return src[:m.start()] + new + src[m.end():], 'or_pattern'
            new = '%szq @ %s =>' % (m.group(1), m.group(2))
            return src[:m.start()] + new + src[m.end():], 'at_pattern'
    if c == 8:
        uses = list(re.finditer(r'\b([A-Z]\w*)::([A-Z]\w*)\b(?![(:])', src))
        if uses:
            m = rng.choice(uses)
            return src[:m.end()] + '()' + src[m.end():], 'unit_variant_with_parens'
    if c == 9:
        m = re.search(r'\n(\s+)([A-Z]\w*),\n', src)
        if m:
            return src[:m.start()] + '\n%s%s(),\n' % (m.group(1), m.group(2)) + src[m.end():], 'empty_tuple_variant'
    if c == 10:
        m = re.search(r'\bif let ([^=]*) = ', src)
        if m:
            return src[:m.start()] + 'if let _ = ' + src[m.end():], 'if_let_underscore'
    c = rng.randint(0, 4)
    lits = [m for m in re.finditer(r'(?<![\w.])(\d+)(u8|i32|i64|u64)?(?![\w.])', src)]
    if c == 0 and lits:
        m = rng.choice(lits)
        return src[:m.start()] + hex(int(m.group(1))) + (m.group(2) or '') + src[m.end():], 'hex_literal'
    if c == 1 and lits:
        m = rng.choice(lits)
        d = m.group(1)
        new = d[0] + '_' + d[1:] if len(d) > 1 else d + '_'
        return src[:m.start()] + new + (m.group(2) or '') + src[m.end():], 'underscore_literal'
    if c == 2 and lits:
        m = rng.choice(lits)
        return src[:m.start()] + m.group(1) + '_' + (m.group(2) or 'i32') + src[m.end():], 'suffix_underscore'
    if c == 3:
        new = re.sub(r'println!\("\{\}", ', 'println!("{}",', src, count=1)
        return new.replace('println!("{}",', 'println!( "{}" ,', 1), 'println_spacing'
    m = re.search(r'let (mut )?(\w+) = ', src)
    if m:
        return src[:m.start()] + 'let _ = ' + src[m.end():], 'let_underscore'
    return src, 'none'


def bound_names(item):
    """Every name a function or Drop impl binds: parameters, lets, pattern
    variables, loop variables."""
    out = []
    if item.k == 'fn':
        out += [x for _, x, _ in item.a[1]]
    for b in rsast.walk_blocks([item]):
        out += [st.a[1] for st in b.stmts if st.k == 'let']
    for e, _ in rsast.walk_exprs([item]):
        if e.k == 'match':
            out += [x for arm in e.a[1] if arm[0].k == 'pvariant' for _, x in arm[0].a[2] if x]
        elif e.k in ('iflet', 'whilelet') and e.a[0].k == 'pvariant':
            out += [x for _, x in e.a[0].a[2] if x]
        elif e.k == 'for' and e.a[1] is not None:
            out.append(e.a[1])
    return out


def rename_var(item, old, new):
    """Rename every binding of `old` in item, and every use."""
    def pl(p):
        if p.k == 'var':
            if p.a[0] == old:
                p.a[0] = new
        else:
            pl(p.a[0])

    def pat(p):
        if p.k == 'pvariant':
            p.a[2] = [(m, new if x == old else x) for m, x in p.a[2]]

    if item.k == 'fn':
        item.a[1] = [(m, new if x == old else x, t) for m, x, t in item.a[1]]
    for b in rsast.walk_blocks([item]):
        for st in b.stmts:
            if st.k == 'let' and st.a[1] == old:
                st.a[1] = new
    for e, _ in rsast.walk_exprs([item]):
        if e.k == 'place':
            pl(e.a[0])
        elif e.k == 'assign':
            pl(e.a[0])
        elif e.k == 'opassign':
            pl(e.a[1])
        elif e.k == 'match':
            for arm in e.a[1]:
                pat(arm[0])
        elif e.k in ('iflet', 'whilelet'):
            pat(e.a[0])
        elif e.k == 'for' and e.a[1] == old:
            e.a[1] = new


def mutant(seed):
    m = Mut(seed)
    src, desc = m.run()
    return '// mutant: mutate.py %d (%s)\n' % (seed, desc) + src, {'mutation': desc}


if __name__ == '__main__':
    src, info = mutant(int(sys.argv[1]) if len(sys.argv) > 1 else 1)
    sys.stdout.write(src)
