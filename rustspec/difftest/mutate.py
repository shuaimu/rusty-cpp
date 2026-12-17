#!/usr/bin/env python3
"""Break valid programs: the second generator.

  python3 mutate.py SEED      print one mutant (the mutation is in a comment)

Takes a program from gen.py and applies one mutation. Most mutants are invalid
Rust (use after move, wrong type, missing `mut`, unknown or duplicate names,
missing fields, wrong argument count, moving out of a field, a box or `self`,
...); some stay valid (renaming a variable to `Box` or a struct's name,
swapping statements that do not interact, a literal written in hex). The check
in harness.py is one-sided: whatever rustspec accepts, rustc must accept, and
both must behave the same.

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
        if k == 'named':
            st = self.structs[t[1]]
            return N('struct', st.name, [[f, self.simple(ft, depth + 1)] for f, ft in st.fields])
        return N('box', self.simple(t[1], depth + 1))

    def other_type(self, t):
        cands = [('int', 'u8'), ('int', 'i32'), ('int', 'i64'), ('int', 'u64'), T_BOOL, T_UNIT]
        cands += [('named', s) for s in self.structs]
        cands += [('box', ('named', s)) for s in self.structs]
        cands = [c for c in cands if c != t]
        return self.pick(cands)

    def copy_paths(self, name, t, depth=3):
        out = []

        def go(p, t, d):
            if is_copy(t):
                out.append((p, t))
            if d == 0:
                return
            if t[0] == 'named':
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
            if t[0] == 'named':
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
        names = set()
        body = it.a[3] if it.k == 'fn' else it.a[1]
        for b in rsast.walk_blocks([it]):
            for st in b.stmts:
                if st.k == 'let':
                    names.add(st.a[1])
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

    KINDS = [
        (6, 'm_use_after_move'), (4, 'm_missing_mut'), (2, 'm_assign_moved_field'), (4, 'm_wrong_type'),
        (1.5, 'm_unknown_name'), (3, 'm_move_out_of_field'), (2, 'm_move_self'), (1.5, 'm_shadow_fn'),
        (5, 'm_rename_prelude'), (2, 'm_drop_mut'), (3, 'm_dup_stmt'), (3, 'm_swap_stmts'),
        (1.5, 'm_delete_let'), (3, 'm_struct_literal'), (2, 'm_arg_count'), (2, 'm_duplicate_item'),
        (2, 'm_literal_suffix'), (2, 'm_swap_comparison'), (1, 'm_remove_else'), (1.5, 'm_semicolon'),
        (2, 'm_operator'), (1, 'm_return_type'), (1, 'm_recursive_struct'), (1.5, 'm_deref_change'),
        (1.5, 'm_text_rewrite'),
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
    """Valid-Rust spellings that the subset may or may not accept."""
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


def rename_var(item, old, new):
    def pl(p):
        if p.k == 'var':
            if p.a[0] == old:
                p.a[0] = new
        else:
            pl(p.a[0])

    def ex(e):
        if e is None:
            return
        k, a = e.k, e.a
        if k == 'place':
            pl(a[0])
        elif k == 'un':
            ex(a[1])
        elif k == 'bin':
            ex(a[1]); ex(a[2])
        elif k == 'struct':
            for _, x in a[1]:
                ex(x)
        elif k in ('box', 'print'):
            ex(a[0])
        elif k == 'call':
            for x in a[1]:
                ex(x)
        elif k == 'assign':
            pl(a[0]); ex(a[1])
        elif k == 'block':
            bl(a[0])
        elif k == 'if':
            ex(a[0]); bl(a[1])
            if a[2] is not None:
                bl(a[2])

    def bl(b):
        for st in b.stmts:
            if st.k == 'let':
                if st.a[1] == old:
                    st.a[1] = new
                ex(st.a[3])
            else:
                ex(st.a[0])
        ex(b.tail)

    if item.k == 'fn':
        item.a[1] = [(m, new if x == old else x, t) for m, x, t in item.a[1]]
        bl(item.a[3])
    else:
        bl(item.a[1])


def mutant(seed):
    m = Mut(seed)
    src, desc = m.run()
    return '// mutant: mutate.py %d (%s)\n' % (seed, desc) + src, {'mutation': desc}


if __name__ == '__main__':
    src, info = mutant(int(sys.argv[1]) if len(sys.argv) > 1 else 1)
    sys.stdout.write(src)
