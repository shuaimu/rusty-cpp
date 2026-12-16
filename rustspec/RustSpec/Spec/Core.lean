import RustSpec.Spec.Basic
/-!
# Core Rust: syntax and meaning

SPEC FILE. Frozen: see docs/milestone-1.md, "Changing the spec".

Core is Rust with everything the compiler normally works out made explicit:
every variable is a numbered slot, every read says whether it copies or moves,
every implicit deref is written out. Scopes are still implicit in one way: the
*meaning* of `let` is that the variable is dropped when its scope ends.

This file is the definition of what a program does.
-/
namespace RustSpec.Core
open RustSpec

mutual
inductive Expr
  | int (t : IntTy) (i : Int) | bool (b : Bool) | unit
  | copy (p : Place)                    -- read a `Copy` value
  | move (x : Nat)                      -- move a whole variable out
  | un (op : UnOp) (e : Expr)
  | bin (op : BinOp) (a b : Expr)
  | mkStruct (sid : Nat) (order : List Nat) (args : Args)
  | boxNew (e : Expr)
  | call (f : Nat) (args : Args)
  | ite (c t e : Expr)
  | letE (x : Nat) (ty : Ty) (init body : Expr)   -- `let x: ty = init; body`, where `body` is the rest of the block
  | seq (a b : Expr)                    -- `a; b`
  | assign (p : Place) (e : Expr)       -- `p = e`
  | print (e : Expr)
inductive Args
  | nil | cons (e : Expr) (rest : Args)
end
deriving instance Repr for Expr, Args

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

mutual
def eval (H : Handlers) : Expr → M Env Val
  | .int t i => pure (.int t i)
  | .bool b => pure (.bool b)
  | .unit => pure .unit
  | .copy p => readCopy p
  | .move x => takeSlot x
  | .un op e => do evalUn op (← eval H e)
  | .bin op a b => do
      let v ← eval H a
      let w ← eval H b
      evalBin op v w
  | .mkStruct sid order args => do buildStruct sid order (← evalArgs H args)
  | .boxNew e => do pure (.box (← eval H e))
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
      let r ← eval H body
      endScope H x
      pure r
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
def evalArgs (H : Handlers) : Args → M Env (List Val)
  | .nil => pure []
  | .cons e rest => do
      let v ← eval H e
      let vs ← evalArgs H rest
      pure (v :: vs)
end

/-- Drop the parameters, last one first. -/
def endParams (H : Handlers) : Nat → M Env Unit
  | 0 => pure ()
  | n + 1 => do endScope H n; endParams H n

def runFn (H : Handlers) (d : FnDef) (vs : List Val) : Trace → Res Val :=
  if vs.length = d.params.length then
    M.runIn (do let r ← eval H d.body; endParams H d.params.length; pure r) (Env.ofArgs vs)
  else fun _ => .stuck

/-- Run a `Drop` impl on `self` and return what `self` is afterwards. `self`
itself is not dropped again at the end: the drop glue continues with its
fields. -/
def runDropImpl (H : Handlers) (body : Expr) (self : Val) : Trace → Res Val :=
  M.runIn (do
    let r ← eval H body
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
        (P.structs[sid]?.bind (·.dropImpl)).map (runDropImpl H) }

/-- Run a program with a given amount of fuel. -/
def run (n : Nat) (P : Program) : Obs := ((handlers P n).call P.main [] []).obs

end RustSpec.Core
