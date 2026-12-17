import RustSpec.Impl.Check
/-!
Random Core programs for `RustSpec.checkProgram`.
Run: `lake build RustSpec.Impl.Check && lake env lean tests/CheckFuzz.lean`.

1. A **reference checker** `Ref.prog`, written from the rules of `Spec/Typing.lean` with the
   state before each expression given (a finite set, or all but a finite set) and the obvious
   way to find a loop's `L`: start from the state before the loop and shrink it until it
   stays the same. It is slow and not proved, but it works differently from `Check.expr`.
2. A **generator** of well-typed-looking programs with loops, `break`, `continue`,
   `return`, `match`, moves, and dead code.

For every program: the checker and the reference must agree, and where both accept, they
must give the same state after each function body; an accepted program is run with fuel
0 to 5 and 60 and must never be `stuck`.
-/
open RustSpec RustSpec.Core

namespace CheckFuzz

/-! ## The reference checker -/

/-- A set of variables: finite, or everything but a finite set. -/
inductive RS | only (xs : List Nat) | allBut (xs : List Nat)
deriving Repr, Inhabited

namespace RS
def mem : RS → Nat → Bool
  | only xs, v => xs.contains v
  | allBut xs, v => !xs.contains v
def set (s : RS) (x : Nat) (b : Bool) : RS :=
  match s, b with
  | only xs, true => only (if xs.contains x then xs else x :: xs)
  | only xs, false => only (xs.filter (· != x))
  | allBut xs, true => allBut (xs.filter (· != x))
  | allBut xs, false => allBut (if xs.contains x then xs else x :: xs)
def both : RS → RS → RS
  | only xs, t => only (xs.filter t.mem)
  | allBut xs, only ys => only (ys.filter (!xs.contains ·))
  | allBut xs, allBut ys => allBut (xs ++ ys)
def within : RS → RS → Bool
  | only xs, t => xs.all t.mem
  | allBut _, only _ => false
  | allBut xs, allBut ys => ys.all xs.contains
def eqv (s t : RS) : Bool := s.within t && t.within s
def all : RS := allBut []
end RS

def meetO : Option RS → Option RS → Option RS
  | some a, some b => some (a.both b)
  | some a, none => some a
  | none, b => b

def pathTy (P : Program) : Ty → List Proj → Option Ty
  | T, [] => some T
  | .struct sid, .field i :: ps => do pathTy P (← (← P.structs[sid]?).fields[i]?) ps
  | .box B, .deref :: ps => pathTy P B ps
  | _, _ => none

def binTy (op : BinOp) (A : Ty) : Option Ty :=
  match A with
  | .int t => some (if op.isArith then .int t else .bool)
  | .bool => if op = .eq ∨ op = .ne then some .bool else none
  | _ => none

/-- `ArmOk`, field by field. -/
def armOk (Γ : Ctx) (p : Place) (Fs : List Ty) (moves : Bool) (bs : Binds) : Bool :=
  let fields := bs.all fun b => b.1 < Fs.length
  let fresh := bs.all fun b => (Γ b.2).isNone
  let distinct := decide (bs.map (·.2)).Nodup
  let copies := moves || bs.all fun b => match Fs[b.1]? with
    | some F => F.isCopy | none => true
  let takes := !moves || (p.path == [] && decide (bs.map (·.1)).Nodup &&
    (List.range Fs.length).all fun i => match Fs[i]? with
      | some F => F.isCopy || (bs.map (·.1)).contains i
      | none => true)
  fields && fresh && distinct && copies && takes

structure RK where
  ret : Option Ty
  brk : Bool
  cont : Bool

/-- The type, the state after, and the states at `break` and `continue` (`none`: none). -/
abbrev R := Option (Ty × RS × Option RS × Option RS)

mutual
partial def ex (P : Program) (k : RK) (Γ : Ctx) (s : RS) : Expr → R
  | .int t i => if t.inRange i then some (.int t, s, none, none) else none
  | .bool _ => some (.bool, s, none, none)
  | .unit => some (.unit, s, none, none)
  | .copy p => do
    let R ← Γ p.slot
    let T ← pathTy P R p.path
    if s.mem p.slot && T.isCopy then some (T, s, none, none) else none
  | .move x => do
    let T ← Γ x
    if s.mem x && !T.isCopy then some (T, s.set x false, none, none) else none
  | .un op e => do
    let (T, s', b, c) ← ex P k Γ s e
    match op, T with
    | .neg, .int t => if t.signed then some (T, s', b, c) else none
    | .not, .bool => some (T, s', b, c)
    | _, _ => none
  | .bin op a b => do
    let (A, s₁, _, _) ← ex P ⟨none, false, false⟩ Γ s a
    let (B, s₂, _, _) ← ex P ⟨none, false, false⟩ Γ s₁ b
    if A = B then some (← binTy op A, s₂, none, none) else none
  | .mkStruct sid order as => do
    let d ← P.structs[sid]?
    let Ts ← order.mapM (d.fields[·]?)
    let (Us, s') ← exs P Γ s as
    if order.Nodup ∧ order.length = d.fields.length ∧ Us = Ts then
      some (.struct sid, s', none, none) else none
  | .mkEnum eid j as => do
    let Ts ← (← P.enums[eid]?)[j]?
    let (Us, s') ← exs P Γ s as
    if Us = Ts then some (.enum eid, s', none, none) else none
  | .boxNew e => do
    let (T, s', b, c) ← ex P k Γ s e
    some (.box T, s', b, c)
  | .unbox e => do
    let (T, s', b, c) ← ex P k Γ s e
    match T with
    | .box U => some (U, s', b, c)
    | _ => none
  | .call f as => do
    let d ← P.fns[f]?
    let (Us, s') ← exs P Γ s as
    if Us = d.params then some (d.ret, s', none, none) else none
  | .ite c t e => do
    let (C, s₀, b₀, c₀) ← ex P k Γ s c
    let (T₁, s₁, b₁, c₁) ← ex P k Γ s₀ t
    let (T₂, s₂, b₂, c₂) ← ex P k Γ s₀ e
    if C = .bool ∧ T₁ = T₂ then
      some (T₁, s₁.both s₂, meetO b₀ (meetO b₁ b₂), meetO c₀ (meetO c₁ c₂))
    else none
  | .letE x T init body => do
    if (Γ x).isSome then none else
    let (U, s₁, b₁, c₁) ← ex P k Γ s init
    if U ≠ T then none else
    let (R, s₂, b₂, c₂) ← ex P k (Γ.set x T) (s₁.set x true) body
    some (R, s₂.set x false, meetO b₁ b₂, meetO c₁ c₂)
  | .seq a b => do
    let (_, s₁, b₁, c₁) ← ex P k Γ s a
    let (B, s₂, b₂, c₂) ← ex P k Γ s₁ b
    some (B, s₂, meetO b₁ b₂, meetO c₁ c₂)
  | .assign ⟨x, ps⟩ e => do
    let R ← Γ x
    let T ← pathTy P R ps
    let (U, s', b, c) ← ex P k Γ s e
    if U ≠ T then none
    else if ps = [] then some (.unit, s'.set x true, b, c)
    else if s'.mem x then some (.unit, s', b, c) else none
  | .print e => do
    let (T, s', b, c) ← ex P k Γ s e
    if T = .bool ∨ T matches .int _ then some (.unit, s', b, c) else none
  | .matchE p as => do
    let R ← Γ p.slot
    let eid ← match pathTy P R p.path with | some (.enum eid) => some eid | _ => none
    let vs ← P.enums[eid]?
    if !(s.mem p.slot && as.covers vs.length) then none else
    let (T, s', b, c) ← arms P k Γ s p vs as
    some (← T, s', b, c)
  | .loop breaks body =>
    let k' : RK := ⟨k.ret, breaks, true⟩
    let rec go : Nat → RS → R
      | 0, _ => none
      | n + 1, L => do
        let (T, out, b, c) ← ex P k' Γ L body
        if T ≠ .unit then none else
        let L' := (L.both out).both (c.getD .all)
        if L'.eqv L then
          some (if breaks then .unit else .never, if breaks then b.getD .all else .all, none, none)
        else go n L'
    go 100 s
  | .brk => if k.brk then some (.never, .all, some s, none) else none
  | .cont => if k.cont then some (.never, .all, none, some s) else none
  | .ret e => do
    let R ← k.ret
    let (T, _, b, c) ← ex P k Γ s e
    if T = R then some (.never, .all, b, c) else none
  | .coerce T e => do
    let (U, s', b, c) ← ex P k Γ s e
    if U = .never then some (T, s', b, c) else none
partial def exs (P : Program) (Γ : Ctx) (s : RS) : Args → Option (List Ty × RS)
  | .nil => some ([], s)
  | .cons e rest => do
    let (T, s₁, _, _) ← ex P ⟨none, false, false⟩ Γ s e
    let (Ts, s₂) ← exs P Γ s₁ rest
    some (T :: Ts, s₂)
partial def arms (P : Program) (k : RK) (Γ : Ctx) (s : RS) (p : Place) (vs : List (List Ty)) :
    Arms → Option (Option Ty × RS × Option RS × Option RS)
  | .nil => some (none, .all, none, none)
  | .wild body => do
    let (T, s', b, c) ← ex P k Γ s body
    some (some T, s', b, c)
  | .cons j moves bs body rest => do
    let Fs ← vs[j]?
    if !armOk Γ p Fs moves bs then none else
    let s₀ := bs.foldl (fun s b => s.set b.2 true) (if moves then s.set p.slot false else s)
    let (T, s₁, b₁, c₁) ← ex P k (Γ.bind Fs bs) s₀ body
    let (T', s₂, b₂, c₂) ← arms P k Γ s p vs rest
    if T'.all (· = T) then
      some (some T, (bs.foldl (fun s b => s.set b.2 false) s₁).both s₂, meetO b₁ b₂, meetO c₁ c₂)
    else none
end

/-- The state after a function body, if the reference accepts it. -/
def refBody (P : Program) (Ts : List Ty) (b : Expr) (ret : Ty) : Option RS := do
  let (T, s, _, _) ← ex P ⟨some ret, false, false⟩ (.ofParams Ts) (.only (List.range Ts.length)) b
  if T = ret then some s else none

def refProg (P : Program) : Bool :=
  P.fns.all (fun d => (refBody P d.params d.body d.ret).isSome) &&
  (List.range P.structs.length).all (fun sid => match P.structs[sid]? with
    | some ⟨_, some b⟩ => keepsSelf b && (refBody P [.struct sid] b .unit).isSome
    | _ => true) &&
  (match P.fns[P.main]? with | some d => d.params = [] ∧ d.ret = .unit | none => false)

/-- The checker's state after a function body, as a set, on the slots below `m`. -/
def chkBody (P : Program) (Ts : List Ty) (b : Expr) (ret : Ty) : Option Check.Tf :=
  match Check.expr P ⟨some ret, false, false⟩ (.ofParams Ts) b with
  | some (T, F) => if T = ret then some F.out else none
  | none => none

def sameOut (t : Check.Tf) (Ts : List Ty) (s : RS) (m : Nat) : Bool :=
  (List.range m).all fun v => t.app (Inits.ofParams Ts) v == s.mem v

/-! ## The generator -/

abbrev G := StateM StdGen
instance : Inhabited Expr := ⟨.unit⟩

def rnd (n : Nat) : G Nat := modifyGet fun g => randNat g 0 (n - 1)
def chance (pct : Nat) : G Bool := return (← rnd 100) < pct
def pick (xs : List α) [Inhabited α] : G α := return xs[← rnd xs.length]!

def i32 : Ty := .int .i32
def S : Ty := .struct 0
def W : Ty := .struct 1
def E : Ty := .enum 0
def enums : List (List (List Ty)) := [[[], [.struct 0], [i32, .box i32]]]
/-- struct S { a: i32, b: i32 } prints `a` when dropped; struct W { e: E }. -/
def structs : List StructDef :=
  [⟨[i32, i32], some (.print (.copy ⟨0, [.field 0]⟩))⟩, ⟨[.enum 0], none⟩]
def tys : List Ty := [i32, .bool, S, E, .box i32, .box S, W]

def args : List Expr → Args
  | [] => .nil
  | e :: es => .cons e (args es)
def n (i : Int) : Expr := .int .i32 i

structure Env where
  vars : List (Nat × Ty) := []
  next : Nat := 0
  brk : Bool := false
  cont : Bool := false
  ret : Ty := .unit
  /-- `f(s: S) -> i32` may be called (not from inside itself). -/
  callF : Bool := true

def Env.push (env : Env) (T : Ty) : Env := { env with vars := (env.next, T) :: env.vars, next := env.next + 1 }
def Env.ops (env : Env) : Env := { env with brk := false, cont := false }
def Env.of (env : Env) (T : Ty) : List Nat := (env.vars.filter (·.2 == T)).map (·.1)

/-- A variable of type `T`, if any. -/
def var? (env : Env) (T : Ty) : G (Option Nat) := do
  let xs := env.of T
  if xs.isEmpty then return none else return some (← pick xs)

mutual
/-- An expression that leaves early. -/
partial def exitE (env : Env) (d : Nat) : G Expr := do
  let mut opts : List Nat := [2]
  if env.brk then opts := 0 :: 0 :: opts
  if env.cont then opts := 1 :: 1 :: opts
  match ← pick opts with
  | 0 => return .brk
  | 1 => return .cont
  | _ => return .ret (← gen env env.ret (d / 2))

/-- An expression of type `T`. -/
partial def gen (env : Env) (T : Ty) (d : Nat) : G Expr := do
  if d = 0 then leaf env T else
  match ← rnd 14 with
  | 0 | 1 => do
    let U ← pick tys
    let init ← gen env U (d / 2)
    let body ← gen (env.push U) T (d - 1)
    return .letE env.next U init body
  | 2 | 3 => return .seq (← stmt env (d / 2)) (← gen env T (d - 1))
  | 4 => return .ite (← gen env .bool (d / 3)) (← gen env T (d / 2)) (← gen env T (d / 2))
  | 5 => if ← chance 30 then return .coerce T (← exitE env d) else leaf env T
  | 6 => matchOn env T d
  | 7 => if T = .unit then loopE env d else leaf env T
  | _ => leaf env T

/-- A statement. -/
partial def stmt (env : Env) (d : Nat) : G Expr := do
  match ← rnd 13 with
  | 10 | 11 | 12 => do
    -- `let tmp = x;` and often `x = ...;` again: what loop invariants are about
    let U ← pick [S, E, .box i32, W]
    match ← var? env U with
    | some x =>
      let mv := Expr.letE env.next U (.move x) .unit
      if ← chance 60 then return .seq mv (.assign ⟨x, []⟩ (← leaf env U))
      if ← chance 50 then return .ite (← leaf env .bool) mv .unit
      return mv
    | none => return .coerce .unit (← exitE env d)
  | 0 | 1 => do
    let U ← pick tys
    match ← var? env U with
    | some x => return .assign ⟨x, []⟩ (← gen env U d)
    | none => return .print (← gen env i32 d)
  | 2 => do
    match ← var? env S with
    | some x => return .assign ⟨x, [.field (← rnd 2)]⟩ (← gen env i32 d)
    | none => return .unit
  | 3 => return .print (← gen env i32 d)
  | 4 | 5 => loopE env d
  | 6 => return .ite (← gen env .bool (d / 2)) (← stmt env (d / 2)) (← stmt env (d / 2))
  | 7 => return .coerce .unit (← exitE env d)
  | 8 => gen env (← pick tys) d
  | _ => matchOn env .unit d

/-- A loop, usually one that ends: a counter goes up first, and at 3 it breaks. -/
partial def loopE (env : Env) (d : Nat) : G Expr := do
  let c := env.next
  let inner := { env.push i32 with brk := true, cont := true }
  let kind ← rnd 4
  let body ← gen inner .unit (d / 2)
  let body2 ← gen inner .unit (d / 2)
  let retLeaf ← leaf env env.ret
  let incr := Expr.assign ⟨c, []⟩ (.bin .add (.copy ⟨c, []⟩) (n 1))
  let test := Expr.ite (.bin .ge (.copy ⟨c, []⟩) (n 3)) (.coerce .unit .brk) .unit
  let loop := match kind with
    | 0 => Expr.loop true (.seq incr (.seq test (.seq body body2)))
    | 1 => Expr.loop true (.seq incr (.seq body (.seq test body2)))
    | 2 => Expr.loop true (.seq incr (.ite (.bin .lt (.copy ⟨c, []⟩) (n 3)) body (.coerce .unit .brk)))
    | _ => Expr.coerce .unit (.loop false (.seq incr (.seq body (.seq
        (.ite (.bin .ge (.copy ⟨c, []⟩) (n 3)) (.coerce .unit (.ret retLeaf)) .unit) body2))))
  return .letE c i32 (n 0) loop

/-- A `match` on a variable of type `E`, or on a new one. -/
partial def matchOn (env : Env) (T : Ty) (d : Nat) : G Expr := do
  let (env, x, wrap) ← match ← var? env E with
    | some x => if ← chance 70 then pure (env, x, fun (m : Expr) => m) else do
        let init ← gen env E (d / 3)
        pure (env.push E, env.next, fun m => Expr.letE env.next E init m)
    | none => do
        let init ← gen env E (d / 3)
        pure (env.push E, env.next, fun m => Expr.letE env.next E init m)
  -- variant A: no fields; B(S); C(i32, Box<i32>)
  let armFor (k : Nat) : G (Option (Nat × Bool × Binds × Env)) := do
    let y := env.next
    match k with
    | 0 => return some (0, ← chance 20, [], env)
    | 1 => if ← chance 80 then return some (1, true, [(0, y)], env.push S)
           else return some (1, false, [], env)
    | _ => match ← rnd 4 with
      | 0 => return some (2, true, [(0, y), (1, y + 1)], (env.push i32).push (.box i32))
      | 1 => return some (2, false, [(0, y)], env.push i32)
      | 2 => return some (2, true, [(1, y)], env.push (.box i32))
      | _ => return some (2, false, [], env)
  let order ← pick [[0, 1, 2], [2, 1, 0], [1, 0], [2], [0, 2, 1]]
  let wildLast ← chance 50
  let mut arms : Arms := .nil
  if wildLast || order.length < 3 then arms := .wild (← gen env T (d / 2))
  for k in order.reverse do
    match ← armFor k with
    | some (k, moves, bs, env') => arms := .cons k moves bs (← gen env' T (d / 2)) arms
    | none => pure ()
  return wrap (.matchE ⟨x, []⟩ arms)

/-- Something small of type `T`. -/
partial def leaf (env : Env) (T : Ty) : G Expr := do
  match T with
  | .int _ => do
    let k ← rnd 6
    if k < 2 then return n (← rnd 5)
    if k = 2 then
      match ← var? env i32 with
      | some x => return .copy ⟨x, []⟩
      | none => return n 7
    if k = 3 then
      match ← var? env S with
      | some x => return .copy ⟨x, [.field (← rnd 2)]⟩
      | none => return n 8
    if k = 4 then
      if !env.callF then return n 9
      match ← var? env S with
      | some x => return .call 1 (args [.move x])
      | none => return .call 1 (args [.mkStruct 0 [0, 1] (args [n 1, n 2])])
    match ← var? env (.box i32) with
    | some x => if ← chance 50 then return .copy ⟨x, [.deref]⟩ else return .unbox (.move x)
    | none => return .bin .add (n 1) (n 2)
  | .bool => do
    match ← var? env i32 with
    | some x => return .bin .lt (.copy ⟨x, []⟩) (n (← rnd 4))
    | none => return .bool (← chance 50)
  | .unit => return .unit
  | .struct 0 => do
    match ← var? env S with
    | some x =>
      if ← chance 60 then return .move x
      return .mkStruct 0 [0, 1] (args [n (← rnd 9), n 0])
    | none =>
      match ← var? env (.box S) with
      | some x =>
        if ← chance 50 then return .unbox (.move x)
        return .mkStruct 0 [1, 0] (args [n 0, n 5])
      | none => return .mkStruct 0 [0, 1] (args [n (← rnd 9), n 0])
  | .struct _ => do
    match ← var? env W with
    | some x =>
      if ← chance 50 then return .move x
      return .mkStruct 1 [0] (args [← leaf env E])
    | none => return .mkStruct 1 [0] (args [← leaf env E])
  | .enum _ => do
    match ← var? env E with
    | some x =>
      if ← chance 50 then return .move x
      return .mkEnum 0 0 .nil
    | none =>
      let k ← rnd 3
      if k = 0 then return .mkEnum 0 0 .nil
      if k = 1 then return .mkEnum 0 1 (args [← leaf env S])
      return .mkEnum 0 2 (args [n 3, .boxNew (n 4)])
  | .box U => do
    match ← var? env T with
    | some x =>
      if ← chance 60 then return .move x
      return .boxNew (← leaf env U)
    | none => return .boxNew (← leaf env U)
  | .never => exitE env 0
end

def genProg (d : Nat) : G Program := do
  let fEnv : Env := { vars := [(0, S)], next := 1, ret := i32, callF := false }
  let fBody ← gen fEnv i32 d
  let mBody ← gen {} .unit d
  return ⟨structs, enums, [⟨[], .unit, mBody⟩, ⟨[S], i32, fBody⟩], 0⟩

/-! ## A second generator, aimed at loops

Three variables that hold values that are not `Copy` live through all of `main`: `x0 : S`,
`x1 : E`, `x2 : Box<i32>`. Statements move them, give them new values, read them, and
`break`, `continue` or `return` under conditions on loop counters, so that every path is
really taken in some round. -/

structure LEnv where
  next : Nat := 3
  /-- The counter of the innermost loop, if any. -/
  ctr : Option Nat := none
  inLoop : Bool := false

def outerTy : Nat → Ty
  | 0 => S | 1 => E | _ => .box i32
def fresh : Nat → G Expr
  | 0 => return .mkStruct 0 [0, 1] (args [n (← rnd 9), n 0])
  | 1 => return .mkEnum 0 1 (args [.mkStruct 0 [0, 1] (args [n (← rnd 9), n 0])])
  | _ => return .boxNew (n (← rnd 9))

def cond (env : LEnv) : G Expr := do
  match env.ctr with
  | some c => match ← rnd 6 with
    | 0 => return .bin .eq (.copy ⟨c, []⟩) (n 1)
    | 1 => return .bin .eq (.copy ⟨c, []⟩) (n 2)
    | 2 => return .bin .lt (.copy ⟨c, []⟩) (n 2)
    | 3 => return .bin .ge (.copy ⟨c, []⟩) (n 2)
    | _ => return .bool (← chance 50)
  | none => return .bool (← chance 50)

def exitL (env : LEnv) : G Expr := do
  if !env.inLoop then return .coerce .unit (.ret .unit)
  match ← rnd 5 with
  | 0 | 1 => return .coerce .unit .brk
  | 2 | 3 => return .coerce .unit .cont
  | _ => return .coerce .unit (.ret .unit)

mutual
partial def lstmt (env : LEnv) (d : Nat) : G Expr := do
  let i ← rnd 3
  match ← rnd (if d = 0 then 6 else 12) with
  | 0 | 1 => return .letE env.next (outerTy i) (.move i) .unit
  | 2 => return .assign ⟨i, []⟩ (← fresh i)
  | 3 => match i with
    | 0 => return .print (.copy ⟨0, [.field 0]⟩)
    | 1 => return .matchE ⟨1, []⟩ (.cons 2 false [(0, env.next)] (.print (.copy ⟨env.next, []⟩)) (.wild .unit))
    | _ => return .print (.copy ⟨2, [.deref]⟩)
  | 4 => return .assign ⟨0, [.field 1]⟩ (n 5)
  | 5 => exitL env
  | 6 => return .ite (← cond env) (← lblock env (d - 1)) (← lblock env (d - 1))
  | 7 => return .ite (← cond env) (.seq (← lblock env (d - 1)) (← exitL env)) .unit
  | 8 | 9 => lloop env (d - 1)
  | _ => -- a match on `x1` whose first arm moves it
    let y := env.next
    let env' := { env with next := y + 1 }
    let a ← lblock env' (d - 1)
    let b ← lblock env (d - 1)
    match ← rnd 3 with
    | 0 => return .matchE ⟨1, []⟩ (.cons 1 true [(0, y)] a (.wild b))
    | 1 => return .matchE ⟨1, []⟩ (.cons 1 false [] a (.cons 0 true [] b (.wild .unit)))
    | _ => return .matchE ⟨1, []⟩ (.cons 2 true [(1, y)] a (.cons 1 true [] b (.wild b)))
partial def lblock (env : LEnv) (d : Nat) : G Expr := do
  let k ← rnd 4
  let mut es : List Expr := []
  for _ in [0:k] do es := es ++ [← lstmt env d]
  return es.foldr (fun e r => .seq e r) .unit
partial def lloop (env : LEnv) (d : Nat) : G Expr := do
  let c := env.next
  let inner : LEnv := { next := c + 1, ctr := some c, inLoop := true }
  let incr := Expr.assign ⟨c, []⟩ (.bin .add (.copy ⟨c, []⟩) (n 1))
  let stop := Expr.ite (.bin .ge (.copy ⟨c, []⟩) (n 3)) (.coerce .unit .brk) .unit
  let a ← lblock inner d
  let b ← lblock inner d
  let loop ← match ← rnd 4 with
    | 0 => pure (Expr.loop true (.seq incr (.seq stop (.seq a b))))
    | 1 => pure (Expr.loop true (.seq incr (.seq a (.seq stop b))))
    | 2 => pure (Expr.loop true (.seq incr (.ite (.bin .lt (.copy ⟨c, []⟩) (n 3)) (.seq a b) (.coerce .unit .brk))))
    | _ => pure (Expr.coerce .unit (.loop false (.seq incr (.seq a (.seq
        (.ite (.bin .ge (.copy ⟨c, []⟩) (n 3)) (.coerce .unit (.ret .unit)) .unit) b)))))
  return .letE c i32 (n 0) loop
end

def genLoopy (d : Nat) : G Program := do
  let body ← lblock {} d
  let after ← lblock {} 0
  let main := Expr.letE 0 S (.mkStruct 0 [0, 1] (args [n 1, n 0])) <|
    .letE 1 E (.mkEnum 0 1 (args [.mkStruct 0 [0, 1] (args [n 2, n 0])])) <|
    .letE 2 (.box i32) (.boxNew (n 3)) <| .seq (← lloop {} d) (.seq body after)
  return ⟨structs, enums, [⟨[], .unit, main⟩], 0⟩

/-! ## The run -/

def fuels : List Nat := [0, 1, 2, 3, 4, 5, 60]

structure Stats where
  total : Nat := 0
  accepted : Nat := 0
  disagree : Nat := 0
  outDiffer : Nat := 0
  stuck : Nat := 0
  done : Nat := 0
  panics : Nat := 0
  timeouts : Nat := 0

def fuzz (seed count depth : Nat) (loopy := false) (maxShow : Nat := 2) : IO Stats := do
  let mut g := mkStdGen seed
  let mut st : Stats := {}
  let mut shown := 0
  for _ in [0:count] do
    let (P, g') := (if loopy then genLoopy depth else genProg depth).run g
    g := g'
    let c := checkProgram P
    let r := refProg P
    st := { st with total := st.total + 1 }
    if c != r then
      st := { st with disagree := st.disagree + 1 }
      if shown < maxShow then
        IO.println s!"DISAGREE check={c} ref={r}: {repr P}"
        shown := shown + 1
    if c then
      st := { st with accepted := st.accepted + 1 }
      -- the same state after every function body
      for d in P.fns do
        match chkBody P d.params d.body d.ret, refBody P d.params d.body d.ret with
        | some t, some s =>
          if !sameOut t d.params s 40 then
            st := { st with outDiffer := st.outDiffer + 1 }
            if shown < maxShow then
              IO.println s!"OUT DIFFERS: {repr d.body}"
              shown := shown + 1
        | _, _ => pure ()
      let stuckAt := fuels.filter fun f => Core.run f P == .stuck
      if !stuckAt.isEmpty then
        st := { st with stuck := st.stuck + 1 }
        if shown < maxShow then
          IO.println s!"STUCK at fuel {stuckAt}: {repr P}"
          shown := shown + 1
      match Core.run 60 P with
      | .done _ => st := { st with done := st.done + 1 }
      | .panic _ => st := { st with panics := st.panics + 1 }
      | .timeout _ => st := { st with timeouts := st.timeouts + 1 }
      | .stuck => pure ()
  IO.println s!"{if loopy then "loops" else "mixed"}, seed {seed}, depth {depth}: {st.total} programs, {st.accepted} accepted \
    ({st.done} done, {st.panics} panic, {st.timeouts} out of fuel at 60), \
    {st.disagree} disagreements with the reference, {st.outDiffer} different end states, \
    {st.stuck} stuck"
  return st

#eval show IO Unit from do
  let mut bad := 0
  for (seed, depth) in [(1, 6), (2, 8), (3, 10), (4, 12)] do
    let st ← fuzz seed 400 depth
    bad := bad + st.disagree + st.outDiffer + st.stuck
  for (seed, depth) in [(5, 2), (6, 3), (7, 3)] do
    let st ← fuzz seed 600 depth (loopy := true)
    bad := bad + st.disagree + st.outDiffer + st.stuck
  if bad > 0 then throw (IO.userError s!"{bad} failures")

end CheckFuzz
