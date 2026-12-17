import RustSpec.Spec.Core
/-!
# Drops: Core with every drop written out

SPEC FILE. Frozen: see "Changing the spec" in docs/milestone-1.md.

Nothing is dropped implicitly here. The interpreter acts as a sanitizer: it gets
`stuck` when a program drops something twice, uses something dropped, or forgets
a value that needed dropping (scope end, overwriting). So a lowering that loses
or repeats a drop cannot satisfy the correctness theorem.

Whether a variable still holds its value may only be known at run time, so each
variable also has a boolean drop flag, which the program sets and tests itself.
-/
namespace RustSpec.Drops
open RustSpec

mutual
inductive Expr
  | int (t : IntTy) (i : Int) | bool (b : Bool) | unit
  | copy (p : Place) | move (x : Nat)
  | un (op : UnOp) (e : Expr) | bin (op : BinOp) (a b : Expr)
  | mkStruct (sid : Nat) (order : List Nat) (args : Args)
  | mkEnum (eid k : Nat) (args : Args)
  | boxNew (e : Expr) | unbox (e : Expr)
  | call (f : Nat) (args : Args)
  | ite (c t e : Expr)
  | letE (x : Nat) (init body : Expr)   -- at the end, `x` may hold nothing that needs dropping
  | seq (a b : Expr)                    -- `a` must give `()`
  | after (e c : Expr)                  -- the value of `e`, returned after running `c`
  | store (p : Place) (e : Expr)        -- overwrite, dropping nothing
  | drop (p : Place)                    -- drop what `p` holds now
  | discard (e : Expr)                  -- evaluate and drop the result
  | setFlag (x : Nat) (b : Bool)
  | ifFlag (x : Nat) (e : Expr)         -- run `e`, which gives `()`, if the flag of `x` is set
  | print (e : Expr)
  | matchE (p : Place) (arms : Arms)
  | loop (body : Expr)
  | brk | cont | ret (e : Expr)         -- every scope this leaves must have been cleaned up
inductive Args
  | nil | cons (e : Expr) (rest : Args)
inductive Arms
  | nil | wild (body : Expr)
  | cons (k : Nat) (moves : Bool) (bs : Core.Binds) (body : Expr) (rest : Arms)
end
deriving instance Repr for Expr, Args, Arms

structure FnDef where
  nparams : Nat
  body : Expr
deriving Repr

structure Program where
  /-- The `Drop` impl of each struct: takes `self`, returns it afterwards. -/
  dropImpls : List (Option FnDef)
  fns : List FnDef
  main : Nat
deriving Repr

/-! ## Meaning -/

structure Frame where
  env : Env
  flags : Nat → Bool

def onEnv (m : M Env α) : M Frame α := fun fr tr =>
  match m fr.env tr with
  | .ok (a, ρ) tr' => .ok (a, { fr with env := ρ }) tr'
  | .exit x ρ tr' => .exit x { fr with env := ρ } tr'
  | .panic tr' => .panic tr'
  | .timeout tr' => .timeout tr'
  | .stuck => .stuck

def setFlag (x : Nat) (b : Bool) : M Frame Unit := do
  let fr ← M.get
  M.put { fr with flags := fun y => if y = x then b else fr.flags y }

/-- End of a scope: there must be nothing left to drop. -/
def endClean (x : Nat) : M Env Unit := do
  let ρ ← M.get
  match ρ x with
  | .live v => if v.needsDrop then M.stuck else M.put (ρ.set x .absent)
  | .moved => M.put (ρ.set x .absent)
  | .absent => M.stuck

/-- Overwrite. What was there must not need dropping. -/
def storeAt (p : Place) (v : Val) : M Env Unit := do
  let ρ ← M.get
  match ρ p.slot, p.path with
  | .moved, [] => M.put (ρ.set p.slot (.live v))
  | .live old, path => match old.read path, old.write path v with
    | some w, some new => if w.needsDrop then M.stuck else M.put (ρ.set p.slot (.live new))
    | _, _ => M.stuck
  | _, _ => M.stuck

/-- Drop in place, leaving a hole (or a moved-out variable) behind. -/
def dropAt (H : Handlers) (p : Place) : M Env Unit := do
  let ρ ← M.get
  match ρ p.slot, p.path with
  | .live v, [] => M.put (ρ.set p.slot .moved); M.lift (H.drop v)
  | .live old, path => match old.read path, old.write path .hole with
    | some w, some new => M.put (ρ.set p.slot (.live new)); M.lift (H.drop w)
    | _, _ => M.stuck
  | _, _ => M.stuck

mutual
def eval (H : Handlers) : Expr → M Frame Val
  | .int t i => pure (.int t i)
  | .bool b => pure (.bool b)
  | .unit => pure .unit
  | .copy p => onEnv (Core.readCopy p)
  | .move x => onEnv (Core.takeSlot x)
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
  | .letE x init body => do
      let v ← eval H init
      onEnv (Core.declare x v)
      M.ensure (eval H body) (onEnv (endClean x))
  | .seq a b => do expectUnit (← eval H a); eval H b
  | .after e c => do
      let v ← eval H e
      expectUnit (← M.noExit (eval H c))
      pure v
  | .store p e => do
      let v ← eval H e
      onEnv (storeAt p v)
      pure .unit
  | .drop p => do onEnv (dropAt H p); pure .unit
  | .discard e => do
      let v ← eval H e
      M.lift (H.drop v)
      pure .unit
  | .setFlag x b => do setFlag x b; pure .unit
  | .ifFlag x e => do
      if (← M.get).flags x then
        expectUnit (← eval H e)
        pure .unit
      else pure .unit
  | .print e => do
      printVal (← eval H e)
      pure .unit
  | .matchE p arms => do
      let (k, fs) ← onEnv (Core.variantAt p)
      evalArms H p k fs arms
  | .loop body => do
      M.rounds (do expectUnit (← eval H body)) H.rounds
      pure .unit
  | .brk => M.exit .brk
  | .cont => M.exit .cont
  | .ret e => do M.exit (.ret (← eval H e))
def evalArgs (H : Handlers) : Args → M Frame (List Val)
  | .nil => pure []
  | .cons e rest => do
      let v ← M.noExit (eval H e)
      let vs ← evalArgs H rest
      pure (v :: vs)
def evalArms (H : Handlers) (p : Place) (k : Nat) (fs : List Val) : Arms → M Frame Val
  | .nil => M.stuck
  | .wild body => eval H body
  | .cons k' moves bs body rest =>
      if k' = k then do
        onEnv (Core.openArm Core.declare p fs moves bs)
        M.ensure (eval H body) (onEnv (Core.closeArm endClean bs))
      else evalArms H p k fs rest
end

def endParams : Nat → M Env Unit
  | 0 => pure ()
  | n + 1 => do endClean n; endParams n

/-- Run a function. Every drop flag starts as `false`, also those of the parameters:
the lowered body sets them itself. -/
def runFn (H : Handlers) (d : FnDef) (vs : List Val) : Trace → Res Val :=
  if vs.length = d.nparams then
    M.runIn (M.ensure (M.catchReturn (eval H d.body)) (onEnv (endParams d.nparams)))
      ⟨Env.ofArgs vs, fun _ => false⟩
  else fun _ => .stuck

def handlers (P : Program) : Nat → Handlers
  | 0 => .outOfFuel
  | n + 1 =>
    let H := handlers P n
    { call := fun f vs => match P.fns[f]? with
        | some d => runFn H d vs
        | none => fun _ => .stuck
      drop := dropGlue H fun sid =>
        (P.dropImpls[sid]?.join).map fun d self => runFn H d [self]
      rounds := n + 1 }

def run (n : Nat) (P : Program) : Obs := ((handlers P n).call P.main [] []).obs

end RustSpec.Drops
