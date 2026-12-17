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

`elabMatch` does the four `match` rules, given the results of their recursive
premises. `matchPlace` is tried first; only if it fails and the path is not empty is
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

/-- The place a scrutinee names, if it is one. -/
def placeOf : SExpr → Option SPlace
  | .place sp => some sp
  | _ => none

/-- The four `match` rules, given the results of their recursive premises: `sc` is the
scrutinee elaborated with nothing expected, and `arms Δ' scr` the arms elaborated in `Δ'`
for scrutinee kind `scr`.

On a place of enum type, `matchPlace` is tried first, and only if it fails and the path is
not empty, `matchUnbox`. On a place of another type only `matchInt` can apply, and on
anything else `matchValue` or `matchInt`, by the type of `sc`. -/
def elabMatch (G : Globals) (Δ : Locals) (s : SExpr) (sc : Option (Core.Expr × Ty))
    (arms : Locals → Scrut → Option (List CArm)) : Option (Core.Expr × Ty) :=
  match placeOf s with
  | some sp =>
    match elabP G Δ sp with
    | some (v, p, .enum eid) =>
      match (match arms Δ (.enum eid false (p.path.isEmpty && v.name != "self")) with
             | some cs => finishPlace G eid p cs
             | none => none) with
      | some r => some r
      | none =>
        if p.path ≠ [] then
          match sc with
          | some (c, T) =>
            if T = .enum eid then
              match arms (Δ.push "" (.enum eid) false) (.enum eid true true) with
              | some cs => if anyMoving cs = true then finishOwned G Δ eid c cs else none
              | none => none
            else none
          | none => none
        else none
    | _ =>
      match sc with
      | some (c, .int t) =>
        match arms (Δ.push "" (.int t) false) (.int t) with
        | some cs => finishInt G Δ t c cs
        | none => none
      | _ => none
  | none =>
    match sc with
    | some (c, .enum eid) =>
      match arms (Δ.push "" (.enum eid) false) (.enum eid true true) with
      | some cs => finishOwned G Δ eid c cs
      | none => none
    | some (c, .int t) =>
      match arms (Δ.push "" (.int t) false) (.int t) with
      | some cs => finishInt G Δ t c cs
      | none => none
    | _ => none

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
  | .matchE s arms =>
    elabMatch G Δ s (elabE G K Δ none s) (fun Δ' sc => elabArms G K Δ' exp sc [] arms)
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

/-! ## Examples for milestone 2

Each program was compiled and run with rustc 1.95.0 and the flags of
`docs/milestone-1.md`; the expected output in each `#guard` is what the rustc binary
printed (oldest first here). The Rust source is in the comment above each test. -/
namespace Elab.Tests
open Surface

private def n (k : Nat) : SExpr := .int false k none
private def ng (k : Nat) : SExpr := .int true k none
private def x (s : String) : SExpr := .place (.var s)
private def fx (s f : String) : SExpr := .place (.field (.var s) f)
private def dx (s : String) : SExpr := .place (.deref (.var s))
private def bin (o : BinOp) (a b : SExpr) : SExpr := .bin (.op o) a b
private def pr (e : SExpr) : SExpr := .print e
private def sargs : List SExpr → SArgs | [] => .nil | e :: es => .cons e (sargs es)
private def call (f : String) (es : List SExpr) : SExpr := .call f (sargs es)
private def vr (e v : String) (es : List SExpr) : SExpr := .variant e v (sargs es)
private def D (k : SExpr) : SExpr := .structLit "D" (.cons "id" k .nil)
private def tD : STy := .named "D"
private def opA (o : BinOp) (v : String) (e : SExpr) : SExpr := .opAssign o (.var v) e
private def asg (v : String) (e : SExpr) : SExpr := .assign (.var v) e

/-- Statements: `.l m x ty e` is a `let`, `.s e` is `e;`, `.ns e` is `e` without `;`. As
in the parser, an `.ns e` at the end of a block without a value is the value. -/
private inductive St | l (m : Bool) (x : String) (ty : Option STy) (e : SExpr) | s (e : SExpr) | ns (e : SExpr)
private def blk : List St → Option SExpr → SBlock
  | [], none => .nil
  | [], some e => .tail e
  | [.ns e], none => .tail e
  | .l m x ty e :: r, t => .letS m x ty e (blk r t)
  | .s e :: r, t => .stmt true e (blk r t)
  | .ns e :: r, t => .stmt false e (blk r t)
private def bl (ss : List St) (t : Option SExpr := none) : SExpr := .block (blk ss t)
private def fn (name : String) (ps : List (String × STy)) (ret : STy) (ss : List St)
    (t : Option SExpr := none) : SItem :=
  .fn name (ps.map fun (x, ty) => ⟨false, x, ty⟩) ret (blk ss t)
private def main (ss : List St) (t : Option SExpr := none) : SItem := fn "main" [] .unit ss t

private def pv (e v : String) (bs : List (Option String)) : SPat := .variant e v (bs.map (⟨false, ·⟩))
private def sarms : List (SPat × SExpr) → SArms
  | [] => .nil
  | (p, e) :: r => .cons p e (sarms r)
private def mtch (s : SExpr) (as : List (SPat × SExpr)) : SExpr := .matchE s (sarms as)
/-- `if let p = s {t} else {e}`, as the parser reads it. -/
private def ifLet (p : SPat) (s : SExpr) (t e : SBlock) : SExpr := mtch s [(p, .block t), (.wild, .block e)]
/-- `while let p = s {b}`, as the parser reads it. -/
private def whileLet (p : SPat) (s : SExpr) (b : SBlock) : SExpr :=
  .loop (.tail (mtch s [(p, .block b), (.wild, .brk)]))
private def forIn (v : Option String) (a b : SExpr) (body : SBlock) (m := false) : SExpr :=
  .forE ⟨m, v⟩ a b body

/-- `struct D { id: i32 }` whose `Drop` prints `self.id`. -/
private def structD : List SItem :=
  [.struct "D" [("id", .int .i32)], .dropImpl "D" (blk [.s (pr (fx "self" "id"))] none)]

private def run (p : SProgram) (fuel : Nat := 1000) : Option Obs := (elaborate p).map (Core.run fuel)
/-- A run that finished and printed these integers, oldest first. -/
private def done (l : List Int) : Option Obs := some (.done (l.reverse.map .int))
private def panicked (l : List Int) : Option Obs := some (.panic (l.reverse.map .int))

/-! ### Enums and `match` -/

/- e01
enum E { A, B(i32, bool), C(u8) }
fn show(e: E) -> i32 {
    match e { E::A => 1, E::B(n, b) => { if b { n } else { -n } } E::C(_) => 3 }
}
fn main() { println!("{}", show(E::A)); println!("{}", show(E::B(5, false)));
            println!("{}", show(E::C(7))); }
rustc: 1 -5 3 -/
private def enumE : SItem := .enum "E" [("A", []), ("B", [.int .i32, .bool]), ("C", [.int .u8])]
#guard run [enumE,
  fn "show" [("e", .named "E")] (.int .i32) [] (some (mtch (x "e")
    [(pv "E" "A" [], n 1),
     (pv "E" "B" [some "n", some "b"],
       bl [] (some (.ite (x "b") (blk [] (some (x "n"))) (blk [] (some (.un .neg (x "n"))))))),
     (pv "E" "C" [none], n 3)])),
  main [.s (pr (call "show" [vr "E" "A" []])), .s (pr (call "show" [vr "E" "B" [n 5, .bool false]])),
    .s (pr (call "show" [vr "E" "C" [n 7]]))]] = done [1, -5, 3]

/- e06: moving and non-moving arms on a variable.
enum E { A(i32), B(D, i32), C }
fn main() {
    let e = E::B(D { id: 1 }, 2);
    match e { E::A(n) => println!("{}", n), E::B(d, n) => { println!("{}", n); } E::C => println!("{}", 0), }
    println!("{}", 100);
    let f = E::B(D { id: 3 }, 4);
    match f { E::A(n) => println!("{}", n), E::B(_, n) => println!("{}", n), E::C => {} }
    println!("{}", 101);
    let g = E::A(5);
    match g { E::B(d, _) => println!("{}", 6), _ => println!("{}", 7) }
    println!("{}", 102);
}
rustc: 2 1 100 4 101 7 102 3 (`f` was not moved: its `D` is dropped at the end) -/
private def enumE2 : SItem := .enum "E" [("A", [.int .i32]), ("B", [tD, .int .i32]), ("C", [])]
#guard run (structD ++ [enumE2, main
  [.l false "e" none (vr "E" "B" [D (n 1), n 2]),
   .ns (mtch (x "e") [(pv "E" "A" [some "n"], pr (x "n")),
     (pv "E" "B" [some "d", some "n"], bl [.s (pr (x "n"))]), (pv "E" "C" [], pr (n 0))]),
   .s (pr (n 100)),
   .l false "f" none (vr "E" "B" [D (n 3), n 4]),
   .ns (mtch (x "f") [(pv "E" "A" [some "n"], pr (x "n")),
     (pv "E" "B" [none, some "n"], pr (x "n")), (pv "E" "C" [], bl [])]),
   .s (pr (n 101)),
   .l false "g" none (vr "E" "A" [n 5]),
   .ns (mtch (x "g") [(pv "E" "B" [some "d", none], pr (n 6)), (.wild, pr (n 7))]),
   .s (pr (n 102))]]) = done [2, 1, 100, 4, 101, 7, 102, 3]

/- e07: the variables of an arm are dropped last one first, on a variable and on a call.
enum P { Two(D, D), Three(D, i32, D) }
fn mk() -> P { P::Two(D { id: 3 }, D { id: 4 }) }
fn main() {
    let p = P::Two(D { id: 1 }, D { id: 2 });
    match p { P::Two(a, b) => { println!("{}", 0); } P::Three(a, _, c) => {} }
    match mk() { P::Two(a, b) => { println!("{}", 10); } P::Three(a, _, c) => {} }
    let q = P::Three(D { id: 5 }, 6, D { id: 7 });
    match q { P::Two(a, b) => {} P::Three(x, n, y) => { println!("{}", n); } }
    println!("{}", 99);
}
rustc: 0 2 1 10 4 3 6 7 5 99 -/
#guard run (structD ++ [.enum "P" [("Two", [tD, tD]), ("Three", [tD, .int .i32, tD])],
  fn "mk" [] (.named "P") [] (some (vr "P" "Two" [D (n 3), D (n 4)])),
  main
  [.l false "p" none (vr "P" "Two" [D (n 1), D (n 2)]),
   .ns (mtch (x "p") [(pv "P" "Two" [some "a", some "b"], bl [.s (pr (n 0))]),
     (pv "P" "Three" [some "a", none, some "c"], bl [])]),
   .ns (mtch (call "mk" []) [(pv "P" "Two" [some "a", some "b"], bl [.s (pr (n 10))]),
     (pv "P" "Three" [some "a", none, some "c"], bl [])]),
   .l false "q" none (vr "P" "Three" [D (n 5), n 6, D (n 7)]),
   .ns (mtch (x "q") [(pv "P" "Two" [some "a", some "b"], bl []),
     (pv "P" "Three" [some "x", some "n", some "y"], bl [.s (pr (x "n"))])]),
   .s (pr (n 99))]]) = done [0, 2, 1, 10, 4, 3, 6, 7, 5, 99]

/- e08: `match *x`, moving (`matchUnbox`) and not (`matchPlace`).
enum L { Nil, Cons(i32, Box<L>) }
enum E { A(i32), B(D) }
fn sum(l: Box<L>) -> i32 { match *l { L::Nil => 0, L::Cons(v, rest) => v + sum(rest) } }
fn head(b: Box<L>) -> i32 { match *b { L::Nil => -1, L::Cons(v, _) => v } }
fn main() {
    let l = Box::new(L::Cons(1, Box::new(L::Cons(2, Box::new(L::Cons(3, Box::new(L::Nil)))))));
    println!("{}", sum(l));
    println!("{}", head(Box::new(L::Cons(8, Box::new(L::Nil)))));
    let b = Box::new(E::B(D { id: 4 }));
    match *b { E::A(n) => println!("{}", n), E::B(d) => println!("{}", 40) }
    println!("{}", 41);
    let c = Box::new(E::B(D { id: 5 }));
    match *c { E::A(n) => println!("{}", n), E::B(_) => println!("{}", 50) }
    println!("{}", 51);
    let bb = Box::new(Box::new(E::B(D { id: 6 })));
    match **bb { E::B(d) => println!("{}", 60), E::A(_) => {} }
    println!("{}", 61);
}
rustc: 6 8 40 4 41 50 51 60 6 61 5 -/
private def enumL : SItem := .enum "L" [("Nil", []), ("Cons", [.int .i32, .box (.named "L")])]
private def cons (v : SExpr) (rest : SExpr) : SExpr := vr "L" "Cons" [v, .boxNew rest]
#guard run (structD ++ [enumL, .enum "E" [("A", [.int .i32]), ("B", [tD])],
  fn "sum" [("l", .box (.named "L"))] (.int .i32) [] (some (mtch (dx "l")
    [(pv "L" "Nil" [], n 0),
     (pv "L" "Cons" [some "v", some "rest"], bin .add (x "v") (call "sum" [x "rest"]))])),
  fn "head" [("b", .box (.named "L"))] (.int .i32) [] (some (mtch (dx "b")
    [(pv "L" "Nil" [], ng 1), (pv "L" "Cons" [some "v", none], x "v")])),
  main
  [.l false "l" none (.boxNew (cons (n 1) (cons (n 2) (cons (n 3) (vr "L" "Nil" []))))),
   .s (pr (call "sum" [x "l"])),
   .s (pr (call "head" [.boxNew (cons (n 8) (vr "L" "Nil" []))])),
   .l false "b" none (.boxNew (vr "E" "B" [D (n 4)])),
   .ns (mtch (dx "b") [(pv "E" "A" [some "n"], pr (x "n")), (pv "E" "B" [some "d"], pr (n 40))]),
   .s (pr (n 41)),
   .l false "c" none (.boxNew (vr "E" "B" [D (n 5)])),
   .ns (mtch (dx "c") [(pv "E" "A" [some "n"], pr (x "n")), (pv "E" "B" [none], pr (n 50))]),
   .s (pr (n 51)),
   .l false "bb" none (.boxNew (.boxNew (vr "E" "B" [D (n 6)]))),
   .ns (mtch (.place (.deref (.deref (.var "bb")))) [(pv "E" "B" [some "d"], pr (n 60)),
     (pv "E" "A" [none], bl [])]),
   .s (pr (n 61))]]) = done [6, 8, 40, 4, 41, 50, 51, 60, 6, 61, 5]

/- e09: recursion over a list, and `while let` walking down one.
enum List { Nil, Cons(i32, Box<List>) }
fn build(n: i32) -> List { if n == 0 { List::Nil } else { List::Cons(n, Box::new(build(n - 1))) } }
fn sum(l: List) -> i32 { match l { List::Nil => 0, List::Cons(v, rest) => v + sum(*rest) } }
fn len(l: List) -> i32 {
    let mut n = 0;
    let mut cur = l;
    while let List::Cons(_, rest) = cur { n += 1; cur = *rest; }
    n
}
fn main() { println!("{}", sum(build(10))); println!("{}", len(build(7))); }
rustc: 55 7 -/
private def listProg : SProgram :=
  [.enum "List" [("Nil", []), ("Cons", [.int .i32, .box (.named "List")])],
   fn "build" [("n", .int .i32)] (.named "List") [] (some (.ite (bin .eq (x "n") (n 0))
     (blk [] (some (vr "List" "Nil" [])))
     (blk [] (some (vr "List" "Cons" [x "n", .boxNew (call "build" [bin .sub (x "n") (n 1)])]))))),
   fn "sum" [("l", .named "List")] (.int .i32) [] (some (mtch (x "l")
     [(pv "List" "Nil" [], n 0),
      (pv "List" "Cons" [some "v", some "rest"], bin .add (x "v") (call "sum" [dx "rest"]))])),
   fn "len" [("l", .named "List")] (.int .i32)
     [.l true "n" none (n 0), .l true "cur" none (x "l"),
      .ns (whileLet (pv "List" "Cons" [none, some "rest"]) (x "cur")
        (blk [.s (opA .add "n" (n 1)), .s (asg "cur" (dx "rest"))] none))] (some (x "n")),
   main [.s (pr (call "sum" [call "build" [n 10]])), .s (pr (call "len" [call "build" [n 7]]))]]
#guard run listProg = done [55, 7]

/- e11: `match` on integers.
fn name(n: i32) -> i32 { match n { 0 => 100, 1 => 200, -1 => 300, _ => n * 2 } }
fn main() {
    for i in -2..3 { println!("{}", name(i)); }
    let b: u8 = 7;
    match b % 3 { 0 => println!("{}", 0), 1 => println!("{}", 1), _ => println!("{}", 2) }
    let big: u64 = 18446744073709551615;
    match big { 18446744073709551615 => println!("{}", true), _ => println!("{}", false) }
}
rustc: -4 300 100 200 4 1 true -/
#guard run [fn "name" [("n", .int .i32)] (.int .i32) [] (some (mtch (x "n")
    [(.int false 0, n 100), (.int false 1, n 200), (.int true 1, n 300),
     (.wild, bin .mul (x "n") (n 2))])),
  main [.ns (forIn (some "i") (ng 2) (n 3) (blk [.s (pr (call "name" [x "i"]))] none)),
    .l false "b" (some (.int .u8)) (n 7),
    .ns (mtch (bin .rem (x "b") (n 3)) [(.int false 0, pr (n 0)), (.int false 1, pr (n 1)),
      (.wild, pr (n 2))]),
    .l false "big" (some (.int .u64)) (n 18446744073709551615)]
    (some (mtch (x "big") [(.int false 18446744073709551615, pr (.bool true)),
      (.wild, pr (.bool false))]))]
  = some (.done [.bool true, .int 1, .int 4, .int 200, .int 100, .int 300, .int (-4)])

/- e13: `if let` on a variable and on a call (the parser reads it as a `match`).
enum E { A(i32), B(D), C }
fn mk(k: i32) -> E { if k == 0 { E::A(1) } else if k == 1 { E::B(D { id: 2 }) } else { E::C } }
fn main() {
    let e = mk(0);
    if let E::A(n) = e { println!("{}", n); } else { println!("{}", 0); }
    if let E::B(d) = mk(1) { println!("{}", 20); } else { println!("{}", 21); }
    println!("{}", 99);
}
rustc: 1 20 2 99 -/
private def enumE3 : SItem := .enum "E" [("A", [.int .i32]), ("B", [tD]), ("C", [])]
private def mkE3 : SItem := fn "mk" [("k", .int .i32)] (.named "E") [] (some (.ite (bin .eq (x "k") (n 0))
    (blk [] (some (vr "E" "A" [n 1])))
    (blk [] (some (.ite (bin .eq (x "k") (n 1)) (blk [] (some (vr "E" "B" [D (n 2)])))
      (blk [] (some (vr "E" "C" []))))))))
#guard run (structD ++ [enumE3, mkE3, main
  [.l false "e" none (call "mk" [n 0]),
   .ns (ifLet (pv "E" "A" [some "n"]) (x "e") (blk [.s (pr (x "n"))] none) (blk [.s (pr (n 0))] none)),
   .ns (ifLet (pv "E" "B" [some "d"]) (call "mk" [n 1]) (blk [.s (pr (n 20))] none)
     (blk [.s (pr (n 21))] none)),
   .s (pr (n 99))]]) = done [1, 20, 2, 99]
/- Not accepted, although rustc accepts it (rustc: 30 99): the temporary `mk(2)` may hold
an `E::B`, which an arm that does not take its `D` would leave behind (`owned`).
    if let E::A(n) = mk(2) { println!("{}", n); } else { println!("{}", 30); } -/
#guard run (structD ++ [enumE3, mkE3, main
  [.ns (ifLet (pv "E" "A" [some "n"]) (call "mk" [n 2]) (blk [.s (pr (x "n"))] none)
     (blk [.s (pr (n 30))] none)),
   .s (pr (n 99))]]) = none

/- e14: `match` on a call, as the value of a block with locals and of a `let`.
enum E { A(i32), B(D, i32), C }
fn mk(n: i32) -> E { E::B(D { id: n }, n + 10) }
fn t() -> i32 { let a = D { id: 1 }; match mk(2) { E::B(d, n) => n, E::A(n) => n, E::C => 0 } }
fn main() {
    println!("{}", t());
    let r = match mk(3) { E::B(d, n) => { println!("{}", n); n + 1 } _ => 0 };
    println!("{}", r);
}
rustc: 2 1 12 13 3 14 -/
#guard run (structD ++ [enumE2,
  fn "mk" [("n", .int .i32)] (.named "E") [] (some (vr "E" "B" [D (x "n"), bin .add (x "n") (n 10)])),
  fn "t" [] (.int .i32) [.l false "a" none (D (n 1))] (some (mtch (call "mk" [n 2])
    [(pv "E" "B" [some "d", some "n"], x "n"), (pv "E" "A" [some "n"], x "n"), (pv "E" "C" [], n 0)])),
  main [.s (pr (call "t" [])),
    .l false "r" none (mtch (call "mk" [n 3])
      [(pv "E" "B" [some "d", some "n"], bl [.s (pr (x "n"))] (some (bin .add (x "n") (n 1)))),
       (.wild, n 0)]),
    .s (pr (x "r"))]]) = done [2, 1, 12, 13, 3, 14]

/-! ### Loops, `break`, `continue`, `return` -/

/- e02: drops at `break` and at the end of each round.
fn main() {
    let a = D { id: 1 };
    let mut i = 0;
    loop {
        let b = D { id: 10 + i };
        let c = D { id: 20 + i };
        i += 1;
        if i == 2 { break; }
        println!("{}", 100 + i);
    }
    println!("{}", 999);
}
rustc: 101 20 10 21 11 999 1 -/
#guard run (structD ++ [main
  [.l false "a" none (D (n 1)), .l true "i" none (n 0),
   .ns (.loop (blk [.l false "b" none (D (bin .add (n 10) (x "i"))),
     .l false "c" none (D (bin .add (n 20) (x "i"))),
     .s (opA .add "i" (n 1)),
     .ns (.ifOnly (bin .eq (x "i") (n 2)) (blk [.s .brk] none)),
     .s (pr (bin .add (n 100) (x "i")))] none)),
   .s (pr (n 999))]]) = done [101, 20, 10, 21, 11, 999, 1]

/- e03: `for` with `continue`.
fn main() {
    for i in 0..4 {
        let d = D { id: i };
        if i % 2 == 0 { continue; }
        let e = D { id: 10 + i };
        println!("{}", 100 + i);
    }
}
rustc: 0 101 11 1 2 103 13 3 -/
#guard run (structD ++ [main [] (some (forIn (some "i") (n 0) (n 4)
  (blk [.l false "d" none (D (x "i")),
    .ns (.ifOnly (bin .eq (bin .rem (x "i") (n 2)) (n 0)) (blk [.s .cont] none)),
    .l false "e" none (D (bin .add (n 10) (x "i"))),
    .s (pr (bin .add (n 100) (x "i")))] none)))]) = done [0, 101, 11, 1, 2, 103, 13, 3]

/- e04: drops at `return`: locals last one first, then the parameters; reading a local,
moving one out.
fn f(p: D, n: i32) -> i32 {
    let a = D { id: 1 };
    if n > 0 { let b = D { id: 2 }; return n + 10; }
    let c = D { id: 3 };
    n
}
fn g(n: i32) -> i32 { let a = D { id: n }; let b = D { id: 2 }; return a.id + 100; }
fn h(n: i32) -> D { let a = D { id: n }; let b = D { id: 4 }; return a; }
fn main() {
    println!("{}", f(D { id: 50 }, 5));
    println!("{}", f(D { id: 60 }, 0));
    println!("{}", g(7));
    let d = h(9);
    println!("{}", 77);
}
rustc: 2 1 50 15 3 1 60 0 2 7 107 4 77 9 -/
#guard run (structD ++ [
  fn "f" [("p", tD), ("n", .int .i32)] (.int .i32)
    [.l false "a" none (D (n 1)),
     .ns (.ifOnly (bin .gt (x "n") (n 0))
       (blk [.l false "b" none (D (n 2)), .s (.ret (bin .add (x "n") (n 10)))] none)),
     .l false "c" none (D (n 3))] (some (x "n")),
  fn "g" [("n", .int .i32)] (.int .i32)
    [.l false "a" none (D (x "n")), .l false "b" none (D (n 2)),
     .s (.ret (bin .add (fx "a" "id") (n 100)))],
  fn "h" [("n", .int .i32)] tD
    [.l false "a" none (D (x "n")), .l false "b" none (D (n 4)), .s (.ret (x "a"))],
  main [.s (pr (call "f" [D (n 50), n 5])), .s (pr (call "f" [D (n 60), n 0])),
    .s (pr (call "g" [n 7])), .l false "d" none (call "h" [n 9]), .s (pr (n 77))]])
  = done [2, 1, 50, 15, 3, 1, 60, 0, 2, 7, 107, 4, 77, 9]

/- e05: `return` from an arm inside a loop.
enum E { A, B(D) }
fn g(e: E) -> i32 {
    let x = D { id: 7 };
    loop {
        let y = D { id: 8 };
        match e {
            E::A => { return x.id; }
            E::B(d) => { let z = D { id: 9 }; return d.id; }
        }
    }
}
fn main() { println!("{}", g(E::A)); println!("{}", g(E::B(D { id: 5 }))); }
rustc: 8 7 7 9 5 8 7 5 -/
#guard run (structD ++ [.enum "E" [("A", []), ("B", [tD])],
  fn "g" [("e", .named "E")] (.int .i32) [.l false "x" none (D (n 7))]
    (some (.loop (blk [.l false "y" none (D (n 8))] (some (mtch (x "e")
      [(pv "E" "A" [], bl [.s (.ret (fx "x" "id"))]),
       (pv "E" "B" [some "d"], bl [.l false "z" none (D (n 9)), .s (.ret (fx "d" "id"))])]))))),
  main [.s (pr (call "g" [vr "E" "A" []])), .s (pr (call "g" [vr "E" "B" [D (n 5)]]))]])
  = done [8, 7, 7, 9, 5, 8, 7, 5]

/- e10: `if`/`else` with one side returning.
fn pick(c: bool) -> i32 { let d = D { id: 1 }; let x = if c { 5 } else { return 7; }; x + 1 }
fn pick2(c: bool) -> i32 { let x: i32 = if c { return 3; } else { 8 }; x }
fn main() { println!("{}", pick(true)); println!("{}", pick(false));
            println!("{}", pick2(true)); println!("{}", pick2(false)); }
rustc: 1 6 1 7 3 8 -/
#guard run (structD ++ [
  fn "pick" [("c", .bool)] (.int .i32)
    [.l false "d" none (D (n 1)),
     .l false "x" none (.ite (x "c") (blk [] (some (n 5))) (blk [.s (.ret (n 7))] none))]
    (some (bin .add (x "x") (n 1))),
  fn "pick2" [("c", .bool)] (.int .i32)
    [.l false "x" (some (.int .i32)) (.ite (x "c") (blk [.s (.ret (n 3))] none) (blk [] (some (n 8))))]
    (some (x "x")),
  main [.s (pr (call "pick" [.bool true])), .s (pr (call "pick" [.bool false])),
    .s (pr (call "pick2" [.bool true])), .s (pr (call "pick2" [.bool false]))]])
  = done [1, 6, 1, 7, 3, 8]

/- e12: `while` and compound assignment; `y += e` runs `e` before it reads `y`.
fn main() {
    let mut i = 0;
    let mut s: u64 = 1;
    while i < 10 { i += 1; s *= 3; }
    println!("{}", s);
    let mut x = 100;
    x -= 7; println!("{}", x);
    x /= 4; println!("{}", x);
    x %= 7; println!("{}", x);
    let mut y = 5;
    y += { y = 10; 1 };
    println!("{}", y);
    let mut z: u8 = 250;
    z += 10;
    println!("{}", z);
}
rustc: 59049 93 23 2 11, then the overflow panic (exit 134) -/
#guard run [main
  [.l true "i" none (n 0), .l true "s" (some (.int .u64)) (n 1),
   .ns (.whileE (bin .lt (x "i") (n 10)) (blk [.s (opA .add "i" (n 1)), .s (opA .mul "s" (n 3))] none)),
   .s (pr (x "s")),
   .l true "x" none (n 100),
   .s (opA .sub "x" (n 7)), .s (pr (x "x")),
   .s (opA .div "x" (n 4)), .s (pr (x "x")),
   .s (opA .rem "x" (n 7)), .s (pr (x "x")),
   .l true "y" none (n 5),
   .s (opA .add "y" (bl [.s (asg "y" (n 10))] (some (n 1)))),
   .s (pr (x "y")),
   .l true "z" (some (.int .u8)) (n 250),
   .s (opA .add "z" (n 10)),
   .s (pr (x "z"))]] = panicked [59049, 93, 23, 2, 11]

/- e15: more loops: `loop` as a value that never comes, `break`, nested `for`, `for` over
`u8` and `i64`, `for mut`, `for _`, an empty range.
fn f() -> i32 { loop { return 5; } }
fn first_mult(k: u64) -> u64 { let mut i: u64 = 1; loop { if i % k == 0 { break; } i += 1; } i }
fn main() {
    println!("{}", f());
    println!("{}", first_mult(7));
    let mut total = 0;
    for i in 0..5 { for j in 0..5 { if j > i { break; } total += j; } }
    println!("{}", total);
    let n: u8 = 3;
    for k in 0..n { println!("{}", k); }
    let a: i64 = -2;
    for mut k in a..1 { k *= 10; println!("{}", k); }
    for _ in 0..2 { println!("{}", 42); }
    for k in 5..3 { println!("{}", k); }
}
rustc: 5 7 20 0 1 2 -20 -10 0 42 42 -/
#guard run [
  fn "f" [] (.int .i32) [] (some (.loop (blk [.s (.ret (n 5))] none))),
  fn "first_mult" [("k", .int .u64)] (.int .u64)
    [.l true "i" (some (.int .u64)) (n 1),
     .ns (.loop (blk [.ns (.ifOnly (bin .eq (bin .rem (x "i") (x "k")) (n 0)) (blk [.s .brk] none)),
       .s (opA .add "i" (n 1))] none))] (some (x "i")),
  main [.s (pr (call "f" [])), .s (pr (call "first_mult" [n 7])),
    .l true "total" none (n 0),
    .ns (forIn (some "i") (n 0) (n 5) (blk [] (some (forIn (some "j") (n 0) (n 5)
      (blk [.ns (.ifOnly (bin .gt (x "j") (x "i")) (blk [.s .brk] none)),
        .s (opA .add "total" (x "j"))] none))))),
    .s (pr (x "total")),
    .l false "n" (some (.int .u8)) (n 3),
    .ns (forIn (some "k") (n 0) (x "n") (blk [.s (pr (x "k"))] none)),
    .l false "a" (some (.int .i64)) (ng 2),
    .ns (forIn (some "k") (x "a") (n 1) (blk [.s (opA .mul "k" (n 10)), .s (pr (x "k"))] none) true),
    .ns (forIn none (n 0) (n 2) (blk [.s (pr (n 42))] none))]
    (some (forIn (some "k") (n 5) (n 3) (blk [.s (pr (x "k"))] none)))]
  = done [5, 7, 20, 0, 1, 2, -20, -10, 0, 42, 42]

/- e16: code after `return`; a block that ends in a statement that never finishes.
fn f() -> i32 { return 1; }
fn g(c: bool) -> i32 { let d = D { id: 3 }; if c { return 2; } return 4; println!("{}", 5); }
fn h() -> i32 { let x: i32 = return 6; }
fn main() { println!("{}", f()); println!("{}", g(true)); println!("{}", g(false));
            println!("{}", h()); }
rustc: 1 3 2 3 4 6 -/
#guard run (structD ++ [
  fn "f" [] (.int .i32) [.s (.ret (n 1))],
  fn "g" [("c", .bool)] (.int .i32)
    [.l false "d" none (D (n 3)), .ns (.ifOnly (x "c") (blk [.s (.ret (n 2))] none)),
     .s (.ret (n 4)), .s (pr (n 5))],
  fn "h" [] (.int .i32) [.l false "x" (some (.int .i32)) (.ret (n 6))],
  main [.s (pr (call "f" [])), .s (pr (call "g" [.bool true])), .s (pr (call "g" [.bool false])),
    .s (pr (call "h" []))]]) = done [1, 3, 2, 3, 4, 6]

/- e17: moving out of a box with `*b` and `**bb`; a `Copy` content is copied.
fn main() {
    let b = Box::new(D { id: 1 }); let d = *b; println!("{}", 10);
    let bb = Box::new(Box::new(D { id: 2 })); let e = **bb; println!("{}", 20);
    let c = Box::new(D { id: 3 }); let inner = *c;
    let k = Box::new(5); let v = *k + 1; println!("{}", v);
}
rustc: 10 20 6 3 2 1 -/
#guard run (structD ++ [main
  [.l false "b" none (.boxNew (D (n 1))), .l false "d" none (dx "b"), .s (pr (n 10)),
   .l false "bb" none (.boxNew (.boxNew (D (n 2)))),
   .l false "e" none (.place (.deref (.deref (.var "bb")))), .s (pr (n 20)),
   .l false "c" none (.boxNew (D (n 3))), .l false "inner" none (dx "c"),
   .l false "k" none (.boxNew (n 5)), .l false "v" none (bin .add (dx "k") (n 1)),
   .s (pr (x "v"))]]) = done [10, 20, 6, 3, 2, 1]

/- e18: `break` and `continue` out of the arms of a `match` on a call, with `mut` bindings.
enum E { A(i32), B(D, D) }
fn mk(i: i32) -> E { if i % 2 == 0 { E::A(i) } else { E::B(D { id: 10 * i }, D { id: 10 * i + 1 }) } }
fn main() {
    let mut i = 0;
    while i < 6 {
        i += 1;
        let outer = D { id: 100 + i };
        match mk(i) {
            E::A(n) => { if n == 4 { continue; } println!("{}", n); }
            E::B(mut a, b) => { a.id += 5; if i == 5 { break; } println!("{}", a.id); }
        }
        println!("{}", 0);
    }
    println!("{}", 999);
}
rustc: 15 11 15 0 101 2 0 102 35 31 35 0 103 104 51 55 105 999 -/
#guard run (structD ++ [.enum "E" [("A", [.int .i32]), ("B", [tD, tD])],
  fn "mk" [("i", .int .i32)] (.named "E") [] (some (.ite (bin .eq (bin .rem (x "i") (n 2)) (n 0))
    (blk [] (some (vr "E" "A" [x "i"])))
    (blk [] (some (vr "E" "B" [D (bin .mul (n 10) (x "i")),
      D (bin .add (bin .mul (n 10) (x "i")) (n 1))]))))),
  main
  [.l true "i" none (n 0),
   .ns (.whileE (bin .lt (x "i") (n 6)) (blk
     [.s (opA .add "i" (n 1)),
      .l false "outer" none (D (bin .add (n 100) (x "i"))),
      .ns (.matchE (call "mk" [x "i"]) (.cons (pv "E" "A" [some "n"])
          (bl [.ns (.ifOnly (bin .eq (x "n") (n 4)) (blk [.s .cont] none)), .s (pr (x "n"))])
        (.cons (.variant "E" "B" [⟨true, some "a"⟩, ⟨false, some "b"⟩])
          (bl [.s (.opAssign .add (.field (.var "a") "id") (n 5)),
            .ns (.ifOnly (bin .eq (x "i") (n 5)) (blk [.s .brk] none)), .s (pr (fx "a" "id"))])
        .nil))),
      .s (pr (n 0))] none)),
   .s (pr (n 999))]])
  = done [15, 11, 15, 0, 101, 2, 0, 102, 35, 31, 35, 0, 103, 104, 51, 55, 105, 999]

/- e19: assigning to the scrutinee inside an arm, with and without moving.
enum E { A(i32), B(D) }
fn main() {
    let mut e = E::B(D { id: 1 });
    match e { E::B(_) => { e = E::A(7); println!("{}", 2); } E::A(n) => println!("{}", n) }
    match e { E::A(n) => { e = E::B(D { id: 8 }); println!("{}", n); } E::B(_) => {} }
    let mut f = E::B(D { id: 3 });
    match f { E::B(d) => { f = E::A(4); println!("{}", 5); } E::A(_) => {} }
    println!("{}", 9);
}
rustc: 1 2 7 5 3 9 8 -/
#guard run (structD ++ [.enum "E" [("A", [.int .i32]), ("B", [tD])], main
  [.l true "e" none (vr "E" "B" [D (n 1)]),
   .ns (mtch (x "e") [(pv "E" "B" [none], bl [.s (asg "e" (vr "E" "A" [n 7])), .s (pr (n 2))]),
     (pv "E" "A" [some "n"], pr (x "n"))]),
   .ns (mtch (x "e") [(pv "E" "A" [some "n"], bl [.s (asg "e" (vr "E" "B" [D (n 8)])), .s (pr (x "n"))]),
     (pv "E" "B" [none], bl [])]),
   .l true "f" none (vr "E" "B" [D (n 3)]),
   .ns (mtch (x "f") [(pv "E" "B" [some "d"], bl [.s (asg "f" (vr "E" "A" [n 4])), .s (pr (n 5))]),
     (pv "E" "A" [none], bl [])]),
   .s (pr (n 9))]]) = done [1, 2, 7, 5, 3, 9, 8]

/- e20: integer patterns at the ends of the range; a `match` on a literal.
fn classify(x: i64) -> u8 { match x { -9223372036854775808 => 0, -1 => 1, 0 => 2, 9223372036854775807 => 3, _ => 4 } }
fn main() {
    let v: i64 = -9223372036854775808;
    println!("{}", classify(v)); println!("{}", classify(-1));
    println!("{}", classify(9223372036854775807)); println!("{}", classify(17));
    let r = match 3 { 1 => 10, 3 => { let k = 5; k * 2 } _ => 0 };
    println!("{}", r);
}
rustc: 0 1 3 4 10 -/
#guard run [fn "classify" [("x", .int .i64)] (.int .u8) [] (some (mtch (x "x")
    [(.int true 9223372036854775808, n 0), (.int true 1, n 1), (.int false 0, n 2),
     (.int false 9223372036854775807, n 3), (.wild, n 4)])),
  main [.l false "v" (some (.int .i64)) (ng 9223372036854775808),
    .s (pr (call "classify" [x "v"])), .s (pr (call "classify" [ng 1])),
    .s (pr (call "classify" [n 9223372036854775807])), .s (pr (call "classify" [n 17])),
    .l false "r" none (mtch (n 3) [(.int false 1, n 10),
      (.int false 3, bl [.l false "k" none (n 5)] (some (bin .mul (x "k") (n 2)))), (.wild, n 0)]),
    .s (pr (x "r"))]] = done [0, 1, 3, 4, 10]

/- e21: `while let` taking a stack apart.
enum S { Empty, Node(D, Box<S>) }
fn main() {
    let mut s = S::Node(D { id: 1 }, Box::new(S::Node(D { id: 2 }, Box::new(S::Empty))));
    while let S::Node(top, rest) = s { println!("{}", 100 + top.id); s = *rest; }
    println!("{}", 0);
}
rustc: 101 1 102 2 0 -/
#guard run (structD ++ [.enum "S" [("Empty", []), ("Node", [tD, .box (.named "S")])], main
  [.l true "s" none (vr "S" "Node" [D (n 1), .boxNew (vr "S" "Node" [D (n 2), .boxNew (vr "S" "Empty" [])])]),
   .ns (whileLet (pv "S" "Node" [some "top", some "rest"]) (x "s")
     (blk [.s (pr (bin .add (n 100) (fx "top" "id"))), .s (asg "s" (dx "rest"))] none)),
   .s (pr (n 0))]]) = done [101, 1, 102, 2, 0]

/- e22: `return` out of a `while` inside a `for`.
fn find(t: i32) -> i32 {
    let a = D { id: 1 };
    for i in 0..4 {
        let b = D { id: 10 + i };
        let mut j = 0;
        while j < i { let c = D { id: 100 + j }; if i * j == t { return i * 10 + j; } j += 1; }
    }
    -1
}
fn main() { println!("{}", find(6)); println!("{}", find(100)); }
rustc: 10 100 11 100 101 12 100 101 102 13 1 32 10 100 11 100 101 12 100 101 102 13 1 -1 -/
#guard run (structD ++ [
  fn "find" [("t", .int .i32)] (.int .i32)
    [.l false "a" none (D (n 1)),
     .ns (forIn (some "i") (n 0) (n 4) (blk
       [.l false "b" none (D (bin .add (n 10) (x "i"))), .l true "j" none (n 0)]
       (some (.whileE (bin .lt (x "j") (x "i")) (blk
         [.l false "c" none (D (bin .add (n 100) (x "j"))),
          .ns (.ifOnly (bin .eq (bin .mul (x "i") (x "j")) (x "t"))
            (blk [.s (.ret (bin .add (bin .mul (x "i") (n 10)) (x "j")))] none)),
          .s (opA .add "j" (n 1))] none)))))]
    (some (ng 1)),
  main [.s (pr (call "find" [n 6])), .s (pr (call "find" [n 100]))]])
  = done [10, 100, 11, 100, 101, 12, 100, 101, 102, 13, 1, 32,
          10, 100, 11, 100, 101, 12, 100, 101, 102, 13, 1, -1]

/- e24: compound assignment through a box and to a field.
struct P { v: i32 }
fn main() {
    let mut b = Box::new(5); *b += 3; println!("{}", *b);
    let mut p = Box::new(P { v: 1 }); p.v *= 7; println!("{}", p.v);
    let mut q = P { v: 10 }; q.v -= { q.v = 100; 1 }; println!("{}", q.v);
}
rustc: 8 7 99 -/
#guard run [.struct "P" [("v", .int .i32)], main
  [.l true "b" none (.boxNew (n 5)), .s (.opAssign .add (.deref (.var "b")) (n 3)), .s (pr (dx "b")),
   .l true "p" none (.boxNew (.structLit "P" (.cons "v" (n 1) .nil))),
   .s (.opAssign .mul (.field (.var "p") "v") (n 7)), .s (pr (fx "p" "v")),
   .l true "q" none (.structLit "P" (.cons "v" (n 10) .nil)),
   .s (.opAssign .sub (.field (.var "q") "v") (bl [.s (.assign (.field (.var "q") "v") (n 100))] (some (n 1)))),
   .s (pr (fx "q" "v"))]] = done [8, 7, 99]

/- e25: `match` on a struct field, without moving.
enum E { A(i32), B(D) }
struct S { e: E, k: i32 }
fn main() {
    let s = S { e: E::A(5), k: 1 };
    match s.e { E::A(n) => println!("{}", n), E::B(_) => println!("{}", 0) }
    let t = S { e: E::B(D { id: 2 }), k: 3 };
    match t.e { E::A(n) => println!("{}", n), _ => println!("{}", t.k) }
    println!("{}", 9);
}
rustc: 5 3 9 2 -/
private def structS : List SItem :=
  [.enum "E" [("A", [.int .i32]), ("B", [tD])], .struct "S" [("e", .named "E"), ("k", .int .i32)]]
#guard run (structD ++ structS ++ [main
  [.l false "s" none (.structLit "S" (.cons "e" (vr "E" "A" [n 5]) (.cons "k" (n 1) .nil))),
   .ns (mtch (fx "s" "e") [(pv "E" "A" [some "n"], pr (x "n")), (pv "E" "B" [none], pr (n 0))]),
   .l false "t" none (.structLit "S" (.cons "e" (vr "E" "B" [D (n 2)]) (.cons "k" (n 3) .nil))),
   .ns (mtch (fx "t" "e") [(pv "E" "A" [some "n"], pr (x "n")), (.wild, pr (fx "t" "k"))]),
   .s (pr (n 9))]]) = done [5, 3, 9, 2]
/- Moving out of a field is rejected (rustc accepts it and moves the one field out):
    match t.e { E::B(d) => println!("{}", 1), _ => {} } -/
#guard run (structD ++ structS ++ [main
  [.l false "t" none (.structLit "S" (.cons "e" (vr "E" "B" [D (n 2)]) (.cons "k" (n 3) .nil))),
   .ns (mtch (fx "t" "e") [(pv "E" "B" [some "d"], pr (n 1)), (.wild, bl [])])]]) = none

/- e26: unreachable code after `break`; `return` from `main`; `if let` that moves; a `while`
condition with a block; a `loop` without `break` as the value of a `let`.
enum E { A(i32), B(D) }
fn early() { let a = D { id: 1 }; if true { let b = D { id: 2 }; return; } println!("{}", 3); }
fn main() {
    let mut i = 0;
    loop { i += 1; if i > 3 { break; println!("{}", 100); } }
    println!("{}", i);
    early();
    let e = E::B(D { id: 5 });
    if let E::B(d) = e { println!("{}", 10); } else { println!("{}", 11); }
    println!("{}", 12);
    let mut k = 0;
    while k < 3 && { k += 1; true } { println!("{}", k); }
    let x: i32 = loop { k *= 2; if k > 100 { return; } };
}
rustc: 4 2 1 10 5 12 1 2 3 -/
#guard run (structD ++ [.enum "E" [("A", [.int .i32]), ("B", [tD])],
  fn "early" [] .unit
    [.l false "a" none (D (n 1)),
     .ns (.ifOnly (.bool true) (blk [.l false "b" none (D (n 2)), .s .retUnit] none)),
     .s (pr (n 3))],
  main
  [.l true "i" none (n 0),
   .ns (.loop (blk [.s (opA .add "i" (n 1)),
     .ns (.ifOnly (bin .gt (x "i") (n 3)) (blk [.s .brk, .s (pr (n 100))] none))] none)),
   .s (pr (x "i")),
   .s (call "early" []),
   .l false "e" none (vr "E" "B" [D (n 5)]),
   .ns (ifLet (pv "E" "B" [some "d"]) (x "e") (blk [.s (pr (n 10))] none) (blk [.s (pr (n 11))] none)),
   .s (pr (n 12)),
   .l true "k" none (n 0),
   .ns (.whileE (.bin .and (bin .lt (x "k") (n 3)) (bl [.s (opA .add "k" (n 1))] (some (.bool true))))
     (blk [.s (pr (x "k"))] none)),
   .l false "x" (some (.int .i32)) (.loop (blk [.s (opA .mul "k" (n 2)),
     .ns (.ifOnly (bin .gt (x "k") (n 100)) (blk [.s .retUnit] none))] none))]])
  = done [4, 2, 1, 10, 5, 12, 1, 2, 3]
/- A `loop` with a `break` gives `()`, so this is rejected, as by rustc (E0308):
    let x: i32 = loop { if k > 100 { break; } k *= 2; return; }; -/
#guard run [main [.l true "k" none (n 0),
  .l false "x" (some (.int .i32)) (.loop (blk [.ns (.ifOnly (bin .gt (x "k") (n 100)) (blk [.s .brk] none)),
    .s (opA .mul "k" (n 2)), .s .retUnit] none))]] = none

/- e27: a `Drop` impl that matches on a field of `self` and assigns it; dropping a list
field by field; `break` from a block in an `if` condition.
enum E { A(i32), B(D) }
struct S { e: E, k: i32 }
impl Drop for S {
    fn drop(&mut self) {
        match self.e { E::A(n) => println!("{}", n), _ => println!("{}", self.k) }
        self.e = E::A(0);
        println!("{}", -1);
    }
}
enum L { Nil, Cons(D, Box<L>) }
fn main() {
    let s = S { e: E::A(5), k: 1 };
    let t = S { e: E::B(D { id: 2 }), k: 3 };
    let l = L::Cons(D { id: 7 }, Box::new(L::Cons(D { id: 8 }, Box::new(L::Nil))));
    let mut i = 0;
    loop {
        let a = D { id: 10 + i };
        if { let b = D { id: 20 + i }; if i == 1 { break; } true } { println!("{}", 30 + i); }
        i += 1;
    }
    println!("{}", 99);
}
rustc: 20 30 10 21 11 99 7 8 3 2 -1 5 -1 -/
#guard run (structD ++ structS ++ [
  .dropImpl "S" (blk
    [.ns (mtch (fx "self" "e") [(pv "E" "A" [some "n"], pr (x "n")), (.wild, pr (fx "self" "k"))]),
     .s (.assign (.field (.var "self") "e") (vr "E" "A" [n 0])),
     .s (pr (ng 1))] none),
  .enum "L" [("Nil", []), ("Cons", [tD, .box (.named "L")])],
  main
  [.l false "s" none (.structLit "S" (.cons "e" (vr "E" "A" [n 5]) (.cons "k" (n 1) .nil))),
   .l false "t" none (.structLit "S" (.cons "e" (vr "E" "B" [D (n 2)]) (.cons "k" (n 3) .nil))),
   .l false "l" none (vr "L" "Cons" [D (n 7), .boxNew (vr "L" "Cons" [D (n 8), .boxNew (vr "L" "Nil" [])])]),
   .l true "i" none (n 0),
   .ns (.loop (blk
     [.l false "a" none (D (bin .add (n 10) (x "i"))),
      .ns (.ifOnly (bl [.l false "b" none (D (bin .add (n 20) (x "i"))),
          .ns (.ifOnly (bin .eq (x "i") (n 1)) (blk [.s .brk] none))] (some (.bool true)))
        (blk [.s (pr (bin .add (n 30) (x "i")))] none)),
      .s (opA .add "i" (n 1))] none)),
   .s (pr (n 99))]]) = done [20, 30, 10, 21, 11, 99, 7, 8, 3, 2, -1, 5, -1]

/- e28: `return` from the argument of `println!` and from the right side of `+=`; a loop
with `break` in a `while` condition.
fn f(c: bool) -> i32 {
    let a = D { id: 1 };
    println!("{}", { let b = D { id: 2 }; if c { return 3; } 4 });
    5
}
fn main() {
    println!("{}", f(true));
    println!("{}", f(false));
    let mut n = 0;
    while { let mut m = 0; loop { m += 1; if m > 2 { break; } } n < m } { n += 1; println!("{}", n); }
    let mut x = 1;
    x += { if n == 3 { return; } 1 };
    println!("{}", x);
}
rustc: 2 1 3 2 4 1 5 1 2 3 -/
#guard run (structD ++ [
  fn "f" [("c", .bool)] (.int .i32)
    [.l false "a" none (D (n 1)),
     .s (pr (bl [.l false "b" none (D (n 2)), .ns (.ifOnly (x "c") (blk [.s (.ret (n 3))] none))]
       (some (n 4))))] (some (n 5)),
  main
  [.s (pr (call "f" [.bool true])), .s (pr (call "f" [.bool false])),
   .l true "n" none (n 0),
   .ns (.whileE (bl [.l true "m" none (n 0),
       .ns (.loop (blk [.s (opA .add "m" (n 1)), .ns (.ifOnly (bin .gt (x "m") (n 2)) (blk [.s .brk] none))] none))]
       (some (bin .lt (x "n") (x "m"))))
     (blk [.s (opA .add "n" (n 1)), .s (pr (x "n"))] none)),
   .l true "x" none (n 1),
   .s (opA .add "x" (bl [.ns (.ifOnly (bin .eq (x "n") (n 3)) (blk [.s .retUnit] none))] (some (n 1)))),
   .s (pr (x "x"))]]) = done [2, 1, 3, 2, 4, 1, 5, 1, 2, 3]

/- e29: an `if` and a `match` that never finish, standing without `;` before dead code.
fn f(c: bool) -> i32 { if c { return 1; } else { return 2; } println!("{}", 3); }
fn g(k: u8) -> u8 { match k { 0 => return 5, _ => return 6 } println!("{}", 7); }
fn main() { println!("{}", f(true)); println!("{}", f(false)); println!("{}", g(0)); println!("{}", g(9)); }
rustc: 1 2 5 6 -/
#guard run [
  fn "f" [("c", .bool)] (.int .i32)
    [.ns (.ite (x "c") (blk [.s (.ret (n 1))] none) (blk [.s (.ret (n 2))] none)), .s (pr (n 3))],
  fn "g" [("k", .int .u8)] (.int .u8)
    [.ns (mtch (x "k") [(.int false 0, .ret (n 5)), (.wild, .ret (n 6))]), .s (pr (n 7))],
  main [.s (pr (call "f" [.bool true])), .s (pr (call "f" [.bool false])),
    .s (pr (call "g" [n 0])), .s (pr (call "g" [n 9]))]] = done [1, 2, 5, 6]

/-! ### Rejected, where rustc agrees or is more permissive

Each of these is rejected by the rules; the comment gives what rustc does. -/

/- n01, rustc: 5. An assignment has type `()` even if its right side never finishes, so the
body of `f` gives `()`, not `i32`.
fn f() -> i32 { let mut x = 0; x = return 5; } -/
#guard run [fn "f" [] (.int .i32) [.l true "x" none (n 0), .s (asg "x" (.ret (n 5)))],
  main [.s (pr (call "f" []))]] = none
/- n02, rustc: E0308. The value of a block is checked even after `return`.
fn f() -> i32 { return 1; true } -/
#guard run [fn "f" [] (.int .i32) [.s (.ret (n 1))] (some (.bool true)), main [.s (pr (call "f" []))]] = none
/- n03, rustc: E0308. A `break` that is never reached still makes the loop give `()`.
fn f() -> i32 { let x: i32 = loop { return 3; break; }; x } -/
#guard run [fn "f" [] (.int .i32)
    [.l false "x" (some (.int .i32)) (.loop (blk [.s (.ret (n 3)), .s .brk] none))] (some (x "x")),
  main [.s (pr (call "f" []))]] = none
/- n04, rustc: 4. A `let` without a type may not have a value that never comes.
fn f() -> i32 { let x = return 4; } -/
#guard run [fn "f" [] (.int .i32) [.l false "x" none (.ret (n 4))], main [.s (pr (call "f" []))]] = none
/- n05, rustc: 0 1 2. Types flow left to right only: `i` is `i32` here.
fn main() { for i in 0..3 { let x: u8 = i; println!("{}", x); } } -/
#guard run [main [] (some (forIn (some "i") (n 0) (n 3)
  (blk [.l false "x" (some (.int .u8)) (x "i"), .s (pr (x "x"))] none)))] = none
/- `break` and `continue` outside a loop, `return;` in a function with a result, and
`return` in an operand or in a range bound (rustc accepts the last two). -/
#guard run [main [.s .brk]] = none
#guard run [main [.s .cont]] = none
#guard run [fn "f" [] (.int .i32) [.s .retUnit] (some (n 1)), main []] = none
#guard run [main [.l false "y" none (bin .add (n 1) (bl [.s .retUnit] (some (n 2))))]] = none
#guard run [main [] (some (forIn (some "i") (n 0) (bl [.s .retUnit] (some (n 3))) (blk [] none)))] = none
/- A `break` in a `while` condition (rustc: E0590), and a pattern after `_`. -/
#guard run [main [] (some (.loop (blk [] (some (.whileE (bl [.s .brk] (some (.bool true))) (blk [] none))))))]
  = none
#guard run [enumE, main [.l false "e" none (vr "E" "A" [])]
  (some (mtch (x "e") [(.wild, bl []), (pv "E" "A" [], bl [])]))] = none
/- Not every variant is covered, an integer `match` without `_`, a literal out of range
for the scrutinee, and `match` on a `bool`. -/
#guard run [enumE, main [.l false "e" none (vr "E" "A" [])]
  (some (mtch (x "e") [(pv "E" "A" [], bl []), (pv "E" "B" [none, none], bl [])]))] = none
#guard run [main [.l false "k" none (n 1)] (some (mtch (x "k") [(.int false 1, bl [])]))] = none
#guard run [main [.l false "k" (some (.int .u8)) (n 1)]
  (some (mtch (x "k") [(.int false 256, bl []), (.wild, bl [])]))] = none
#guard run [main [] (some (mtch (.bool true) [(.wild, bl [])]))] = none

end Elab.Tests

end RustSpec
