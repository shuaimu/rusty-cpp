import RustSpec.Spec.Drops
/-!
# Flat: one operation per statement

SPEC FILE. Frozen: see docs/milestone-1.md, "Changing the spec".

Expressions are gone: every intermediate result has its own variable, so the
order of evaluation is simply the order of the statements. This is the output of
milestone 1. It keeps the sanitizer behaviour of `Drops`.
-/
namespace RustSpec.Flat
open RustSpec

inductive Operand
  | int (t : IntTy) (i : Int) | bool (b : Bool) | unit
  | copy (p : Place) | move (x : Nat)
deriving Repr

inductive Rvalue
  | use (o : Operand)
  | un (op : UnOp) (o : Operand) | bin (op : BinOp) (a b : Operand)
  | mkStruct (sid : Nat) (order : List Nat) (args : List Operand)
  | boxNew (o : Operand)
deriving Repr

inductive Stmt
  | skip
  | seq (a b : Stmt)
  | letS (x : Nat) (r : Rvalue)                          -- declare `x`
  | call (x : Nat) (f : Nat) (args : List Operand)       -- declare `x` with the result
  | dead (x : Nat)                                       -- the scope of `x` ends
  | store (p : Place) (o : Operand)
  | drop (p : Place)
  | setFlag (x : Nat) (b : Bool)
  | ifFlag (x : Nat) (s : Stmt)
  | ite (c : Operand) (t e : Stmt)
  | print (o : Operand)
deriving Repr

/-! The variables a function can touch are those below its `bound`. It is computed
here, not stated by the compiler, because the leak check at the end depends on it. -/

def Operand.bound : Operand → Nat
  | .copy p => p.slot + 1
  | .move x => x + 1
  | _ => 0

def Rvalue.bound : Rvalue → Nat
  | .use o | .un _ o | .boxNew o => o.bound
  | .bin _ a b => max a.bound b.bound
  | .mkStruct _ _ args => args.foldr (fun o n => max o.bound n) 0

def Stmt.bound : Stmt → Nat
  | .skip | .setFlag _ _ => 0
  | .seq a b => max a.bound b.bound
  | .letS x r => max (x + 1) r.bound
  | .call x _ args => max (x + 1) (args.foldr (fun o n => max o.bound n) 0)
  | .dead x => x + 1
  | .store p o => max (p.slot + 1) o.bound
  | .drop p => p.slot + 1
  | .ifFlag _ s => s.bound
  | .ite c t e => max c.bound (max t.bound e.bound)
  | .print o => o.bound

structure FnDef where
  nparams : Nat
  body : Stmt
  ret : Operand
deriving Repr

def FnDef.bound (d : FnDef) : Nat := max d.nparams (max d.body.bound d.ret.bound)

structure Program where
  dropImpls : List (Option FnDef)
  fns : List FnDef
  main : Nat
deriving Repr

/-! ## Meaning -/

open RustSpec.Drops (Frame onEnv)

def operand : Operand → M Env Val
  | .int t i => pure (.int t i)
  | .bool b => pure (.bool b)
  | .unit => pure .unit
  | .copy p => Core.readCopy p
  | .move x => Core.takeSlot x

def operands : List Operand → M Env (List Val)
  | [] => pure []
  | o :: os => do
      let v ← operand o
      let vs ← operands os
      pure (v :: vs)

def rvalue : Rvalue → M Env Val
  | .use o => operand o
  | .un op o => do evalUn op (← operand o)
  | .bin op a b => do
      let v ← operand a
      let w ← operand b
      evalBin op v w
  | .mkStruct sid order args => do buildStruct sid order (← operands args)
  | .boxNew o => do pure (.box (← operand o))

def exec (H : Handlers) : Stmt → M Frame Unit
  | .skip => pure ()
  | .seq a b => do exec H a; exec H b
  | .letS x r => onEnv do Core.declare x (← rvalue r)
  | .call x f args => do
      let vs ← onEnv (operands args)
      let v ← M.lift (H.call f vs)
      onEnv (Core.declare x v)
  | .dead x => onEnv (Drops.endClean x)
  | .store p o => onEnv do Drops.storeAt p (← operand o)
  | .drop p => onEnv (Drops.dropAt H p)
  | .setFlag x b => Drops.setFlag x b
  | .ifFlag x s => do if (← M.get).flags x then exec H s else pure ()
  | .ite c t e => do
      match ← onEnv (operand c) with
      | .bool true => exec H t
      | .bool false => exec H e
      | _ => M.stuck
  | .print o => do printVal (← onEnv (operand o))

/-- On return, no variable may hold anything that still needs dropping. -/
def allClean : Nat → M Env Unit
  | 0 => pure ()
  | n + 1 => do
      match (← M.get) n with
      | .live v => if v.needsDrop then M.stuck else allClean n
      | _ => allClean n

def runFn (H : Handlers) (d : FnDef) (vs : List Val) : Trace → Res Val :=
  if vs.length = d.nparams then
    M.runIn (do
      exec H d.body
      let r ← onEnv (operand d.ret)
      onEnv (allClean d.bound)
      pure r) ⟨Env.ofArgs vs, fun _ => false⟩
  else fun _ => .stuck

def handlers (P : Program) : Nat → Handlers
  | 0 => .outOfFuel
  | n + 1 =>
    let H := handlers P n
    { call := fun f vs => match P.fns[f]? with
        | some d => runFn H d vs
        | none => fun _ => .stuck
      drop := dropGlue H fun sid =>
        (P.dropImpls[sid]?.join).map fun d self => runFn H d [self] }

def run (n : Nat) (P : Program) : Obs := ((handlers P n).call P.main [] []).obs

end RustSpec.Flat
