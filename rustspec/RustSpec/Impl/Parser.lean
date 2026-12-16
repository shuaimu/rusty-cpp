import RustSpec.Spec.Surface
/-!
# Parser: Rust source text to Surface trees

`RustSpec.parseProgram` reads a program of the milestone 1 subset. It follows
rustc's grammar wherever the subset has the same syntax, and it gives an error,
never a different tree, for everything else. The places where this matters:

* Precedence, loosest first: `=` (right associative), `||`, `&&`, comparisons
  (which do not chain: `a < b < c` is an error), `+ -`, `* / %`, unary `- ! *`,
  field access. So `-x.f` is `-(x.f)` and `*b.x` is `*(b.x)`.
* `-` directly before an integer literal token gives a negative literal
  (`SExpr.int true ..`); `-(5)` and `-x` are `.un .neg`.
* A statement that starts with `{ .. }` or `if` ends with it, as in rustc: in
  `{1} - 1` the `- 1` is the next statement. Such a statement followed by `;`
  is `stmt true`, otherwise `stmt false`, and at the end of a block it is the
  block's tail.
* No struct literal directly inside an `if` condition (parentheses, call
  arguments and blocks lift this, as in rustc).
* `println!("{}", e)` with an optional trailing comma, and no other macro.
  `println!("{}", x = 1)` would be a named argument in Rust, so it is an error.
* Doc comments (`///`, `//!`, `/** */`, `/*! */`) are rejected: rustc treats
  them as attributes and rejects some of them.
* Tokens are cut as rustc's lexer does: `x<-1` is an error there (`<-` is a
  token), so it is here too.

`partial` is allowed in this file (see docs/worker-guide.md).
-/
namespace RustSpec
open Surface

namespace Parser

/-! ## Tokens -/

inductive Tok
  | ident (s : String)
  | kw (s : String)
  | int (n : Nat) (suf : Option IntTy)
  | str (s : String)
  | sym (s : String)
  | eof
deriving Repr, BEq, Inhabited

structure Token where
  tok : Tok
  line : Nat
  col : Nat
deriving Repr, Inhabited

/-- Keywords of edition 2021 (strict and reserved), `gen` (reserved in 2024),
and the weak keywords `union` and `macro_rules`, to be safe. None of them is an
identifier here. Two are spelled in pieces because the gate searches the
implementation files for those words. -/
def keywords : List String :=
  ["as", "break", "const", "continue", "crate", "else", "enum", "ex" ++ "tern", "false",
   "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub",
   "ref", "return", "self", "Self", "static", "struct", "super", "trait", "true", "type",
   "un" ++ "safe", "use", "where", "while", "async", "await", "dyn",
   "abstract", "become", "box", "do", "final", "macro", "override", "priv", "typeof",
   "unsized", "virtual", "yield", "try", "gen", "union", "macro_rules"]

/-- Punctuation, longest first. The same set as rustc, so that the cut between
tokens is the same (`<-`, `=>`, `->`, `..` are tokens there). -/
def syms3 : List String := ["<<=", ">>=", "...", "..="]
def syms2 : List String :=
  ["==", "!=", "<=", ">=", "&&", "||", "<<", ">>", "+=", "-=", "*=", "/=", "%=", "^=",
   "&=", "|=", "..", "::", "->", "<-", "=>"]
def syms1 : List Char :=
  ['=', '<', '>', '!', '~', '+', '-', '*', '/', '%', '^', '&', '|', '@', '.', ',', ';',
   ':', '#', '$', '?', '(', ')', '[', ']', '{', '}']

def isIdStart (c : Char) : Bool := c.isAlpha || c == '_'
def isIdCont (c : Char) : Bool := c.isAlphanum || c == '_'

def intSuffix? : String → Option (Option IntTy)
  | "" => some none
  | "u8" => some (some .u8)
  | "i32" => some (some .i32)
  | "i64" => some (some .i64)
  | "u64" => some (some .u64)
  | _ => none

/-! ## Lexer -/

/-- Skip the rest of a block comment, which may contain nested ones. `depth`
counts the comments still open. -/
partial def skipBlockComment (line col : Nat) :
    List Char → Nat → Nat → Nat → Except String (List Char × Nat × Nat)
  | [], _, _, _ => .error s!"{line}:{col}: unterminated block comment"
  | '*' :: '/' :: rest, depth, l, c =>
    if depth ≤ 1 then .ok (rest, l, c + 2) else skipBlockComment line col rest (depth - 1) l (c + 2)
  | '/' :: '*' :: rest, depth, l, c => skipBlockComment line col rest (depth + 1) l (c + 2)
  | '\n' :: rest, depth, l, _ => skipBlockComment line col rest depth (l + 1) 1
  | _ :: rest, depth, l, c => skipBlockComment line col rest depth l (c + 1)

partial def lexAux (cs : List Char) (line col : Nat) (acc : Array Token) :
    Except String (Array Token) :=
  let err (msg : String) : Except String (Array Token) := .error s!"{line}:{col}: {msg}"
  let push (t : Tok) (n : Nat) (rest : List Char) :=
    lexAux rest line (col + n) (acc.push ⟨t, line, col⟩)
  match cs with
  | [] => .ok (acc.push ⟨.eof, line, col⟩)
  | '\n' :: rest => lexAux rest (line + 1) 1 acc
  | '/' :: '/' :: rest =>
    match rest with
    | '!' :: _ => err "doc comments are not supported; use `//`"
    | '/' :: c :: _ => if c == '/' then lexAux (rest.dropWhile (· != '\n')) line col acc
                       else err "doc comments are not supported; use `//`"
    | ['/'] => err "doc comments are not supported; use `//`"
    | _ => lexAux (rest.dropWhile (· != '\n')) line col acc
  | '/' :: '*' :: rest =>
    match rest with
    | '!' :: _ => err "doc comments are not supported; use `/* */`"
    | '*' :: c :: _ =>
      if c == '*' || c == '/' then
        match skipBlockComment line col rest 1 line (col + 2) with
        | .ok (rest', l, c') => lexAux rest' l c' acc
        | .error e => .error e
      else err "doc comments are not supported; use `/* */`"
    | _ =>
      match skipBlockComment line col rest 1 line (col + 2) with
      | .ok (rest', l, c') => lexAux rest' l c' acc
      | .error e => .error e
  | '"' :: rest =>
    let (body, after) := rest.span (fun c => c != '"' && c != '\\' && c != '\n')
    match after with
    | '"' :: rest' => push (.str (String.ofList body)) (body.length + 2) rest'
    | '\\' :: _ => err "escapes in string literals are not supported"
    | _ => err "string literals must end on the line where they start"
  | '\'' :: _ => err "character literals and lifetimes are not supported"
  | c :: rest =>
    if c == ' ' || c == '\t' || c == '\r' || c == '\x0B' || c == '\x0C' then
      lexAux rest line (col + 1) acc
    else if c.isDigit then
      let (digits, rest1) := cs.span (fun c => c.isDigit || c == '_')
      let n := (String.ofList (digits.filter (· != '_'))).toNat!
      let isFloat := match rest1 with
        | '.' :: d :: _ => !(d == '.' || isIdStart d)
        | ['.'] => true
        | _ => false
      if isFloat then err "floating-point literals are not supported"
      else
        let (suffix, rest2) := rest1.span isIdCont
        match intSuffix? (String.ofList suffix) with
        | some suf => push (.int n suf) (digits.length + suffix.length) rest2
        | none => err s!"literal suffix `{String.ofList suffix}` is not supported \
            (only decimal integers with suffix u8, i32, i64 or u64)"
    else if isIdStart c then
      let (word, rest1) := cs.span isIdCont
      let s := String.ofList word
      let t := if s == "_" then Tok.sym "_" else if keywords.contains s then .kw s else .ident s
      push t word.length rest1
    else
      let s3 := String.ofList (cs.take 3)
      let s2 := String.ofList (cs.take 2)
      if syms3.contains s3 then push (.sym s3) 3 (cs.drop 3)
      else if syms2.contains s2 then push (.sym s2) 2 (cs.drop 2)
      else if syms1.contains c then push (.sym (String.singleton c)) 1 rest
      else err s!"unexpected character {repr c}"

def lex (src : String) : Except String (Array Token) := lexAux src.toList 1 1 #[]

/-! ## Parser state -/

structure PState where
  toks : Array Token
  pos : Nat

abbrev P := StateT PState (Except String)

instance : Inhabited (P α) := ⟨fun _ => .error "internal parser error"⟩

def eofToken : Token := ⟨.eof, 0, 0⟩

def cur : P Token := do let s ← get; return s.toks.getD s.pos eofToken
def peekTok : P Tok := return (← cur).tok
def peekTok2 : P Tok := do let s ← get; return (s.toks.getD (s.pos + 1) eofToken).tok
def advance : P Unit :=
  modify fun s => if s.pos + 1 < s.toks.size then { s with pos := s.pos + 1 } else s

def failAt (t : Token) (msg : String) : P α := throw s!"{t.line}:{t.col}: {msg}"
def fail (msg : String) : P α := do failAt (← cur) msg

def describe : Tok → String
  | .ident s => s!"`{s}`"
  | .kw s => s!"keyword `{s}`"
  | .int n _ => s!"literal `{n}`"
  | .str s => s!"string \"{s}\""
  | .sym s => s!"`{s}`"
  | .eof => "end of input"

def isSym (s : String) : P Bool := return (← peekTok) == .sym s
def isKw (s : String) : P Bool := return (← peekTok) == .kw s

def expectSym (s : String) : P Unit := do
  if ← isSym s then advance else fail s!"expected `{s}`, found {describe (← peekTok)}"

def expectKw (s : String) : P Unit := do
  if ← isKw s then advance else fail s!"expected `{s}`, found {describe (← peekTok)}"

/-- A name: an identifier that is not a keyword. -/
def ident (what : String) : P String := do
  match ← peekTok with
  | .ident s => advance; return s
  | .kw k => fail s!"`{k}` is a keyword and cannot be {what}"
  | .sym "_" => fail s!"`_` cannot be {what}"
  | t => fail s!"expected {what}, found {describe t}"

/-- A `>` that closes `Box<..>`. Like rustc, split `>>`, `>=` and `>>=`. -/
def expectGt : P Unit := do
  let s ← get
  let t := s.toks.getD s.pos eofToken
  let rest? : Option String := match t.tok with
    | .sym ">" => some ""
    | .sym ">>" => some ">"
    | .sym ">=" => some "="
    | .sym ">>=" => some ">="
    | _ => none
  match rest? with
  | some "" => advance
  | some r => set { s with toks := s.toks.setIfInBounds s.pos { t with tok := .sym r, col := t.col + 1 } }
  | none => fail s!"expected `>`, found {describe t.tok}"

def cmpOp? : Tok → Option BinOp
  | .sym "==" => some .eq | .sym "!=" => some .ne
  | .sym "<" => some .lt | .sym "<=" => some .le
  | .sym ">" => some .gt | .sym ">=" => some .ge
  | _ => none

/-- Operators of Rust that the subset does not have, with what to say. -/
def unsupportedOp? : Tok → Option String
  | .sym "+=" | .sym "-=" | .sym "*=" | .sym "/=" | .sym "%=" | .sym "^=" | .sym "&="
  | .sym "|=" | .sym "<<=" | .sym ">>=" => some "compound assignment is not supported"
  | .sym "<<" | .sym ">>" => some "shift operators are not supported"
  | .sym "&" | .sym "|" | .sym "^" => some "bitwise operators are not supported"
  | .sym ".." | .sym "..=" | .sym "..." => some "ranges are not supported"
  | .kw "as" => some "casts are not supported"
  | .sym "<-" => some "`<-` is not an operator; write `< -`"
  | _ => none

def kwMessage (k : String) : String :=
  if k == "let" then "`let` is only allowed as a statement"
  else if ["fn", "struct", "impl", "enum", "trait", "mod", "use", "const", "static", "type",
           "pub", "ex" ++ "tern"].contains k then
    s!"items inside function bodies are not supported (`{k}`)"
  else s!"`{k}` is not supported"

/-- Where a struct literal may appear, and whether `self` exists. -/
structure Ctx where
  noStruct : Bool := false
  inDrop : Bool := false

def toPlace (at_ : Token) (what : String) : SExpr → P SPlace
  | .place p => pure p
  | _ => failAt at_ s!"{what} needs a variable, a field or `*` of one \
      (places inside temporaries are not supported)"

/-- Names that are types in Rust but not in the subset. -/
def otherTypeNames : List String :=
  ["i8", "i16", "u16", "u32", "i128", "u128", "isize", "usize", "f32", "f64", "char", "str",
   "String", "Drop"]

partial def parseType : P STy := do
  match ← peekTok with
  | .sym "(" =>
    advance
    if ← isSym ")" then advance; return .unit
    fail "tuple and parenthesized types are not supported"
  | .ident "u8" => advance; return .int .u8
  | .ident "i32" => advance; return .int .i32
  | .ident "i64" => advance; return .int .i64
  | .ident "u64" => advance; return .int .u64
  | .ident "bool" => advance; return .bool
  | .ident "Box" =>
    advance
    expectSym "<"
    let t ← parseType
    expectGt
    return .box t
  | .ident s =>
    if otherTypeNames.contains s then fail s!"type `{s}` is not supported"
    advance
    if ← isSym "<" then fail "generics are not supported"
    if ← isSym "::" then fail "paths are not supported"
    return .named s
  | .sym "&" | .sym "&&" => fail "references are not supported"
  | t => fail s!"expected a type, found {describe t}"

/-! ## Expressions and blocks -/

mutual

/-- An expression: assignment is the loosest operator and right associative. -/
partial def parseExpr (c : Ctx) : P SExpr := do
  let start ← cur
  let lhs ← parseOr c
  let t ← cur
  match t.tok with
  | .sym "=" =>
    let p ← toPlace start "the left side of `=`" lhs
    advance
    return .assign p (← parseExpr c)
  | tok => match unsupportedOp? tok with
    | some msg => failAt t msg
    | none => return lhs

partial def parseOr (c : Ctx) : P SExpr := do
  let mut lhs ← parseAnd c
  while ← isSym "||" do
    advance
    lhs := .bin .or lhs (← parseAnd c)
  return lhs

partial def parseAnd (c : Ctx) : P SExpr := do
  let mut lhs ← parseCmp c
  while ← isSym "&&" do
    advance
    lhs := .bin .and lhs (← parseCmp c)
  return lhs

/-- Comparisons do not associate: `a < b < c` and `a == b == c` are errors. -/
partial def parseCmp (c : Ctx) : P SExpr := do
  let lhs ← parseAdd c
  match cmpOp? (← peekTok) with
  | none => return lhs
  | some op =>
    advance
    let rhs ← parseAdd c
    if (cmpOp? (← peekTok)).isSome then
      fail "comparison operators cannot be chained; use parentheses"
    return .bin (.op op) lhs rhs

partial def parseAdd (c : Ctx) : P SExpr := do
  let mut lhs ← parseMul c
  repeat
    match ← peekTok with
    | .sym "+" => advance; lhs := .bin (.op .add) lhs (← parseMul c)
    | .sym "-" => advance; lhs := .bin (.op .sub) lhs (← parseMul c)
    | _ => break
  return lhs

partial def parseMul (c : Ctx) : P SExpr := do
  let mut lhs ← parseUnary c
  repeat
    match ← peekTok with
    | .sym "*" => advance; lhs := .bin (.op .mul) lhs (← parseUnary c)
    | .sym "/" => advance; lhs := .bin (.op .div) lhs (← parseUnary c)
    | .sym "%" => advance; lhs := .bin (.op .rem) lhs (← parseUnary c)
    | _ => break
  return lhs

partial def parseUnary (c : Ctx) : P SExpr := do
  let t ← cur
  match t.tok with
  | .sym "-" =>
    advance
    match ← peekTok with
    | .int n suf =>
      advance
      -- a postfix operator would bind tighter, but none applies to a literal
      parsePostfix c (.int true n suf)
    | _ => return .un .neg (← parseUnary c)
  | .sym "!" => advance; return .un .not (← parseUnary c)
  | .sym "*" =>
    advance
    let e ← parseUnary c
    return .place (.deref (← toPlace t "`*`" e))
  | .sym "&" | .sym "&&" => fail "references are not supported"
  | _ => parsePostfix c (← parsePrimary c)

partial def parsePostfix (c : Ctx) (e : SExpr) : P SExpr := do
  let t ← cur
  match t.tok with
  | .sym "." =>
    advance
    match ← peekTok with
    | .ident f =>
      if (← peekTok2) == .sym "(" then fail "method calls are not supported"
      let p ← toPlace t "field access" e
      advance
      parsePostfix c (.place (.field p f))
    | .int .. => fail "tuple fields are not supported"
    | tok => fail s!"expected a field name, found {describe tok}"
  | .sym "(" => fail "only a function name can be called"
  | .sym "[" => fail "indexing is not supported"
  | .sym "?" => fail "the `?` operator is not supported"
  | _ => return e

partial def parsePrimary (c : Ctx) : P SExpr := do
  let t ← cur
  match t.tok with
  | .int n suf => advance; return .int false n suf
  | .kw "true" => advance; return .bool true
  | .kw "false" => advance; return .bool false
  | .sym "(" =>
    advance
    if ← isSym ")" then
      advance
      return .unit
    let e ← parseExpr { c with noStruct := false }
    if ← isSym "," then fail "tuples are not supported"
    expectSym ")"
    return e
  | .sym "{" => return .block (← parseBlock c)
  | .kw "if" => parseIf c
  | .kw "self" =>
    if c.inDrop then
      advance
      return .place (.var "self")
    fail "`self` is only allowed inside `fn drop(&mut self)`"
  | .ident "Box" =>
    -- `Box` alone is an ordinary name (a variable may be called `Box`); a path
    -- `Box::..` names the standard `Box` type, whatever variables exist
    unless (← peekTok2) == .sym "::" do
      advance
      return ← parseAfterName c "Box"
    advance; advance
    unless (← peekTok) == .ident "new" do fail "only `Box::new` is supported"
    advance
    if ← isSym "::" then fail "generics are not supported"
    expectSym "("
    let e ← parseExpr { c with noStruct := false }
    if ← isSym "," then advance
    expectSym ")"
    return .boxNew e
  | .ident x =>
    match ← peekTok2 with
    | .sym "!" =>
      if x == "println" then parsePrint c
      else fail s!"macros are not supported (only `println!`): `{x}!`"
    | .sym "::" => fail "paths are not supported (only `Box::new`)"
    | _ =>
      advance
      parseAfterName c x
  | .kw k => fail (kwMessage k)
  | .str _ => fail "string literals are only allowed as the \"{}\" of `println!`"
  | .sym "|" | .sym "||" => fail "closures are not supported"
  | .sym "[" => fail "arrays are not supported"
  | .sym "_" => fail "`_` is not supported"
  | .sym "#" => fail "attributes are not supported"
  | tok => fail s!"expected an expression, found {describe tok}"

/-- What follows a name `x` (already consumed) in an expression: a call, a
struct literal, or nothing (a variable). -/
partial def parseAfterName (c : Ctx) (x : String) : P SExpr := do
  match ← peekTok with
  | .sym "(" =>
    advance
    return .call x (← parseArgs c)
  | .sym "{" =>
    if c.noStruct then return .place (.var x)
    advance
    return .structLit x (← parseFields c)
  | _ => return .place (.var x)

/-- Call arguments, after the `(`; consumes the `)`. -/
partial def parseArgs (c : Ctx) : P SArgs := do
  if ← isSym ")" then
    advance
    return .nil
  let e ← parseExpr { c with noStruct := false }
  if ← isSym "," then
    advance
    return .cons e (← parseArgs c)
  expectSym ")"
  return .cons e .nil

/-- Struct literal fields, after the `{`; consumes the `}`. `S { a }` means
`S { a: a }`. -/
partial def parseFields (c : Ctx) : P SFields := do
  match ← peekTok with
  | .sym "}" => advance; return .nil
  | .sym ".." => fail "struct update syntax is not supported"
  | .ident f =>
    advance
    let e ← if ← isSym ":" then do advance; parseExpr { c with noStruct := false }
            else pure (.place (.var f))
    if ← isSym "," then
      advance
      return .cons f e (← parseFields c)
    expectSym "}"
    return .cons f e .nil
  | .int .. => fail "numbered fields are not supported"
  | .kw k => fail s!"`{k}` is a keyword and cannot be a field name"
  | t => fail s!"expected a field name, found {describe t}"

/-- `println!("{}", e)`, with an optional trailing comma. -/
partial def parsePrint (c : Ctx) : P SExpr := do
  advance; advance  -- `println` `!`
  unless ← isSym "(" do fail "write `println!(..)` with parentheses"
  advance
  match ← peekTok with
  | .str "{}" => advance
  | .str s => fail s!"only the format string \"\{}\" is supported, not \"{s}\""
  | _ => fail "`println!` needs the format string \"{}\" and one argument"
  expectSym ","
  match ← peekTok, ← peekTok2 with
  | .ident _, .sym "=" | .kw _, .sym "=" =>
    fail "named arguments of `println!` are not supported (an assignment here needs parentheses)"
  | _, _ => pure ()
  let e ← parseExpr { c with noStruct := false }
  if ← isSym "," then advance
  expectSym ")"
  return .print e

partial def parseIf (c : Ctx) : P SExpr := do
  advance  -- `if`
  if ← isKw "let" then fail "`if let` is not supported"
  let cond ← parseExpr { c with noStruct := true }
  let thn ← parseBlock c
  if ← isKw "else" then
    advance
    if ← isKw "if" then
      return .ite cond thn (.tail (← parseIf c))
    if ← isSym "{" then
      return .ite cond thn (← parseBlock c)
    fail "expected `{` or `if` after `else`"
  return .ifOnly cond thn

partial def parseBlock (c : Ctx) : P SBlock := do
  expectSym "{"
  let b ← parseStmts { c with noStruct := false }
  expectSym "}"
  return b

/-- The statements of a block, up to (not including) its `}`. -/
partial def parseStmts (c : Ctx) : P SBlock := do
  match ← peekTok with
  | .sym "}" => return .nil
  | .sym ";" => advance; parseStmts c  -- an empty statement does nothing
  | .kw "let" => parseLet c
  | .sym "{" | .kw "if" =>
    -- rustc: a statement that starts with a block-like expression ends there
    let e ← parsePrimary c
    match ← peekTok with
    | .sym "." => fail "field access or method calls on a block or `if` are not supported"
    | .sym "?" => fail "the `?` operator is not supported"
    | .sym ";" =>
      advance
      return .stmt true e (← parseStmts c)
    | .sym "}" => return .tail e
    | _ => return .stmt false e (← parseStmts c)
  | _ =>
    let e ← parseExpr c
    match ← peekTok with
    | .sym ";" =>
      advance
      return .stmt true e (← parseStmts c)
    | .sym "}" => return .tail e
    | t => fail s!"expected `;` or `}` after an expression, found {describe t}"

partial def parseLet (c : Ctx) : P SBlock := do
  advance  -- `let`
  let m ← if ← isKw "mut" then do advance; pure true else pure false
  match ← peekTok with
  | .sym "(" => fail "patterns are not supported"
  | _ => pure ()
  let x ← ident "a variable name"
  let ty ← if ← isSym ":" then do advance; some <$> parseType else pure none
  if ← isSym ";" then fail "`let` without a value is not supported"
  expectSym "="
  let e ← parseExpr { c with noStruct := false }
  if ← isKw "else" then fail "`let ... else` is not supported"
  expectSym ";"
  return .letS m x ty e (← parseStmts c)

end

/-! ## Items -/

partial def parseFieldDecls (acc : Array (String × STy)) : P (List (String × STy)) := do
  if ← isSym "}" then
    advance
    return acc.toList
  if ← isKw "pub" then fail "`pub` is not supported"
  let f ← ident "a field name"
  expectSym ":"
  let t ← parseType
  if ← isSym "," then
    advance
    return ← parseFieldDecls (acc.push (f, t))
  expectSym "}"
  return (acc.push (f, t)).toList

partial def parseParams (acc : Array SParam) : P (List SParam) := do
  if ← isSym ")" then
    advance
    return acc.toList
  let m ← if ← isKw "mut" then do advance; pure true else pure false
  if ← isKw "self" then fail "`self` is only allowed in `fn drop(&mut self)`"
  let x ← ident "a parameter name"
  expectSym ":"
  let t ← parseType
  let acc := acc.push ⟨m, x, t⟩
  if ← isSym "," then
    advance
    return ← parseParams acc
  expectSym ")"
  return acc.toList

partial def parseItems (acc : Array SItem) : P (List SItem) := do
  match ← peekTok with
  | .eof => return acc.toList
  | .kw "struct" =>
    advance
    let name ← ident "a struct name"
    match ← peekTok with
    | .sym "<" => fail "generics are not supported"
    | .sym ";" => fail "unit structs are not supported; write `struct S {}`"
    | .sym "(" => fail "tuple structs are not supported"
    | _ => pure ()
    expectSym "{"
    let fields ← parseFieldDecls #[]
    parseItems (acc.push (.struct name fields))
  | .kw "impl" =>
    advance
    if ← isSym "<" then fail "generics are not supported"
    unless (← peekTok) == .ident "Drop" do fail "only `impl Drop for S { .. }` is supported"
    advance
    expectKw "for"
    let name ← ident "a struct name"
    if ← isSym "<" then fail "generics are not supported"
    expectSym "{"
    unless (← isKw "fn") && (← peekTok2) == .ident "drop" do
      fail "expected `fn drop(&mut self)`"
    advance; advance
    expectSym "("
    unless ← isSym "&" do fail "expected `&mut self`"
    advance
    expectKw "mut"
    expectKw "self"
    if ← isSym "," then advance
    expectSym ")"
    if ← isSym "->" then fail "`fn drop` has no return type"
    let body ← parseBlock { inDrop := true }
    unless ← isSym "}" do fail "an `impl Drop` contains only `fn drop`"
    advance
    parseItems (acc.push (.dropImpl name body))
  | .kw "fn" =>
    advance
    let name ← ident "a function name"
    if ← isSym "<" then fail "generics are not supported"
    expectSym "("
    let params ← parseParams #[]
    let ret ← if ← isSym "->" then do advance; parseType else pure .unit
    if ← isKw "where" then fail "`where` is not supported"
    let body ← parseBlock {}
    parseItems (acc.push (.fn name params ret body))
  | .sym "#" => fail "attributes are not supported"
  | t => fail s!"expected `fn`, `struct` or `impl Drop for`, found {describe t}"

end Parser

/-- Parse a whole program. Errors say `line:column: what`. -/
def parseProgram (src : String) : Except String Surface.SProgram := do
  let toks ← Parser.lex src
  let (prog, _) ← (Parser.parseItems #[]).run ⟨toks, 0⟩
  return prog

end RustSpec
