"""Syntax trees of the milestone-1 subset, a printer and a strict parser.

Shared by the generator, the mutator, the shrinker and the stand-in compiler.
The tree follows `RustSpec/Spec/Surface.lean`:

  types   ('int', 'u8'|'i32'|'i64'|'u64') ('bool',) ('unit',) ('named', S) ('box', T)
  places  N('var', x)  N('field', p, f)  N('deref', p)
  exprs   N('int', neg, n, suffix|None)  N('bool', b)  N('unit')  N('place', p)
          N('un', 'neg'|'not', e)  N('bin', op, a, b)   op in + - * / % == != < <= > >= && ||
          N('struct', S, [[f, e], ...])  N('box', e)  N('call', f, [e, ...])
          N('if', c, Block, Block|None)  N('block', Block)  N('assign', p, e)  N('print', e)
  stmts   N('let', mut, x, ty|None, e)  N('expr', e, semi)
  items   N('structdef', S, [(f, ty), ...])  N('drop', S, Block)
          N('fn', name, [(mut, x, ty), ...], ret|None, Block)

`paren` on a node asks the printer for redundant parentheses (it never changes
the meaning). The parser rejects everything outside the subset with ParseError.
"""

INT_TYS = ('u8', 'i32', 'i64', 'u64')
RANGE = {'u8': (0, 2**8 - 1), 'i32': (-2**31, 2**31 - 1),
         'i64': (-2**63, 2**63 - 1), 'u64': (0, 2**64 - 1)}
SIGNED = ('i32', 'i64')

T_BOOL = ('bool',)
T_UNIT = ('unit',)


def T_INT(t):
    return ('int', t)


class N:
    __slots__ = ('k', 'a', 'paren')

    def __init__(self, k, *a, paren=False):
        self.k = k
        self.a = list(a)
        self.paren = paren

    def __repr__(self):
        return 'N(%r, %s)' % (self.k, ', '.join(repr(x) for x in self.a))


class Block:
    __slots__ = ('stmts', 'tail')

    def __init__(self, stmts=None, tail=None):
        self.stmts = stmts if stmts is not None else []
        self.tail = tail

    def __repr__(self):
        return 'Block(%r, %r)' % (self.stmts, self.tail)


# ----------------------------------------------------------------------------
# Printing

def ty_str(t):
    k = t[0]
    if k == 'int':
        return t[1]
    if k == 'bool':
        return 'bool'
    if k == 'unit':
        return '()'
    if k == 'named':
        return t[1]
    if k == 'box':
        return 'Box<%s>' % ty_str(t[1])
    raise ValueError(t)


BIN_PREC = {'||': 1, '&&': 2, '==': 3, '!=': 3, '<': 3, '<=': 3, '>': 3, '>=': 3,
            '+': 4, '-': 4, '*': 5, '/': 5, '%': 5}
CMP_OPS = ('==', '!=', '<', '<=', '>', '>=')
ARITH_OPS = ('+', '-', '*', '/', '%')
P_ASSIGN, P_UNARY, P_POSTFIX, P_ATOM = 0, 6, 7, 8


def place_str(p):
    if p.k == 'var':
        return p.a[0]
    if p.k == 'field':
        base = p.a[0]
        s = place_str(base)
        if base.k == 'deref':
            s = '(' + s + ')'
        return s + '.' + p.a[1]
    if p.k == 'deref':
        return '*' + place_str(p.a[0])
    raise ValueError(p.k)


def is_blocklike(e):
    return e.k in ('if', 'block') and not e.paren


def prec(e):
    k = e.k
    if k == 'int':
        return P_UNARY if e.a[0] else P_ATOM
    if k == 'place':
        p = e.a[0]
        return {'var': P_ATOM, 'field': P_POSTFIX, 'deref': P_UNARY}[p.k]
    if k == 'un':
        return P_UNARY
    if k == 'bin':
        return BIN_PREC[e.a[0]]
    if k == 'assign':
        return P_ASSIGN
    return P_ATOM


class Printer:
    def __init__(self, indent='    '):
        self.ind = indent

    def expr(self, e, need=0, lvl=0):
        s = self.raw(e, lvl)
        if e.paren or prec(e) < need:
            s = '(' + s + ')'
        return s

    def raw(self, e, lvl):
        k, a = e.k, e.a
        if k == 'int':
            neg, n, suf = a
            return ('-' if neg else '') + str(n) + (suf or '')
        if k == 'bool':
            return 'true' if a[0] else 'false'
        if k == 'unit':
            return '()'
        if k == 'place':
            return place_str(a[0])
        if k == 'un':
            op, x = a
            s = self.expr(x, P_UNARY, lvl)
            if op == 'neg':
                if s.startswith('-'):
                    s = '(' + s + ')'
                return '-' + s
            return '!' + s
        if k == 'bin':
            op, x, y = a
            p = BIN_PREC[op]
            lneed = p + 1 if op in CMP_OPS else p
            ls = self.expr(x, lneed, lvl)
            if is_blocklike(x) and not ls.startswith('('):
                ls = '(' + ls + ')'
            rs = self.expr(y, p + 1, lvl)
            return ls + ' ' + op + ' ' + rs
        if k == 'struct':
            name, fields = a
            if not fields:
                return name + ' {}'
            return name + ' { ' + ', '.join(f + ': ' + self.expr(x, 0, lvl) for f, x in fields) + ' }'
        if k == 'box':
            return 'Box::new(' + self.expr(a[0], 0, lvl) + ')'
        if k == 'call':
            return a[0] + '(' + ', '.join(self.expr(x, 0, lvl) for x in a[1]) + ')'
        if k == 'print':
            return 'println!("{}", ' + self.expr(a[0], 0, lvl) + ')'
        if k == 'assign':
            return place_str(a[0]) + ' = ' + self.expr(a[1], P_ASSIGN, lvl)
        if k == 'block':
            return self.block(a[0], lvl)
        if k == 'if':
            return self.if_(e, lvl)
        raise ValueError(k)

    def cond(self, c, lvl):
        s = self.expr(c, 0, lvl)
        return s

    def if_(self, e, lvl):
        c, t, f = e.a
        s = 'if ' + self.cond(c, lvl) + ' ' + self.block(t, lvl)
        if f is not None:
            # `else if` when the else block is exactly one `if`
            if not f.stmts and f.tail is not None and f.tail.k == 'if' and not f.tail.paren:
                s += ' else ' + self.if_(f.tail, lvl)
            else:
                s += ' else ' + self.block(f, lvl)
        return s

    def stmt_expr(self, e, lvl):
        s = self.expr(e, 0, lvl)
        if not is_blocklike(e) and (s.startswith('{') or s.startswith('if ')):
            s = '(' + s + ')'
        return s

    def block(self, b, lvl):
        if not b.stmts and b.tail is None:
            return '{}'
        pad = self.ind * (lvl + 1)
        lines = ['{']
        for st in b.stmts:
            lines.append(pad + self.stmt(st, lvl + 1))
        if b.tail is not None:
            lines.append(pad + self.stmt_expr(b.tail, lvl + 1))
        lines.append(self.ind * lvl + '}')
        return '\n'.join(lines)

    def stmt(self, st, lvl):
        if st.k == 'let':
            mut, x, ty, e = st.a
            s = 'let ' + ('mut ' if mut else '') + x
            if ty is not None:
                s += ': ' + ty_str(ty)
            return s + ' = ' + self.expr(e, 0, lvl) + ';'
        if st.k == 'expr':
            e, semi = st.a
            return self.stmt_expr(e, lvl) + (';' if semi else '')
        raise ValueError(st.k)

    def item(self, it):
        k, a = it.k, it.a
        if k == 'structdef':
            name, fields = a
            if not fields:
                return 'struct %s {}' % name
            return 'struct %s {\n%s\n}' % (name, '\n'.join(
                '%s%s: %s,' % (self.ind, f, ty_str(t)) for f, t in fields))
        if k == 'drop':
            name, body = a
            return 'impl Drop for %s {\n%sfn drop(&mut self) %s\n}' % (
                name, self.ind, self.block(body, 1))
        if k == 'fn':
            name, params, ret, body = a
            ps = ', '.join(('mut ' if m else '') + x + ': ' + ty_str(t) for m, x, t in params)
            r = '' if ret is None else ' -> ' + ty_str(ret)
            return 'fn %s(%s)%s %s' % (name, ps, r, self.block(body, 0))
        raise ValueError(k)

    def program(self, items, header=''):
        return header + '\n\n'.join(self.item(it) for it in items) + '\n'


def print_program(items, header=''):
    return Printer().program(items, header)


# ----------------------------------------------------------------------------
# Lexing and parsing

class ParseError(Exception):
    pass


KEYWORDS = {
    'as', 'break', 'const', 'continue', 'crate', 'else', 'enum', 'extern', 'false', 'fn',
    'for', 'if', 'impl', 'in', 'let', 'loop', 'match', 'mod', 'move', 'mut', 'pub', 'ref',
    'return', 'self', 'Self', 'static', 'struct', 'super', 'trait', 'true', 'type', 'unsafe',
    'use', 'where', 'while', 'async', 'await', 'dyn', 'abstract', 'become', 'box', 'do',
    'final', 'macro', 'override', 'priv', 'typeof', 'unsized', 'virtual', 'yield', 'try',
}
# Names that rustc does not accept as a binding: prelude enum variants.
NOT_BINDABLE = {'None', 'Some', 'Ok', 'Err'}

PUNCT = ['->', '==', '!=', '<=', '>=', '&&', '||', '::',
         '{', '}', '(', ')', ',', ';', ':', '.', '=', '<', '>', '+', '-', '*', '/', '%', '!']


def lex(src):
    toks = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c in ' \t\r\n':
            i += 1
            continue
        if src.startswith('//', i):
            j = src.find('\n', i)
            i = n if j < 0 else j + 1
            continue
        if src.startswith('/*', i):
            depth, i = 1, i + 2
            while depth:
                if i >= n:
                    raise ParseError('unterminated block comment')
                if src.startswith('/*', i):
                    depth, i = depth + 1, i + 2
                elif src.startswith('*/', i):
                    depth, i = depth - 1, i + 2
                else:
                    i += 1
            continue
        if c.isdigit():
            j = i
            while j < n and src[j].isdigit():
                j += 1
            digits = src[i:j]
            k = j
            while k < n and (src[k].isalnum() or src[k] == '_'):
                k += 1
            suf = src[j:k]
            if suf and suf not in INT_TYS:
                raise ParseError('unsupported literal %r' % src[i:k])
            if len(digits) > 1 and digits[0] == '0':
                raise ParseError('literal with leading zero')
            toks.append(('int', int(digits), suf or None))
            i = k
            continue
        if c.isalpha() or c == '_':
            j = i
            while j < n and (src[j].isalnum() or src[j] == '_'):
                j += 1
            w = src[i:j]
            if not w.isascii():
                raise ParseError('non-ASCII identifier')
            if j < n and src[j] in '#"\'':
                raise ParseError('unsupported token after %r' % w)
            toks.append(('id', w) if w not in KEYWORDS else ('kw', w))
            i = j
            continue
        if c == '"':
            j = src.find('"', i + 1)
            if j < 0:
                raise ParseError('unterminated string')
            toks.append(('str', src[i + 1:j]))
            i = j + 1
            continue
        for p in PUNCT:
            if src.startswith(p, i):
                toks.append(('p', p))
                i += len(p)
                break
        else:
            raise ParseError('unexpected character %r' % c)
    toks.append(('eof',))
    return toks


class Parser:
    def __init__(self, src):
        self.t = lex(src)
        self.i = 0

    def peek(self, k=0):
        return self.t[self.i + k]

    def is_p(self, p, k=0):
        t = self.peek(k)
        return t[0] == 'p' and t[1] == p

    def is_kw(self, w, k=0):
        t = self.peek(k)
        return t[0] == 'kw' and t[1] == w

    def next(self):
        t = self.t[self.i]
        self.i += 1
        return t

    def expect_p(self, p):
        t = self.next()
        if t != ('p', p):
            raise ParseError('expected %r, found %r' % (p, t))

    def expect_kw(self, w):
        t = self.next()
        if t != ('kw', w):
            raise ParseError('expected %r, found %r' % (w, t))

    def ident(self, binding=False):
        t = self.next()
        if t[0] != 'id' or t[1] == '_':
            raise ParseError('expected identifier, found %r' % (t,))
        if binding and t[1] in NOT_BINDABLE:
            raise ParseError('%s cannot be bound' % t[1])
        return t[1]

    # ---- items
    def program(self):
        items = []
        while self.peek()[0] != 'eof':
            items.append(self.item())
        return items

    def item(self):
        if self.is_kw('struct'):
            self.next()
            name = self.ident()
            self.expect_p('{')
            fields = []
            while not self.is_p('}'):
                f = self.ident()
                self.expect_p(':')
                fields.append((f, self.ty()))
                if not self.is_p('}'):
                    self.expect_p(',')
            self.expect_p('}')
            return N('structdef', name, fields)
        if self.is_kw('fn'):
            self.next()
            name = self.ident()
            self.expect_p('(')
            params = []
            while not self.is_p(')'):
                mut = False
                if self.is_kw('mut'):
                    self.next()
                    mut = True
                x = self.ident(binding=True)
                self.expect_p(':')
                params.append((mut, x, self.ty()))
                if not self.is_p(')'):
                    self.expect_p(',')
            self.expect_p(')')
            ret = None
            if self.is_p('->'):
                self.next()
                ret = self.ty()
            body = self.block()
            return N('fn', name, params, ret, body)
        raise ParseError('unsupported item at %r' % (self.peek(),))

    def ty(self):
        t = self.next()
        if t[0] == 'p' and t[1] == '(':
            self.expect_p(')')
            return T_UNIT
        if t[0] != 'id':
            raise ParseError('expected type, found %r' % (t,))
        w = t[1]
        if w in INT_TYS:
            return ('int', w)
        if w == 'bool':
            return T_BOOL
        if w == 'Box':
            self.expect_p('<')
            inner = self.ty()
            self.expect_p('>')
            return ('box', inner)
        if self.is_p('<'):
            raise ParseError('generic type')
        return ('named', w)

    # ---- blocks and statements
    def block(self):
        self.expect_p('{')
        b = Block()
        while not self.is_p('}'):
            if self.is_p(';'):
                raise ParseError('empty statement')
            if self.is_kw('let'):
                self.next()
                mut = False
                if self.is_kw('mut'):
                    self.next()
                    mut = True
                x = self.ident(binding=True)
                ty = None
                if self.is_p(':'):
                    self.next()
                    ty = self.ty()
                if not self.is_p('='):
                    raise ParseError('`let` without a value')
                self.next()
                e = self.expr(True)
                self.expect_p(';')
                b.stmts.append(N('let', mut, x, ty, e))
                continue
            if self.is_kw('if') or self.is_p('{'):
                e = self.blocklike()
                if self.is_p(';'):
                    self.next()
                    b.stmts.append(N('expr', e, True))
                elif self.is_p('}'):
                    b.tail = e
                else:
                    b.stmts.append(N('expr', e, False))
                continue
            e = self.expr(True)
            if self.is_p(';'):
                self.next()
                b.stmts.append(N('expr', e, True))
            elif self.is_p('}'):
                b.tail = e
            else:
                raise ParseError('expected `;` or `}`, found %r' % (self.peek(),))
        self.expect_p('}')
        return b

    def blocklike(self):
        if self.is_kw('if'):
            self.next()
            c = self.expr(False)
            t = self.block()
            f = None
            if self.is_kw('else'):
                self.next()
                if self.is_kw('if'):
                    f = Block([], self.blocklike())
                else:
                    f = self.block()
            return N('if', c, t, f)
        return N('block', self.block())

    # ---- expressions; `structs` is False in an `if` condition
    def expr(self, structs):
        lhs = self.binary(1, structs)
        if self.is_p('='):
            self.next()
            if lhs.k != 'place' or lhs.paren:
                raise ParseError('assignment to a non-place')
            rhs = self.expr(structs)
            return N('assign', lhs.a[0], rhs)
        return lhs

    def binop(self):
        t = self.peek()
        if t[0] == 'p' and t[1] in BIN_PREC:
            return t[1]
        return None

    def binary(self, minp, structs):
        lhs = self.unary(structs)
        last_cmp = False
        while True:
            op = self.binop()
            if op is None or BIN_PREC[op] < minp:
                return lhs
            p = BIN_PREC[op]
            self.next()
            if op in CMP_OPS:
                if last_cmp:
                    raise ParseError('comparison operators cannot be chained')
                rhs = self.binary(p + 1, structs)
                lhs = N('bin', op, lhs, rhs)
                last_cmp = True
                if self.binop() in CMP_OPS:
                    raise ParseError('comparison operators cannot be chained')
            else:
                rhs = self.binary(p + 1, structs)
                lhs = N('bin', op, lhs, rhs)
                last_cmp = False

    def unary(self, structs):
        if self.is_p('-'):
            self.next()
            t = self.peek()
            if t[0] == 'int':
                self.next()
                e = N('int', True, t[1], t[2])
                return self.postfix_check(e)
            return N('un', 'neg', self.unary(structs))
        if self.is_p('!'):
            self.next()
            return N('un', 'not', self.unary(structs))
        if self.is_p('*'):
            self.next()
            inner = self.unary(structs)
            if inner.k != 'place' or inner.paren:
                raise ParseError('deref of a non-place')
            return N('place', N('deref', inner.a[0]))
        return self.postfix(structs)

    def postfix_check(self, e):
        if self.is_p('.') or self.is_p('('):
            raise ParseError('field or call on a non-place')
        return e

    def postfix(self, structs):
        e = self.primary(structs)
        while self.is_p('.'):
            self.next()
            if e.k != 'place':
                raise ParseError('place inside a temporary')
            t = self.next()
            if t[0] != 'id':
                raise ParseError('expected field name, found %r' % (t,))
            base = e.a[0]
            e = N('place', N('field', base, t[1]))
        if self.is_p('('):
            raise ParseError('call of a non-name')
        return e

    def primary(self, structs):
        t = self.peek()
        if t[0] == 'int':
            self.next()
            return N('int', False, t[1], t[2])
        if t[0] == 'kw' and t[1] in ('true', 'false'):
            self.next()
            return N('bool', t[1] == 'true')
        if t[0] == 'kw' and t[1] == 'self':
            self.next()
            return N('place', N('var', 'self'))
        if t[0] == 'kw' and t[1] == 'if':
            return self.blocklike()
        if t == ('p', '{'):
            return self.blocklike()
        if t == ('p', '('):
            self.next()
            if self.is_p(')'):
                self.next()
                return N('unit')
            e = self.expr(True)
            self.expect_p(')')
            e.paren = True
            if e.k == 'place':
                # `(x).f` and `(*b).f` are places
                e2 = N('place', e.a[0])
                return e2
            return e
        if t[0] == 'id':
            name = t[1]
            if name == 'Box' and self.is_p('::', 1):
                self.next()
                self.next()
                if self.ident() != 'new':
                    raise ParseError('only Box::new is supported')
                self.expect_p('(')
                e = self.expr(True)
                self.expect_p(')')
                return N('box', e)
            if name == 'println' and self.is_p('!', 1):
                self.next()
                self.next()
                self.expect_p('(')
                s = self.next()
                if s != ('str', '{}'):
                    raise ParseError('only println!("{}", e) is supported')
                self.expect_p(',')
                e = self.expr(True)
                self.expect_p(')')
                return N('print', e)
            if self.is_p('!', 1):
                raise ParseError('macro %s! is not supported' % name)
            if self.is_p('::', 1):
                raise ParseError('paths are not supported')
            self.next()
            if self.is_p('('):
                self.next()
                args = []
                while not self.is_p(')'):
                    args.append(self.expr(True))
                    if not self.is_p(')'):
                        self.expect_p(',')
                self.expect_p(')')
                return N('call', name, args)
            if structs and self.is_p('{'):
                self.next()
                fields = []
                while not self.is_p('}'):
                    f = self.ident()
                    self.expect_p(':')
                    fields.append([f, self.expr(True)])
                    if not self.is_p('}'):
                        self.expect_p(',')
                self.expect_p('}')
                return N('struct', name, fields)
            if name == '_':
                raise ParseError('`_` is not a variable')
            return N('place', N('var', name))
        raise ParseError('unexpected %r' % (t,))


def parse_program(src):
    # The only `&` the subset has is in `fn drop(&mut self)`. Check the exact
    # spelling here and replace it by a word the parser recognises.
    import re
    pat = re.compile(r'fn\s+drop\s*\(\s*&\s*mut\s+self\s*\)')
    src2 = pat.sub('fn drop(__drop_self__)', src)
    stripped = _strip_comments(src2)
    if '&' in stripped.replace('&&', ''):
        raise ParseError('references are not supported')
    if '|' in stripped.replace('||', ''):
        raise ParseError('closures are not supported')
    p = Parser(src2)
    items = []
    while p.peek()[0] != 'eof':
        if p.is_kw('impl'):
            p.next()
            if p.ident() != 'Drop':
                raise ParseError('only `impl Drop for` is supported')
            p.expect_kw('for')
            name = p.ident()
            p.expect_p('{')
            p.expect_kw('fn')
            if p.ident() != 'drop':
                raise ParseError('expected fn drop')
            p.expect_p('(')
            if p.next() != ('id', '__drop_self__'):
                raise ParseError('expected `&mut self`')
            p.expect_p(')')
            body = p.block()
            p.expect_p('}')
            items.append(N('drop', name, body))
        else:
            items.append(p.item())
    return items


def _strip_comments(src):
    out = []
    i, n = 0, len(src)
    while i < n:
        if src.startswith('//', i):
            j = src.find('\n', i)
            i = n if j < 0 else j
            continue
        if src.startswith('/*', i):
            depth, i = 1, i + 2
            while depth and i < n:
                if src.startswith('/*', i):
                    depth, i = depth + 1, i + 2
                elif src.startswith('*/', i):
                    depth, i = depth - 1, i + 2
                else:
                    i += 1
            out.append(' ')
            continue
        if src[i] == '"':
            j = src.find('"', i + 1)
            j = n if j < 0 else j + 1
            out.append(src[i:j])
            i = j
            continue
        out.append(src[i])
        i += 1
    return ''.join(out)


# ----------------------------------------------------------------------------
# Walking

def walk_blocks(items):
    """Yield every Block in the program (including nested ones)."""
    out = []

    def ex(e):
        if e is None:
            return
        k, a = e.k, e.a
        if k in ('un',):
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
            ex(a[1])
        elif k == 'block':
            bl(a[0])
        elif k == 'if':
            ex(a[0]); bl(a[1])
            if a[2] is not None:
                bl(a[2])

    def bl(b):
        out.append(b)
        for st in b.stmts:
            if st.k == 'let':
                ex(st.a[3])
            else:
                ex(st.a[0])
        ex(b.tail)

    for it in items:
        if it.k == 'drop':
            bl(it.a[1])
        elif it.k == 'fn':
            bl(it.a[3])
    return out


def walk_exprs(items):
    """Yield (expr, setter) for every expression; setter(new) replaces it."""
    out = []

    def visit(e, setter):
        if e is None:
            return
        out.append((e, setter))
        k, a = e.k, e.a
        if k == 'un':
            visit(a[1], lambda v, a=a: a.__setitem__(1, v))
        elif k == 'bin':
            visit(a[1], lambda v, a=a: a.__setitem__(1, v))
            visit(a[2], lambda v, a=a: a.__setitem__(2, v))
        elif k == 'struct':
            for fe in a[1]:
                visit(fe[1], lambda v, fe=fe: fe.__setitem__(1, v))
        elif k in ('box', 'print'):
            visit(a[0], lambda v, a=a: a.__setitem__(0, v))
        elif k == 'call':
            args = a[1]
            for i in range(len(args)):
                visit(args[i], lambda v, args=args, i=i: args.__setitem__(i, v))
        elif k == 'assign':
            visit(a[1], lambda v, a=a: a.__setitem__(1, v))
        elif k == 'block':
            bl(a[0])
        elif k == 'if':
            visit(a[0], lambda v, a=a: a.__setitem__(0, v))
            bl(a[1])
            if a[2] is not None:
                bl(a[2])

    def bl(b):
        for st in b.stmts:
            if st.k == 'let':
                visit(st.a[3], lambda v, st=st: st.a.__setitem__(3, v))
            else:
                visit(st.a[0], lambda v, st=st: st.a.__setitem__(0, v))
        if b.tail is not None:
            visit(b.tail, lambda v, b=b: setattr(b, 'tail', v))

    for it in items:
        if it.k == 'drop':
            bl(it.a[1])
        elif it.k == 'fn':
            bl(it.a[3])
    return out
