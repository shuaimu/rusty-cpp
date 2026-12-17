/-!
# Shared definitions: types, values, outcomes

SPEC FILE. Frozen: see "Changing the spec" in docs/milestone-1.md.

All the languages of milestone 1 (Core, Drops, Flat) share these values, the
same trace of printed events, and the same fuel discipline.

**Fuel** makes every run finish, so that a program that never ends still has a
meaning. It limits how deeply calls and drops *nest*, not how many there are: a
hundred calls in a row need no more fuel than one. A program that recurses
or loops forever runs out at every fuel; any other program finishes at some fuel. A loop may go around
at most as many times as there is fuel where it runs. All languages use fuel at the same
points, which is what lets the correctness theorems say "same
fuel, same observation".

## How to read the Lean in these files

| Notation | Meaning |
|---|---|
| `inductive T | a | b (n : Nat)` | a type with two kinds of value, like a Rust `enum` |
| `.int t i` | the case `int` of whatever type is expected here |
| `⟨x, []⟩` | a structure with its fields in order, here `{ slot := x, path := [] }` |
| `xs[i]?` | the `i`-th element, or `none` if there is none |
| `(·.name = s)` | the function `fun d => d.name = s` |
| `let v ← m` in a `do` block | run `m` and call its result `v`; stop here if it fails |
| `a <|> b` | `a` if it is `some`, else `b` |
| `f x y` | the call `f(x, y)` |

A rule such as `| boxNew : A → B → C` reads "if `A` and `B` hold, then `C` holds". A name
that a rule does not introduce, like `Γ` or `T`, stands for anything: the rule holds for
every choice of it.
-/
namespace RustSpec

/-! ## Types -/

inductive IntTy | u8 | i32 | i64 | u64
deriving Repr, DecidableEq, Inhabited

namespace IntTy
def min : IntTy → Int
  | u8 => 0 | i32 => -(2^31) | i64 => -(2^63) | u64 => 0
def max : IntTy → Int
  | u8 => 2^8 - 1 | i32 => 2^31 - 1 | i64 => 2^63 - 1 | u64 => 2^64 - 1
def signed : IntTy → Bool
  | i32 | i64 => true | u8 | u64 => false
def inRange (t : IntTy) (i : Int) : Bool := t.min ≤ i && i ≤ t.max
end IntTy

/-- Types. A struct or enum is named by its index in the program's list of them.
`never` is Rust's `!`, the type of an expression that does not finish normally, such as
`return`. It has no values. -/
inductive Ty
  | int (t : IntTy) | bool | unit
  | struct (sid : Nat) | enum (eid : Nat)
  | box (t : Ty)
  | never
deriving Repr, DecidableEq, Inhabited

/-- `Copy` types: reading them leaves the source usable. Everything else moves. -/
def Ty.isCopy : Ty → Bool
  | .int _ | .bool | .unit => true
  | .struct _ | .enum _ | .box _ | .never => false

/-! ## Values -/

/-- Values. `hole` marks storage whose content was already dropped. Core never
creates one; in the later languages, touching one is an error (`stuck`). -/
inductive Val
  | int (t : IntTy) (i : Int)
  | bool (b : Bool)
  | unit
  | struct (sid : Nat) (fields : List Val)
  | enum (eid : Nat) (variant : Nat) (fields : List Val)
  | box (v : Val)
  | hole
deriving Repr, BEq, Inhabited

/-- Does forgetting this value without dropping it leak something? -/
def Val.needsDrop : Val → Bool
  | .struct _ _ | .enum _ _ _ | .box _ => true
  | _ => false

def Val.isCopy : Val → Bool
  | .int _ _ | .bool _ | .unit => true
  | _ => false

/-- The state of one local variable. -/
inductive Slot
  | absent            -- not declared (or its scope has ended)
  | moved             -- declared, but holds no value: moved out or dropped
  | live (v : Val)
deriving Repr, Inhabited

abbrev Env := Nat → Slot
def Env.empty : Env := fun _ => .absent
def Env.set (ρ : Env) (x : Nat) (s : Slot) : Env := fun y => if y = x then s else ρ y
/-- The frame of a fresh call: argument `i` is in slot `i`. -/
def Env.ofArgs (vs : List Val) : Env := fun x =>
  match vs[x]? with | some v => .live v | none => .absent

/-! ## Observations -/

/-- What `println!("{}", e)` prints. -/
inductive Event | int (i : Int) | bool (b : Bool)
deriving Repr, DecidableEq

/-- Printed events, **newest first**: `[.int 3, .int 2, .int 1]` means that the program
printed 1, then 2, then 3. -/
abbrev Trace := List Event

/-- What a whole program run shows to the outside. A panic aborts
(`-C panic=abort`): nothing is dropped after it. `stuck` is undefined behaviour:
use after move, double drop, leak. The theorems say it never happens. -/
inductive Obs
  | done (tr : Trace) | panic (tr : Trace) | timeout (tr : Trace) | stuck
deriving Repr, DecidableEq

/-! ## Computations -/

inductive Res (α : Type) where
  | ok (a : α) (tr : Trace)
  | panic (tr : Trace)
  | timeout (tr : Trace)
  | stuck
deriving Repr

def Res.obs : Res α → Obs
  | .ok _ tr => .done tr | .panic tr => .panic tr
  | .timeout tr => .timeout tr | .stuck => .stuck

/-- The ways to leave a piece of code early without ending the program. -/
inductive Exit
  | brk | cont
  | ret (v : Val)
deriving Repr, Inhabited

/-- What running a piece of code inside a function gives. Unlike a panic, an `exit` keeps
the frame `s`, because the scopes it leaves still have to drop their variables. -/
inductive Out (σ α : Type) where
  | ok (r : α × σ) (tr : Trace)
  | exit (x : Exit) (s : σ) (tr : Trace)
  | panic (tr : Trace)
  | timeout (tr : Trace)
  | stuck

/-- A computation over a frame of type `σ` that can print, panic, run out of
fuel, get stuck, or be left early. -/
def M (σ α : Type) := σ → Trace → Out σ α

namespace M
def pure (a : α) : M σ α := fun s tr => .ok (a, s) tr
/-- First `m`, then `f` with its result. Anything but a normal result skips `f`. -/
def bind (m : M σ α) (f : α → M σ β) : M σ β := fun s tr =>
  match m s tr with
  | .ok (a, s') tr' => f a s' tr'
  | .exit x s' tr' => .exit x s' tr'
  | .panic tr' => .panic tr'
  | .timeout tr' => .timeout tr'
  | .stuck => .stuck
instance : Monad (M σ) where pure := pure; bind := bind

def stuck : M σ α := fun _ _ => .stuck
def panic : M σ α := fun _ tr => .panic tr
def timeout : M σ α := fun _ tr => .timeout tr
def exit (x : Exit) : M σ α := fun s tr => .exit x s tr
def get : M σ σ := fun s tr => .ok (s, s) tr
def put (s : σ) : M σ Unit := fun _ tr => .ok ((), s) tr
def emit (e : Event) : M σ Unit := fun s tr => .ok ((), s) (e :: tr)
/-- Run something that has no access to this frame (a call, a drop). -/
def lift (f : Trace → Res α) : M σ α := fun s tr =>
  match f tr with
  | .ok a tr' => .ok (a, s) tr'
  | .panic tr' => .panic tr'
  | .timeout tr' => .timeout tr'
  | .stuck => .stuck
/-- Run in a fresh frame and forget it. No exit may be left over. -/
def runIn (m : M σ α) (s : σ) : Trace → Res α := fun tr =>
  match m s tr with
  | .ok (a, _) tr' => .ok a tr'
  | .exit _ _ _ => .stuck
  | .panic tr' => .panic tr'
  | .timeout tr' => .timeout tr'
  | .stuck => .stuck

/-- Run `m`, then `cleanup`, also if `m` is left early (and then go on leaving). This is
how the end of a scope works. -/
def ensure (m : M σ α) (cleanup : M σ Unit) : M σ α := fun s tr =>
  match m s tr with
  | .ok (a, s') tr' => (bind cleanup fun _ => pure a) s' tr'
  | .exit x s' tr' => (bind cleanup fun _ => exit x) s' tr'
  | r => r

/-- A function body: `return v` gives the result `v`. -/
def catchReturn (m : M σ Val) : M σ Val := fun s tr =>
  match m s tr with
  | .exit (.ret v) s' tr' => .ok (v, s') tr'
  | r => r

/-- Code that may not be left early, because other values that are already computed are
waiting for it, as in `f(a, return)`. The typing rules exclude such programs. -/
def noExit (m : M σ α) : M σ α := fun s tr =>
  match m s tr with
  | .exit _ _ _ => .stuck
  | r => r

/-- Run `body` again and again, until it breaks out, at most `n` times. -/
def rounds (body : M σ Unit) : Nat → M σ Unit
  | 0 => timeout
  | n + 1 => fun s tr => match body s tr with
    | .ok (_, s') tr' | .exit .cont s' tr' => rounds body n s' tr'
    | .exit .brk s' tr' => .ok ((), s') tr'
    | r => r
end M

/-! ## Operators -/

inductive UnOp | neg | not
deriving Repr, DecidableEq
inductive BinOp | add | sub | mul | div | rem | eq | ne | lt | le | gt | ge
deriving Repr, DecidableEq

def BinOp.isArith : BinOp → Bool
  | .add | .sub | .mul | .div | .rem => true
  | _ => false

/-- An arithmetic result, or the overflow panic (`-C overflow-checks=on`). -/
def checked (t : IntTy) (i : Int) : M σ Val :=
  if t.inRange i then pure (.int t i) else M.panic

def evalUn : UnOp → Val → M σ Val
  | .neg, .int t i => if t.signed then checked t (-i) else M.stuck
  | .not, .bool b => pure (.bool !b)
  | _, _ => M.stuck

/-- Division truncates toward zero, and the remainder has the dividend's sign.
Division or remainder by zero panics, and so does `MIN / -1`, as overflow;
`MIN % -1` panics too, although its mathematical result (0) is in range. -/
def evalInt (op : BinOp) (t : IntTy) (a b : Int) : M σ Val :=
  match op with
  | .add => checked t (a + b)
  | .sub => checked t (a - b)
  | .mul => checked t (a * b)
  | .div => if b = 0 then M.panic else checked t (a.tdiv b)
  | .rem => if b = 0 then M.panic
            else if t.inRange (a.tdiv b) then checked t (a.tmod b) else M.panic
  | .eq => pure (.bool (a == b))
  | .ne => pure (.bool (a != b))
  | .lt => pure (.bool (decide (a < b)))
  | .le => pure (.bool (decide (a ≤ b)))
  | .gt => pure (.bool (decide (a > b)))
  | .ge => pure (.bool (decide (a ≥ b)))

def evalBin : BinOp → Val → Val → M σ Val
  | op, .int t a, .int u b => if t = u then evalInt op t a b else M.stuck
  | .eq, .bool a, .bool b => pure (.bool (a == b))
  | .ne, .bool a, .bool b => pure (.bool (a != b))
  | _, _, _ => M.stuck

def printVal : Val → M σ Unit
  | .int _ i => M.emit (.int i)
  | .bool b => M.emit (.bool b)
  | _ => M.stuck

/-! ## Places -/

/-- One step of a path into a value. -/
inductive Proj | field (i : Nat) | deref
deriving Repr, DecidableEq

/-- A place: a local variable and a path into it, e.g. `(*x).1`. -/
structure Place where
  slot : Nat
  path : List Proj
deriving Repr, DecidableEq

def Val.read : Val → List Proj → Option Val
  | v, [] => some v
  | .struct _ fs, .field i :: ps => match fs[i]? with
    | some v => v.read ps
    | none => none
  | .box v, .deref :: ps => v.read ps
  | _, _ => none

def Val.write : Val → List Proj → Val → Option Val
  | _, [], w => some w
  | .struct s fs, .field i :: ps, w => match fs[i]? with
    | some v => (v.write ps w).map fun v' => .struct s (fs.set i v')
    | none => none
  | .box v, .deref :: ps, w => (v.write ps w).map .box
  | _, _, _ => none

/-- Struct fields are evaluated in the order written, but stored in declaration
order. `order[k]` is the field index of the `k`-th written value.

Example: for `struct S { a, b }`, the expression `S { b: e₁, a: e₂ }` has `order = [1, 0]`.
Its values arrive as `[v₁, v₂]` and are stored as `[v₂, v₁]`. -/
def buildStruct (sid : Nat) (order : List Nat) (vs : List Val) : M σ Val :=
  if order.length = vs.length then
    match (List.range vs.length).mapM (fun i => (order.idxOf? i).bind (vs[·]?)) with
    | some fs => pure (.struct sid fs)
    | none => M.stuck
  else M.stuck

/-- The value of a loop body or of a statement that must give `()`. -/
def expectUnit : Val → M σ Unit
  | .unit => pure ()
  | _ => M.stuck

/-- The content of a box that is taken apart. -/
def unbox : Val → M σ Val
  | .box v => pure v
  | _ => M.stuck

/-! ## Calls and drops

Everything that uses fuel goes through `Handlers`, which each language builds by
recursion on fuel. The evaluators themselves are structurally recursive. -/

structure Handlers where
  call : Nat → List Val → Trace → Res Val
  drop : Val → Trace → Res Unit
  /-- How often a loop may go around. -/
  rounds : Nat

def Handlers.outOfFuel : Handlers where
  call _ _ tr := .timeout tr
  drop v tr := match v with
    | .hole => .stuck
    | v => if v.isCopy then .ok () tr else .timeout tr
  rounds := 0

def dropAll (H : Handlers) : List Val → Trace → Res Unit
  | [], tr => .ok () tr
  | v :: vs, tr => match H.drop v tr with
    | .ok _ tr' => dropAll H vs tr'
    | .panic tr' => .panic tr'
    | .timeout tr' => .timeout tr'
    | .stuck => .stuck

/-- Dropping a value: first the type's own `Drop::drop`, which may change the
fields, then the fields in declaration order. An enum drops the fields of its variant in
order, and a box its content.
`impl sid` runs the `Drop` impl of struct `sid`, if it has one, and returns the
final `self`. -/
def dropGlue (H : Handlers) (impl : Nat → Option (Val → Trace → Res Val)) :
    Val → Trace → Res Unit
  | .int _ _, tr | .bool _, tr | .unit, tr => .ok () tr
  | .box v, tr => H.drop v tr
  | .enum _ _ fs, tr => dropAll H fs tr
  | .struct sid fs, tr => match impl sid with
    | none => dropAll H fs tr
    | some run => match run (.struct sid fs) tr with
      | .ok (.struct _ fs') tr' => dropAll H fs' tr'
      | .ok _ _ => .stuck
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck
  | .hole, _ => .stuck

end RustSpec
