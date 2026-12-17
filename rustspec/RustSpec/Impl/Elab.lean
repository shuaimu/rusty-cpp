import RustSpec.Spec.Elab
/-!
# The elaborator

The executable version of the rules in `RustSpec/Spec/Elab.lean`, one function
per judgement:

| Judgement    | Function      |
|--------------|---------------|
| `FieldOf`    | `fieldOf`     |
| `ElabP`      | `elabP`       |
| `ElabE`      | `elabE`       |
| `ElabFs`     | `elabFs`      |
| `ElabAs`     | `elabAs`      |
| `ElabArms`   | `elabArms`    |
| `ElabB`      | `elabB`       |
| `ElabFn`     | `elabFn`      |
| `ElabStruct` | `elabStruct`  |
| `ElabProg`   | `elaborate`   |

Each function returns the outputs of its judgement (the Core term and its
type), or `none` when no rule applies. Every function is structurally
recursive, and the helpers of the spec (`elabPat`, `fit`, `join`, `covers`,
`joinArms`, `enumArms`, `intArms`, `forLoop`, ...) are called unchanged.

The rules are syntax directed: for each source constructor at most one rule
applies, and which one is decided by a test the function makes before it
recurses, or by the type of the first sub-elaboration. The pairs of rules that
share a constructor are told apart like this:

| Rules | Told apart by |
|---|---|
| `copy`, `move`, `unbox` | `Copy` type; empty path; path of derefs only |
| `arith`, `cmpInt`, `cmpBool` | `op.isArith`; type of the left operand |
| `matchPlace`, `matchUnbox` | an arm that moves: `matchPlace` has none (its place is not `movable`), `matchUnbox` needs one |
| `matchPlace`/`matchUnbox`, `matchValue`, `matchInt` | scrutinee a place of enum type; not a place; type `int` |
| `forLit`, `forE` | `a.isBareInt` |
| `nil`, `nilDead` | `dead` |
| `stmt`, `stmtNoSemi`; `letS`, `letTy` | the `;`; the annotation |

`matchPlace` is tried first; only if it fails and the path is not empty is
`matchUnbox` tried. Both can never succeed: an arm that moves under
`matchUnbox` moves under `matchPlace` too, because `Surface.moves` looks only at
the field indices of the pattern, and there `elabPat` rejects it.

`RustSpec/Proofs/Elab.lean` proves that `elaborate s = some P` exactly when
`ElabProg s P`.
-/
namespace RustSpec
open Surface

namespace Elab

/-! ## Places -/

/-- `FieldOf G f T ps U`: field `f` of a value of type `T` is reached by path
`ps` and has type `U`. Looks through boxes. -/
def fieldOf (G : Globals) (f : String) : Ty → Option (List Proj × Ty)
  | .struct sid =>
    match G.structs[sid]? with
    | some d =>
      match d.fields.findIdx? (·.1 = f) with
      | some i =>
        match d.fields[i]? with
        | some (_, T) => some ([.field i], T)
        | none => none
      | none => none
    | none => none
  | .box B =>
    match fieldOf G f B with
    | some (ps, T) => some (.deref :: ps, T)
    | none => none
  | .int _ | .bool | .unit | .enum _ | .never => none

/-- `ElabP G Δ sp v p T`: returns the local variable `v`, the place `p` and its
type `T`. -/
def elabP (G : Globals) (Δ : Locals) : SPlace → Option (Local × Place × Ty)
  | .var x =>
    match Δ.find x with
    | some v => some (v, ⟨v.slot, []⟩, v.ty)
    | none => none
  | .field sp f =>
    match elabP G Δ sp with
    | some (v, p, S) =>
      match fieldOf G f S with
      | some (ps, T) => some (v, ⟨p.slot, p.path ++ ps⟩, T)
      | none => none
    | none => none
  | .deref sp =>
    match elabP G Δ sp with
    | some (v, p, .box T) => some (v, ⟨p.slot, p.path ++ [.deref]⟩, T)
    | _ => none

/-- A place read as an expression: rules `copy`, `move` and `unbox`. This is
the `.place` case of `elabE`; it does not recurse, so the `match` rules can use
it on their scrutinee. -/
def elabPlace (G : Globals) (Δ : Locals) (sp : SPlace) : Option (Core.Expr × Ty) :=
  match elabP G Δ sp with
  | some (v, p, T) =>
    if T.isCopy = true then some (.copy p, T)
    else if v.name ≠ "self" then
      if p.path = [] then some (.move p.slot, T)
      else if ∀ pr ∈ p.path, pr = .deref then some (unboxes p.path.length (.move p.slot), T)
      else none
    else none
  | none => none

/-! ## Helpers for `match` and `for`

None of these recurse into the source; they finish a rule once its recursive
premises are computed. -/

/-- Does this arm take its value apart? -/
def patMoving : CPat → Bool
  | .variant _ m _ => m
  | _ => false

/-- The premise `∃ a ∈ cs, ∃ k bs, a.pat = .variant k true bs` of `matchUnbox`. -/
def anyMoving (cs : List CArm) : Bool := cs.any (patMoving ·.pat)

/-- The premise `∀ y, x.name = some y → y ∉ notVariables` of the `for` rules. -/
def bindOk (x : SBind) : Bool := x.name.all fun y => decide (y ∉ notVariables)

/-- `matchPlace`, once the arms are elaborated. -/
def finishPlace (G : Globals) (eid : Nat) (p : Place) (cs : List CArm) :
    Option (Core.Expr × Ty) :=
  if covers G (.enum eid false false) cs = true then
    match enumArms (joinArms cs) cs with
    | some ca => some (.matchE p ca, joinArms cs)
    | none => none
  else none

/-- `matchUnbox` and `matchValue`, once the scrutinee `c` and the arms are
elaborated. The scrutinee goes into a hidden variable. -/
def finishOwned (G : Globals) (Δ : Locals) (eid : Nat) (c : Core.Expr) (cs : List CArm) :
    Option (Core.Expr × Ty) :=
  if covers G (.enum eid true true) cs = true then
    match enumArms (joinArms cs) cs with
    | some ca => some (.letE Δ.length (.enum eid) c (.matchE ⟨Δ.length, []⟩ ca), joinArms cs)
    | none => none
  else none

/-- `matchInt`, once the scrutinee `c` and the arms are elaborated. -/
def finishInt (G : Globals) (Δ : Locals) (t : IntTy) (c : Core.Expr) (cs : List CArm) :
    Option (Core.Expr × Ty) :=
  if covers G (.int t) cs = true then
    match intArms Δ.length t (joinArms cs) cs with
    | some ca => some (.letE Δ.length (.int t) c ca, joinArms cs)
    | none => none
  else none

/-! ## Expressions, fields, arguments, arms, blocks -/

mutual
/-- `ElabE G K Δ exp s c T`: returns `(c, T)`. -/
def elabE (G : Globals) (K : Ctl) (Δ : Locals) (exp : Option Ty) : SExpr → Option (Core.Expr × Ty)
  | .int neg n suf =>
    if litOk (litTy suf exp) neg n = true
    then some (.int (litTy suf exp) (litVal neg n), .int (litTy suf exp))
    else none
  | .bool b => some (.bool b, .bool)
  | .unit => some (.unit, .unit)
  | .place sp => elabPlace G Δ sp
  | .un .neg s =>
    match elabE G K Δ exp s with
    | some (c, .int t) => if t.signed = true then some (.un .neg c, .int t) else none
    | _ => none
  | .un .not s =>
    match elabE G K Δ (some .bool) s with
    | some (c, .bool) => some (.un .not c, .bool)
    | _ => none
  | .bin (.op op) a b =>
    if op.isArith = true then
      match elabE G {} Δ exp a with
      | some (ca, .int t) =>
        match elabE G {} Δ (some (.int t)) b with
        | some (cb, B) => if B = .int t then some (.bin op ca cb, .int t) else none
        | none => none
      | _ => none
    else
      match elabE G {} Δ none a with
      | some (ca, .int t) =>
        match elabE G {} Δ (some (.int t)) b with
        | some (cb, B) => if B = .int t then some (.bin op ca cb, .bool) else none
        | none => none
      | some (ca, .bool) =>
        if op = .eq ∨ op = .ne then
          match elabE G {} Δ (some .bool) b with
          | some (cb, B) => if B = .bool then some (.bin op ca cb, .bool) else none
          | none => none
        else none
      | _ => none
  | .bin .and a b =>
    match elabE G K Δ (some .bool) a with
    | some (ca, .bool) =>
      match elabE G K Δ (some .bool) b with
      | some (cb, .bool) => some (.ite ca cb (.bool false), .bool)
      | _ => none
    | _ => none
  | .bin .or a b =>
    match elabE G K Δ (some .bool) a with
    | some (ca, .bool) =>
      match elabE G K Δ (some .bool) b with
      | some (cb, .bool) => some (.ite ca (.bool true) cb, .bool)
      | _ => none
    | _ => none
  | .structLit s fields =>
    match G.struct? s with
    | some sid =>
      match G.structs[sid]? with
      | some d =>
        match elabFs G Δ d fields with
        | some (order, args) =>
          if order.Nodup ∧ order.length = d.fields.length
          then some (.mkStruct sid order args, .struct sid)
          else none
        | none => none
      | none => none
    | none => none
  | .variant e v args =>
    match G.named e with
    | some (.enum eid) =>
      match G.enums[eid]? with
      | some d =>
        match d.variants.findIdx? (·.1 = v) with
        | some k =>
          match d.variants[k]? with
          | some (_, Ts) =>
            match elabAs G Δ Ts args with
            | some cargs => some (.mkEnum eid k cargs, .enum eid)
            | none => none
          | none => none
        | none => none
      | none => none
    | _ => none
  | .boxNew s =>
    match elabE G K Δ (expBox exp) s with
    | some (c, T) => if T ≠ .never then some (.boxNew c, .box T) else none
    | none => none
  | .call f args =>
    match Δ.find f with
    | some _ => none
    | none =>
      match G.fn? f with
      | some i =>
        match G.fns[i]? with
        | some d =>
          match elabAs G Δ d.params args with
          | some cargs => some (.call i cargs, d.ret)
          | none => none
        | none => none
      | none => none
  | .ite c t e =>
    match elabE G K Δ (some .bool) c with
    | some (cc, .bool) =>
      match elabB G K Δ false exp t with
      | some (ct, T₁) =>
        match elabB G K Δ false (nextExpected exp T₁) e with
        | some (ce, T₂) =>
          match fit T₁ (join T₁ T₂) ct, fit T₂ (join T₁ T₂) ce with
          | some ct', some ce' => some (.ite cc ct' ce', join T₁ T₂)
          | _, _ => none
        | none => none
      | none => none
    | _ => none
  | .ifOnly c t =>
    match elabE G K Δ (some .bool) c with
    | some (cc, .bool) =>
      match elabB G K Δ false (some .unit) t with
      | some (ct, T) =>
        match fit T .unit ct with
        | some ct' => some (.ite cc ct' .unit, .unit)
        | none => none
      | none => none
    | _ => none
  | .block b => elabB G K Δ false exp b
  | .assign sp s =>
    match elabP G Δ sp with
    | some (v, p, T) =>
      if v.mutable = true ∧ ¬(v.name = "self" ∧ p.path = []) then
        match elabE G K Δ (some T) s with
        | some (c, T') =>
          match fit T' T c with
          | some c' => some (.assign p c', .unit)
          | none => none
        | none => none
      else none
    | none => none
  | .opAssign op sp s =>
    match elabP G Δ sp with
    | some (v, p, .int t) =>
      if v.mutable = true ∧ op.isArith = true then
        match elabE G K Δ (some (.int t)) s with
        | some (c, T) =>
          if T = .int t then
            some (.letE Δ.length (.int t) c
              (.assign p (.bin op (.copy p) (.copy ⟨Δ.length, []⟩))), .unit)
          else none
        | none => none
      else none
    | _ => none
  | .print s =>
    match elabE G K Δ none s with
    | some (c, .bool) => some (.print c, .unit)
    | some (c, .int _) => some (.print c, .unit)
    | _ => none
  -- `matchPlace`, else `matchUnbox`; or `matchInt` on a place
  | .matchE (.place sp) arms =>
    match elabP G Δ sp with
    | some (v, p, .enum eid) =>
      match (match elabArms G K Δ exp (.enum eid false (p.path.isEmpty && v.name != "self")) []
                arms with
             | some cs => finishPlace G eid p cs
             | none => none) with
      | some r => some r
      | none =>
        if p.path ≠ [] then
          match elabPlace G Δ sp with
          | some (c, T) =>
            if T = .enum eid then
              match elabArms G K (Δ.push "" (.enum eid) false) exp (.enum eid true true) [] arms with
              | some cs => if anyMoving cs = true then finishOwned G Δ eid c cs else none
              | none => none
            else none
          | none => none
        else none
    | _ =>
      match elabPlace G Δ sp with
      | some (c, .int t) =>
        match elabArms G K (Δ.push "" (.int t) false) exp (.int t) [] arms with
        | some cs => finishInt G Δ t c cs
        | none => none
      | _ => none
  -- `matchValue` or `matchInt`; here `s` is not a place
  | .matchE s arms =>
    match elabE G K Δ none s with
    | some (c, .enum eid) =>
      match elabArms G K (Δ.push "" (.enum eid) false) exp (.enum eid true true) [] arms with
      | some cs => finishOwned G Δ eid c cs
      | none => none
    | some (c, .int t) =>
      match elabArms G K (Δ.push "" (.int t) false) exp (.int t) [] arms with
      | some cs => finishInt G Δ t c cs
      | none => none
    | _ => none
  | .loop b =>
    match elabB G { K with loop := true } Δ false (some .unit) b with
    | some (c, T) =>
      match fit T .unit c with
      | some c' => some (.loop b.breaks c', if b.breaks then .unit else .never)
      | none => none
    | none => none
  | .whileE c b =>
    match elabE G { K with loop := false } Δ (some .bool) c with
    | some (cc, .bool) =>
      match elabB G { K with loop := true } Δ false (some .unit) b with
      | some (cb, T) =>
        match fit T .unit cb with
        | some cb' => some (.loop true (.ite cc cb' (.coerce .unit .brk)), .unit)
        | none => none
      | none => none
    | _ => none
  | .forE x a b body =>
    if bindOk x = true then
      if a.isBareInt = true then
        -- `forLit`: the end first, then the literal start with its type
        match elabE G {} Δ none b with
        | some (cb, .int t) =>
          match elabE G {} (Δ.push "" (.int t) false) (some (.int t)) a with
          | some (ca, A) =>
            if A = .int t then
              match elabB G { K with loop := true } (Δ.pushFor x t) false (some .unit) body with
              | some (c, T) =>
                match fit T .unit c with
                | some c' => some (forLoop Δ.length (Δ.length + 1) Δ.length t cb ca c', .unit)
                | none => none
              | none => none
            else none
          | none => none
        | _ => none
      else
        -- `forE`
        match elabE G {} Δ none a with
        | some (ca, .int t) =>
          match elabE G {} (Δ.push "" (.int t) false) (some (.int t)) b with
          | some (cb, B) =>
            if B = .int t then
              match elabB G { K with loop := true } (Δ.pushFor x t) false (some .unit) body with
              | some (c, T) =>
                match fit T .unit c with
                | some c' => some (forLoop Δ.length Δ.length (Δ.length + 1) t ca cb c', .unit)
                | none => none
              | none => none
            else none
          | none => none
        | _ => none
    else none
  | .brk => if K.loop = true then some (.brk, .never) else none
  | .cont => if K.loop = true then some (.cont, .never) else none
  | .ret s =>
    match K.ret with
    | some R =>
      match elabE G K Δ (some R) s with
      | some (c, T) =>
        match fit T R c with
        | some c' => some (.ret c', .never)
        | none => none
      | none => none
    | none => none
  | .retUnit => if K.ret = some .unit then some (.ret .unit, .never) else none
  termination_by structural s => s

/-- `ElabFs G Δ d fs order args`: returns `(order, args)`. -/
def elabFs (G : Globals) (Δ : Locals) (d : GStruct) : SFields → Option (List Nat × Core.Args)
  | .nil => some ([], .nil)
  | .cons f s rest =>
    match d.fields.findIdx? (·.1 = f) with
    | some i =>
      match d.fields[i]? with
      | some (_, T) =>
        match elabE G {} Δ (some T) s with
        | some (c, T') =>
          if T' = T then
            match elabFs G Δ d rest with
            | some (order, args) => some (i :: order, .cons c args)
            | none => none
          else none
        | none => none
      | none => none
    | none => none
  termination_by structural fs => fs

/-- `ElabAs G Δ Ts as args`: returns `args`. -/
def elabAs (G : Globals) (Δ : Locals) : List Ty → SArgs → Option Core.Args
  | [], .nil => some .nil
  | T :: Ts, .cons s rest =>
    match elabE G {} Δ (some T) s with
    | some (c, T') =>
      if T' = T then
        match elabAs G Δ Ts rest with
        | some args => some (.cons c args)
        | none => none
      else none
    | none => none
  | [], .cons _ _ | _ :: _, .nil => none
  termination_by structural _ as => as

/-- `ElabArms G K Δ exp sc seen arms cs`: returns `cs`. -/
def elabArms (G : Globals) (K : Ctl) (Δ : Locals) (exp : Option Ty) (sc : Scrut)
    (seen : List CPat) : SArms → Option (List CArm)
  | .nil => some []
  | .cons p s rest =>
    match elabPat G Δ sc seen p with
    | some (cp, Δ') =>
      match elabE G K Δ' exp s with
      | some (c, T) =>
        match elabArms G K Δ (nextExpected exp T) sc (cp :: seen) rest with
        | some cs => some (⟨cp, c, T⟩ :: cs)
        | none => none
      | none => none
    | none => none
  termination_by structural arms => arms

/-- `ElabB G K Δ dead exp b c T`: returns `(c, T)`. -/
def elabB (G : Globals) (K : Ctl) (Δ : Locals) (dead : Bool) (exp : Option Ty) :
    SBlock → Option (Core.Expr × Ty)
  | .nil => if dead = true then some (unreachable, .never) else some (.unit, .unit)
  | .tail s => elabE G K Δ exp s
  | .stmt true s rest =>
    match elabE G K Δ none s with
    | some (c, A) =>
      match elabB G K Δ (dead || A = .never) exp rest with
      | some (cr, T) => some (.seq c cr, T)
      | none => none
    | none => none
  | .stmt false s rest =>
    if s.isBlockLike = true ∧ rest.isNil = false then
      match elabE G K Δ (some .unit) s with
      | some (c, A) =>
        if A = .unit ∨ A = .never then
          match elabB G K Δ (dead || A = .never) exp rest with
          | some (cr, T) => some (.seq c cr, T)
          | none => none
        else none
      | none => none
    else none
  | .letS m x none s rest =>
    if x ∉ notVariables then
      match elabE G K Δ none s with
      | some (c, A) =>
        if A ≠ .never then
          match elabB G K (Δ.push x A m) dead exp rest with
          | some (cr, T) => some (.letE Δ.length A c cr, T)
          | none => none
        else none
      | none => none
    else none
  | .letS m x (some ann) s rest =>
    if x ∉ notVariables then
      match resolveTy G.named ann with
      | some A =>
        match elabE G K Δ (some A) s with
        | some (c, A') =>
          match fit A' A c with
          | some c' =>
            match elabB G K (Δ.push x A m) (dead || A' = .never) exp rest with
            | some (cr, T) => some (.letE Δ.length A c' cr, T)
            | none => none
          | none => none
        | none => none
      | none => none
    else none
  termination_by structural b => b
end

/-! ## Programs -/

/-- `ElabFn G item d`: returns `d`. -/
def elabFn (G : Globals) : SItem → Option Core.FnDef
  | .fn _ ps sret body =>
    match ps.mapM (fun p => resolveTy G.named p.ty), resolveTy G.named sret with
    | some Ts, some R =>
      if ∀ p ∈ ps, p.name ∉ notVariables then
        match elabB G { ret := some R } (paramLocals (ps.zip Ts)) false (some R) body with
        | some (c, T) =>
          match fit T R c with
          | some c' => some ⟨Ts, R, c'⟩
          | none => none
        | none => none
      else none
    | _, _ => none
  | .struct _ _ | .enum _ _ | .dropImpl _ _ => none

/-- `ElabFn` on each item, in order. -/
def elabFns (G : Globals) : List SItem → Option (List Core.FnDef)
  | [] => some []
  | it :: its =>
    match elabFn G it, elabFns G its with
    | some d, some ds => some (d :: ds)
    | _, _ => none

/-- The body of the `Drop` impl for the struct named `n`, if there is one.
`globals` has checked that there is at most one. -/
def findDrop (n : String) : SProgram → Option SBlock
  | [] => none
  | .dropImpl n' b :: rest => if n' = n then some b else findDrop n rest
  | .struct _ _ :: rest => findDrop n rest
  | .enum _ _ :: rest => findDrop n rest
  | .fn _ _ _ _ :: rest => findDrop n rest

/-- `ElabStruct G prog sid d c`: returns `c`. -/
def elabStruct (G : Globals) (prog : SProgram) (sid : Nat) (d : GStruct) :
    Option Core.StructDef :=
  match findDrop d.name prog with
  | none => some ⟨d.fields.map (·.2), none⟩
  | some b =>
    match elabB G { ret := some .unit } (selfLocals sid) false (some .unit) b with
    | some (c, T) =>
      match fit T .unit c with
      | some c' => some ⟨d.fields.map (·.2), some c'⟩
      | none => none
    | none => none

/-- `ElabStruct` on each struct; the first one has index `sid`. -/
def elabStructs (G : Globals) (prog : SProgram) : Nat → List GStruct → Option (List Core.StructDef)
  | _, [] => some []
  | sid, d :: ds =>
    match elabStruct G prog sid d, elabStructs G prog (sid + 1) ds with
    | some c, some cs => some (c :: cs)
    | _, _ => none

end Elab

open Elab in
/-- The elaborator: the Core program a source program means, if the rules give
it one (`ElabProg`). -/
def elaborate (prog : Surface.SProgram) : Option Core.Program :=
  match globals prog with
  | none => none
  | some G =>
    match elabStructs G prog 0 G.structs, elabFns G (prog.filter (·.fnName?.isSome)),
          G.fn? "main" with
    | some structs, some fns, some main =>
      match G.fns[main]? with
      | some m =>
        if m.params = [] ∧ m.ret = .unit
        then some ⟨structs, G.enums.map (·.variants.map (·.2)), fns, main⟩
        else none
      | none => none
    | _, _, _ => none

/-! ## Examples

Hand-built source programs, elaborated and run in Core (`none`: rejected).
Traces are newest first. -/
namespace Elab.Examples
open Surface

private def lit (n : Nat) : SExpr := .int false n none
private def var (x : String) : SExpr := .place (.var x)
private def say (e : SExpr) (rest : SBlock) : SBlock := .stmt true (.print e) rest
private def main (body : SBlock) : SItem := .fn "main" [] .unit body
private def run (p : SProgram) : Option Obs := (elaborate p).map (Core.run 50)

/-- `struct P { x: i32, y: i32 }` whose `Drop` prints `self.x`. -/
private def structP : List SItem :=
  [.struct "P" [("x", .int .i32), ("y", .int .i32)],
   .dropImpl "P" (say (.place (.field (.var "self") "x")) .nil)]
/-- `P { y: 2, x: 1 }`, in a `Box` if `boxed`. -/
private def newP (boxed : Bool) : SExpr :=
  let e : SExpr := .structLit "P" (.cons "y" (lit 2) (.cons "x" (lit 1) .nil))
  if boxed then .boxNew e else e

-- `let x = 1; let x: u8 = 200; println!(x); let y = x + 55; println!(y);`: shadowing,
-- and the literal `55` takes the type `u8` from the left operand.
#guard run [main (.letS false "x" none (lit 1) (.letS false "x" (some (.int .u8)) (lit 200)
  (say (var "x") (.letS false "y" none (.bin (.op .add) (var "x") (lit 55)) (say (var "y") .nil)))))]
  = some (.done [.int 255, .int 200])
-- `let x: u8 = 200; println!(x + 56)` overflows.
#guard run [main (.letS false "x" (some (.int .u8)) (lit 200)
  (say (.bin (.op .add) (var "x") (lit 56)) .nil))] = some (.panic [])
-- `let x: u8 = 256;` and `-5u8` are rejected.
#guard run [main (.letS false "x" (some (.int .u8)) (lit 256) .nil)] = none
#guard run [main (say (.int true 5 (some .u8)) .nil)] = none
-- Parameters take slots in order: `fn sub(a: i32, b: i32) -> i32 { a - b }`; wrong arity.
#guard run [.fn "sub" [⟨false, "a", .int .i32⟩, ⟨false, "b", .int .i32⟩] (.int .i32)
    (.tail (.bin (.op .sub) (var "a") (var "b"))),
  main (say (.call "sub" (.cons (lit 10) (.cons (lit 3) .nil))) .nil)] = some (.done [.int 7])
#guard run [.fn "sub" [⟨false, "a", .int .i32⟩, ⟨false, "b", .int .i32⟩] (.int .i32)
    (.tail (.bin (.op .sub) (var "a") (var "b"))),
  main (say (.call "sub" (.cons (lit 10) .nil)) .nil)] = none
-- A local variable hides a function: `let f = 2; f();`.
#guard run [.fn "f" [] (.int .i32) (.tail (lit 1)),
  main (.letS false "f" none (lit 2) (.stmt true (.call "f" .nil) .nil))] = none
-- Fields written out of order, read through a `Box`, and the `Drop` impl at the end.
#guard run (structP ++ [main (.letS false "b" none (newP true)
  (say (.place (.field (.var "b") "y")) .nil))]) = some (.done [.int 1, .int 2])
-- Assigning through a `Box` needs `let mut`.
#guard run (structP ++ [main (.letS false "b" none (newP true)
  (.stmt true (.assign (.field (.var "b") "x") (lit 5)) .nil))]) = none
#guard run (structP ++ [main (.letS true "b" none (newP true)
  (.stmt true (.assign (.field (.var "b") "x") (lit 5)) .nil))]) = some (.done [.int 5])
-- Moving out of a field is rejected; moving the whole variable is not.
#guard run (structP ++ [.struct "Q" [("p", .named "P")], main
  (.letS false "q" none (.structLit "Q" (.cons "p" (newP false) .nil))
    (.letS false "r" none (.place (.field (.var "q") "p")) .nil))]) = none
#guard run (structP ++ [.struct "Q" [("p", .named "P")], main
  (.letS false "q" none (.structLit "Q" (.cons "p" (newP false) .nil))
    (.letS false "r" none (var "q") .nil))]) = some (.done [.int 1])
-- In a `Drop` impl, `self` may be assigned field by field but not moved or replaced.
#guard run [.struct "P" [("x", .int .i32)], .dropImpl "P" (.letS false "s" none (var "self") .nil),
  main .nil] = none
#guard run [.struct "P" [("x", .int .i32)],
  .dropImpl "P" (.stmt true (.assign (.var "self") (.structLit "P" (.cons "x" (lit 1) .nil))) .nil),
  main .nil] = none
#guard run [.struct "P" [("x", .int .i32)],
  .dropImpl "P" (.stmt true (.assign (.field (.var "self") "x") (lit 7))
    (say (.place (.field (.var "self") "x")) .nil)),
  main (.letS false "p" none (.structLit "P" (.cons "x" (lit 1) .nil)) .nil)]
  = some (.done [.int 7])
-- A conditional move: `let a = mk(1); let b = mk(2); if true { let c = a; } println!("{}", 100);`
-- drops `a` (through `c`) inside the `if`, then `b` at the end.
#guard run ([.struct "S" [("v", .int .i32)], .dropImpl "S" (say (.place (.field (.var "self") "v")) .nil),
  .fn "mk" [⟨false, "v", .int .i32⟩] (.named "S") (.tail (.structLit "S" (.cons "v" (var "v") .nil)))] ++
  [main (.letS false "a" none (.call "mk" (.cons (lit 1) .nil))
    (.letS false "b" none (.call "mk" (.cons (lit 2) .nil))
      (.stmt false (.ifOnly (.bool true) (.letS false "c" none (var "a") .nil))
        (say (lit 100) .nil))))]) = some (.done [.int 2, .int 100, .int 1])
-- Recursion: `fn fact(n: u64) -> u64 { if n == 0 { 1 } else { n * fact(n - 1) } }`.
#guard run [.fn "fact" [⟨false, "n", .int .u64⟩] (.int .u64)
    (.tail (.ite (.bin (.op .eq) (var "n") (lit 0)) (.tail (lit 1))
      (.tail (.bin (.op .mul) (var "n") (.call "fact" (.cons (.bin (.op .sub) (var "n") (lit 1)) .nil)))))),
  main (say (.call "fact" (.cons (lit 20) .nil)) .nil)] = some (.done [.int 2432902008176640000])
-- No `main`, or a `main` with parameters, is rejected.
#guard run [.fn "f" [] .unit .nil] = none
#guard run [.fn "main" [⟨false, "a", .int .i32⟩] .unit .nil] = none

end Elab.Examples

end RustSpec
