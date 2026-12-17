import RustSpec.Spec.Drops
/-!
# Flat: one operation per statement

SPEC FILE. Frozen: see "Changing the spec" in docs/milestone-1.md.

Expressions are gone: every intermediate result has its own variable, so the
order of evaluation is simply the order of the statements. This is the output of
the compiler. It keeps the sanitizer behaviour of `Drops`.

Loops, `match` and early exits stay structured. A variable may be declared again, for
example in the next round of a loop, but only if that loses nothing that needs dropping.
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
  | mkEnum (eid k : Nat) (args : List Operand)
  | boxNew (o : Operand) | unbox (o : Operand)
deriving Repr

mutual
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
  | matchS (p : Place) (arms : Arms)
  | loop (body : Stmt)
  | brk | cont | ret (o : Operand)
inductive Arms
  | nil | wild (body : Stmt)
  | cons (k : Nat) (moves : Bool) (bs : Core.Binds) (body : Stmt) (rest : Arms)
end
deriving instance Repr for Stmt, Arms

/-! The variables a function can touch are those below its `bound`. It is computed
here, not stated by the compiler, because the leak check at the end depends on it. -/

def Operand.bound : Operand → Nat
  | .copy p => p.slot + 1
  | .move x => x + 1
  | _ => 0

def Rvalue.bound : Rvalue → Nat
  | .use o | .un _ o | .boxNew o | .unbox o => o.bound
  | .bin _ a b => max a.bound b.bound
  | .mkStruct _ _ args | .mkEnum _ _ args => args.foldr (fun o n => max o.bound n) 0

mutual
def Stmt.bound : Stmt → Nat
  | .skip | .setFlag _ _ | .brk | .cont => 0
  | .seq a b => max a.bound b.bound
  | .letS x r => max (x + 1) r.bound
  | .call x _ args => max (x + 1) (args.foldr (fun o n => max o.bound n) 0)
  | .dead x => x + 1
  | .store p o => max (p.slot + 1) o.bound
  | .drop p => p.slot + 1
  | .ifFlag _ s => s.bound
  | .ite c t e => max c.bound (max t.bound e.bound)
  | .print o | .ret o => o.bound
  | .matchS p arms => max (p.slot + 1) arms.bound
  | .loop body => body.bound
def Arms.bound : Arms → Nat
  | .nil => 0
  | .wild body => body.bound
  | .cons _ _ bs body rest =>
      max (bs.foldr (fun b n => max (b.2 + 1) n) 0) (max body.bound rest.bound)
end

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
  | .mkEnum eid k args => do pure (.enum eid k (← operands args))
  | .boxNew o => do pure (.box (← operand o))
  | .unbox o => do unbox (← operand o)

/-- Declare a variable, which may have been declared before. What it held then must not
need dropping. -/
def declare (x : Nat) (v : Val) : M Env Unit := do
  let ρ ← M.get
  match ρ x with
  | .live old => if old.needsDrop then M.stuck else M.put (ρ.set x (.live v))
  | _ => M.put (ρ.set x (.live v))

mutual
def exec (H : Handlers) : Stmt → M Frame Unit
  | .skip => pure ()
  | .seq a b => do exec H a; exec H b
  | .letS x r => onEnv do declare x (← rvalue r)
  | .call x f args => do
      let vs ← onEnv (operands args)
      let v ← M.lift (H.call f vs)
      onEnv (declare x v)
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
  | .matchS p arms => do
      let (k, fs) ← onEnv (Core.variantAt p)
      execArms H p k fs arms
  | .loop body => M.rounds (exec H body) H.rounds
  | .brk => M.exit .brk
  | .cont => M.exit .cont
  | .ret o => do M.exit (.ret (← onEnv (operand o)))
def execArms (H : Handlers) (p : Place) (k : Nat) (fs : List Val) : Arms → M Frame Unit
  | .nil => M.stuck
  | .wild body => exec H body
  | .cons k' moves bs body rest =>
      if k' = k then do
        onEnv (Core.openArm declare p fs moves bs)
        exec H body
      else execArms H p k fs rest
end

/-- On return, no variable may hold anything that still needs dropping. -/
def allClean : Nat → M Env Unit
  | 0 => pure ()
  | n + 1 => do
      match (← M.get) n with
      | .live v => if v.needsDrop then M.stuck else allClean n
      | _ => allClean n

def runFn (H : Handlers) (d : FnDef) (vs : List Val) : Trace → Res Val :=
  if vs.length = d.nparams then
    M.runIn (M.ensure
      (M.catchReturn do exec H d.body; onEnv (operand d.ret))
      (onEnv (allClean d.bound))) ⟨Env.ofArgs vs, fun _ => false⟩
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

end RustSpec.Flat
