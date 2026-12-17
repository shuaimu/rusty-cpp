import RustSpec.Spec.Basic
/-!
# Core Rust: syntax and meaning

SPEC FILE. Frozen: see "Changing the spec" in docs/milestone-1.md.

Core is Rust with everything the compiler normally works out made explicit:
every variable is a numbered slot, every read says whether it copies or moves,
every implicit deref is written out, and so is every place where an expression that
never finishes, like `return`, stands for a value of some type. Scopes are still implicit in one way: the
*meaning* of `let` is that the variable is dropped when its scope ends.

This file is the definition of what a program does.
-/
namespace RustSpec.Core
open RustSpec

/-- Which fields of an enum variant a pattern binds: `(i, x)` puts field `i` into
variable `x`. Fields that are not listed were written as `_`. -/
abbrev Binds := List (Nat × Nat)

mutual
inductive Expr
  | int (t : IntTy) (i : Int) | bool (b : Bool) | unit
  | copy (p : Place)                    -- read a `Copy` value
  | move (x : Nat)                      -- move a whole variable out
  | un (op : UnOp) (e : Expr)
  | bin (op : BinOp) (a b : Expr)
  | mkStruct (sid : Nat) (order : List Nat) (args : Args)
  | mkEnum (eid k : Nat) (args : Args)  -- a value of variant `k`
  | boxNew (e : Expr)
  | unbox (e : Expr)                    -- take the content out of a box
  | call (f : Nat) (args : Args)
  | ite (c t e : Expr)
  | letE (x : Nat) (ty : Ty) (init body : Expr)   -- `let x: ty = init; body`, where `body` is the rest of the block
  | seq (a b : Expr)                    -- `a; b`
  | assign (p : Place) (e : Expr)       -- `p = e`
  | print (e : Expr)
  | matchE (p : Place) (arms : Arms)    -- `p` holds an enum
  | loop (breaks : Bool) (body : Expr)  -- `breaks`: the body contains a `break` for it.
                                        -- Only the typing rules look at it.
  | brk | cont
  | ret (e : Expr)
  | coerce (ty : Ty) (e : Expr)         -- `e` never finishes, but stands for a `ty`
inductive Args
  | nil | cons (e : Expr) (rest : Args)
/-- The arms of a `match`. The first one that fits is taken. -/
inductive Arms
  | nil
  | wild (body : Expr)                  -- `_ => body`
  /-- Variant `k`. If `moves`, the value is taken out of its variable, and the bound fields
  move into theirs; otherwise the value stays, and the bound fields are copied. -/
  | cons (k : Nat) (moves : Bool) (bs : Binds) (body : Expr) (rest : Arms)
end
deriving instance Repr for Expr, Args, Arms

structure StructDef where
  fields : List Ty
  /-- Body of `fn drop(&mut self)`; `self` is slot 0. -/
  dropImpl : Option Expr
deriving Repr

structure FnDef where
  params : List Ty
  ret : Ty
  body : Expr
deriving Repr

structure Program where
  structs : List StructDef
  /-- For each enum, the field types of its variants. -/
  enums : List (List (List Ty))
  fns : List FnDef
  main : Nat
deriving Repr

/-! ## Meaning -/

/-- Read a `Copy` value. -/
def readCopy (p : Place) : M Env Val := do
  match (← M.get) p.slot with
  | .live v => match v.read p.path with
    | some w => if w.isCopy then pure w else M.stuck
    | none => M.stuck
  | _ => M.stuck

/-- Move a whole variable out; it is unusable until assigned again. -/
def takeSlot (x : Nat) : M Env Val := do
  let ρ ← M.get
  match ρ x with
  | .live v => M.put (ρ.set x .moved); pure v
  | _ => M.stuck

/-- Declare a variable. -/
def declare (x : Nat) (v : Val) : M Env Unit := do
  let ρ ← M.get
  match ρ x with
  | .absent => M.put (ρ.set x (.live v))
  | _ => M.stuck

/-- End of a variable's scope: drop it unless it was moved out. -/
def endScope (H : Handlers) (x : Nat) : M Env Unit := do
  let ρ ← M.get
  match ρ x with
  | .live v => M.put (ρ.set x .absent); M.lift (H.drop v)
  | .moved => M.put (ρ.set x .absent)
  | .absent => M.stuck

/-- `p = v`, with `v` already evaluated: drop what `p` holds, if anything, then
store `v`. Assigning to a moved-out variable drops nothing. Such a variable can only
be assigned as a whole, not one field of it. The drop cannot touch this function's
variables, so the second `M.get` sees the same ones as the first. -/
def assignTo (H : Handlers) (p : Place) (v : Val) : M Env Unit := do
  match (← M.get) p.slot, p.path with
  | .moved, [] => M.put ((← M.get).set p.slot (.live v))
  | .live old, path => match old.read path with
    | some w => do
      M.lift (H.drop w)
      match old.write path v with
      | some new => M.put ((← M.get).set p.slot (.live new))
      | none => M.stuck
    | none => M.stuck
  | _, _ => M.stuck

/-! ### `match` -/

/-- The enum value in place `p`: its variant and fields. -/
def variantAt (p : Place) : M Env (Nat × List Val) := do
  match (← M.get) p.slot with
  | .live v => match v.read p.path with
    | some (.enum _ k fs) => pure (k, fs)
    | _ => M.stuck
  | _ => M.stuck

/-- Fill the variables of a pattern. `decl` declares a variable. -/
def bindFields (decl : Nat → Val → M Env Unit) (moves : Bool) (fs : List Val) :
    Binds → M Env Unit
  | [] => pure ()
  | (i, x) :: bs => match fs[i]? with
    | some v => if moves || v.isCopy then do decl x v; bindFields decl moves fs bs else M.stuck
    | none => M.stuck

/-- Does the pattern bind every field that needs dropping? -/
def takesAll (fs : List Val) (bs : Binds) : Bool :=
  (List.range fs.length).all fun i =>
    bs.any (·.1 == i) || (fs[i]?.map Val.needsDrop) != some true

/-- Enter an arm whose pattern fits. An arm that moves takes the whole variable apart, so
it has to bind every field that needs dropping, and each field once. -/
def openArm (decl : Nat → Val → M Env Unit) (p : Place) (fs : List Val) (moves : Bool)
    (bs : Binds) : M Env Unit :=
  if moves then
    if p.path.isEmpty && takesAll fs bs && (bs.map (·.1)).Nodup then do
      let _ ← takeSlot p.slot
      bindFields decl moves fs bs
    else M.stuck
  else bindFields decl moves fs bs

/-- End an arm: its variables are dropped, the last one first. -/
def closeArm (endVar : Nat → M Env Unit) : Binds → M Env Unit
  | [] => pure ()
  | (_, x) :: bs => do closeArm endVar bs; endVar x

/-! ### Expressions

`break`, `continue` and `return` leave through `M.ensure`, which ends the scopes on the
way. They may not leave an operand, an argument or a field initializer (`M.noExit`). -/

mutual
def eval (H : Handlers) : Expr → M Env Val
  | .int t i => pure (.int t i)
  | .bool b => pure (.bool b)
  | .unit => pure .unit
  | .copy p => readCopy p
  | .move x => takeSlot x
  | .un op e => do evalUn op (← eval H e)
  | .bin op a b => do
      let v ← M.noExit (eval H a)
      let w ← M.noExit (eval H b)
      evalBin op v w
  | .mkStruct sid order args => do buildStruct sid order (← evalArgs H args)
  | .mkEnum eid k args => do pure (.enum eid k (← evalArgs H args))
  | .boxNew e => do pure (.box (← eval H e))
  | .unbox e => do unbox (← eval H e)
  | .call f args => do
      let vs ← evalArgs H args
      M.lift (H.call f vs)
  | .ite c t e => do
      match ← eval H c with
      | .bool true => eval H t
      | .bool false => eval H e
      | _ => M.stuck
  | .letE x _ init body => do
      declare x (← eval H init)
      M.ensure (eval H body) (endScope H x)
  | .seq a b => do
      let v ← eval H a
      M.lift (H.drop v)
      eval H b
  | .assign p e => do
      let v ← eval H e
      assignTo H p v
      pure .unit
  | .print e => do
      printVal (← eval H e)
      pure .unit
  | .matchE p arms => do
      let (k, fs) ← variantAt p
      evalArms H p k fs arms
  | .loop _ body => do
      M.rounds (do expectUnit (← eval H body)) H.rounds
      pure .unit
  | .brk => M.exit .brk
  | .cont => M.exit .cont
  | .ret e => do M.exit (.ret (← eval H e))
  | .coerce _ e => do let _ ← eval H e; M.stuck
def evalArgs (H : Handlers) : Args → M Env (List Val)
  | .nil => pure []
  | .cons e rest => do
      let v ← M.noExit (eval H e)
      let vs ← evalArgs H rest
      pure (v :: vs)
/-- Run the first arm that fits variant `k` with fields `fs`, found in place `p`. -/
def evalArms (H : Handlers) (p : Place) (k : Nat) (fs : List Val) : Arms → M Env Val
  | .nil => M.stuck
  | .wild body => eval H body
  | .cons k' moves bs body rest =>
      if k' = k then do
        openArm declare p fs moves bs
        M.ensure (eval H body) (closeArm (endScope H) bs)
      else evalArms H p k fs rest
end

/-- Drop the parameters, last one first. -/
def endParams (H : Handlers) : Nat → M Env Unit
  | 0 => pure ()
  | n + 1 => do endScope H n; endParams H n

def runFn (H : Handlers) (d : FnDef) (vs : List Val) : Trace → Res Val :=
  if vs.length = d.params.length then
    M.runIn (M.ensure (M.catchReturn (eval H d.body)) (endParams H d.params.length))
      (Env.ofArgs vs)
  else fun _ => .stuck

/-- Run a `Drop` impl on `self` and return what `self` is afterwards. `self`
itself is not dropped again at the end: the drop glue continues with its
fields. -/
def runDropImpl (H : Handlers) (body : Expr) (self : Val) : Trace → Res Val :=
  M.runIn (do
    let r ← M.catchReturn (eval H body)
    M.lift (H.drop r)
    takeSlot 0) (Env.ofArgs [self])

def handlers (P : Program) : Nat → Handlers
  | 0 => .outOfFuel
  | n + 1 =>
    let H := handlers P n
    { call := fun f vs => match P.fns[f]? with
        | some d => runFn H d vs
        | none => fun _ => .stuck
      drop := dropGlue H fun sid =>
        (P.structs[sid]?.bind (·.dropImpl)).map (runDropImpl H)
      rounds := n + 1 }

/-- Run a program with a given amount of fuel. -/
def run (n : Nat) (P : Program) : Obs := ((handlers P n).call P.main [] []).obs

end RustSpec.Core
