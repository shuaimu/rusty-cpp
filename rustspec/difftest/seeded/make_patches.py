#!/usr/bin/env python3
"""Write the seeded-bug patches (difftest/seeded/*.patch) from the edits below.

  python3 make_patches.py [RUSTSPEC_DIR]

Each bug breaks one rule in a copy of the spec or of a pass. An edit is an
exact text replacement whose anchor must occur exactly once, so a patch can
never silently apply to nothing. Rerun after the spec changes; the patches are
then checked with `patch -p1 -F0 --dry-run`.

Header lines of a patch (before the diff, ignored by `patch`):
  Bug:    what is broken
  Knob:   the same bug in difftest/standin (RUSTSPEC_STANDIN_BUG)
  Levels: the levels of `rustspec run` whose behaviour changes
"""
import difflib
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))

CORE = 'RustSpec/Spec/Core.lean'
BASIC = 'RustSpec/Spec/Basic.lean'
LOWER = 'RustSpec/Impl/LowerDrops.lean'
FLATTEN = 'RustSpec/Impl/Flatten.lean'
ELAB = 'RustSpec/Impl/Elab.lean'
SPEC_ELAB = 'RustSpec/Spec/Elab.lean'

EVAL_BIN = """  | .bin op a b => do
      let v ← M.noExit (eval H a)
      let w ← M.noExit (eval H b)
      evalBin op v w"""

EVAL_ARGS = """def evalArgs (H : Handlers) : Args → M Env (List Val)
  | .nil => pure []
  | .cons e rest => do
      let v ← M.noExit (eval H e)
      let vs ← evalArgs H rest
      pure (v :: vs)"""

BUGS = [
    ('assign_drop_first', CORE, 'core', '`p = e` drops the old value of p before evaluating e', [
        ("""/-- `p = v`, with `v` already evaluated""",
         """/-- Seeded bug: drop what `p` holds now, without changing it. -/
def dropOld (H : Handlers) (p : Place) : M Env Unit := do
  match (← M.get) p.slot with
  | .live old => match old.read p.path with
    | some w => M.lift (H.drop w)
    | none => M.stuck
  | _ => pure ()

/-- Seeded bug: store without dropping. -/
def storeNew (p : Place) (v : Val) : M Env Unit := do
  match (← M.get) p.slot, p.path with
  | .moved, [] => M.put ((← M.get).set p.slot (.live v))
  | .live old, path => match old.write path v with
    | some new => M.put ((← M.get).set p.slot (.live new))
    | none => M.stuck
  | _, _ => M.stuck

/-- `p = v`, with `v` already evaluated"""),
        ("""  | .assign p e => do
      let v ← eval H e
      assignTo H p v
      pure .unit""",
         """  | .assign p e => do
      dropOld H p
      let v ← eval H e
      storeNew p v
      pure .unit"""),
    ]),
    ('assign_no_drop', CORE, 'core', 'assignment does not drop the old value', [
        ("""    | some w => do
      M.lift (H.drop w)
      match old.write path v with""",
         """    | some _ => do
      match old.write path v with"""),
    ]),
    ('params_first_to_last', CORE, 'core', 'parameters are dropped first to last', [
        ("""  | n + 1 => do endScope H n; endParams H n""",
         """  | n + 1 => do endParams H n; endScope H n"""),
    ]),
    ('right_operand_first', CORE, 'core', 'the right operand of a binary operator is evaluated first', [
        (EVAL_BIN, """  | .bin op a b => do
      let w ← M.noExit (eval H b)
      let v ← M.noExit (eval H a)
      evalBin op v w"""),
    ]),
    ('args_right_to_left', CORE, 'core', 'call arguments are evaluated right to left', [
        ("""  | .call f args => do
      let vs ← evalArgs H args""",
         """  | .call f args => do
      let vs ← evalArgsRev H args"""),
        (EVAL_ARGS, EVAL_ARGS + """
def evalArgsRev (H : Handlers) : Args → M Env (List Val)
  | .nil => pure []
  | .cons e rest => do
      let vs ← evalArgsRev H rest
      let v ← M.noExit (eval H e)
      pure (v :: vs)"""),
    ]),
    ('fields_decl_order', CORE, 'core', 'struct literal fields are evaluated in declaration order', [
        ("""  | .mkStruct sid order args => do buildStruct sid order (← evalArgs H args)""",
         """  | .mkStruct sid order args => do
      let fs ← (List.range order.length).mapM fun i => evalNth H args (order.idxOf i)
      pure (.struct sid fs)"""),
        (EVAL_ARGS, EVAL_ARGS + """
def evalNth (H : Handlers) : Args → Nat → M Env Val
  | .nil, _ => M.stuck
  | .cons e _, 0 => M.noExit (eval H e)
  | .cons _ rest, n + 1 => evalNth H rest n"""),
    ]),
    ('vars_decl_order', CORE, 'core', 'the variables of a block are dropped first to last', [
        ("""mutual
def eval (H : Handlers) : Expr → M Env Val""",
         """instance : Inhabited (M σ α) := ⟨fun _ _ => .stuck⟩

/-- Seeded bug: end several scopes, first to last. -/
def endScopes (H : Handlers) : List Nat → M Env Unit
  | [] => pure ()
  | x :: xs => do endScope H x; endScopes H xs

mutual
partial def eval (H : Handlers) : Expr → M Env Val"""),
        ("""  | .letE x _ init body => do
      declare x (← eval H init)
      M.ensure (eval H body) (endScope H x)""",
         """  | .letE x _ init body => do
      declare x (← eval H init)
      evalSpine H [x] body"""),
        (EVAL_ARGS, "partial " + EVAL_ARGS + """
/-- Seeded bug: run the rest of a block, then drop its variables in the order
they were declared. (An early exit out of an initializer or a statement of the
block then leaks the variables declared before it.) -/
partial def evalSpine (H : Handlers) (xs : List Nat) : Expr → M Env Val
  | .letE x _ init body => do
      declare x (← eval H init)
      evalSpine H (xs ++ [x]) body
  | .seq a b => do
      let v ← eval H a
      M.lift (H.drop v)
      evalSpine H xs b
  | e => M.ensure (eval H e) (endScopes H xs)"""),
        ("""def evalArms (H : Handlers)""", """partial def evalArms (H : Handlers)"""),
    ]),
    ('and_no_short_circuit', CORE, 'core', '`&&` always evaluates its right side', [
        ("""  | .ite c t e => do
      match ← eval H c with""",
         """  | .ite c t (.bool false) => do
      let cv ← eval H c
      let tv ← eval H t
      match cv with
      | .bool true => pure tv
      | .bool false => pure (.bool false)
      | _ => M.stuck
  | .ite c t e => do
      match ← eval H c with"""),
    ]),
    ('or_no_short_circuit', CORE, 'core', '`||` always evaluates its right side', [
        ("""  | .ite c t e => do
      match ← eval H c with""",
         """  | .ite c (.bool true) e => do
      let cv ← eval H c
      let ev ← eval H e
      match cv with
      | .bool true => pure (.bool true)
      | .bool false => pure ev
      | _ => M.stuck
  | .ite c t e => do
      match ← eval H c with"""),
    ]),
    ('stmt_value_not_dropped', CORE, 'core', 'the value of a statement `e;` is not dropped', [
        ("""  | .seq a b => do
      let v ← eval H a
      M.lift (H.drop v)
      eval H b""",
         """  | .seq a b => do
      let _ ← eval H a
      eval H b"""),
    ]),
    ('fields_drop_reverse', BASIC, 'core,drops,flat', 'struct fields are dropped last to first', [
        ("""    | none => dropAll H fs tr""", """    | none => dropAll H fs.reverse tr"""),
        ("""      | .ok (.struct _ fs') tr' => dropAll H fs' tr'""",
         """      | .ok (.struct _ fs') tr' => dropAll H fs'.reverse tr'"""),
    ]),
    ('drop_impl_after_fields', BASIC, 'core,drops,flat', 'the Drop impl runs after the fields are dropped', [
        ("""    | some run => match run (.struct sid fs) tr with
      | .ok (.struct _ fs') tr' => dropAll H fs' tr'
      | .ok _ _ => .stuck
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck""",
         """    | some run => match dropAll H fs tr with
      | .ok _ tr' => match run (.struct sid fs) tr' with
        | .ok _ tr'' => .ok () tr''
        | .panic tr'' => .panic tr''
        | .timeout tr'' => .timeout tr''
        | .stuck => .stuck
      | .panic tr' => .panic tr'
      | .timeout tr' => .timeout tr'
      | .stuck => .stuck"""),
    ]),
    ('drop_impl_changes_lost', BASIC, 'core,drops,flat',
     'the fields are dropped as they were before the Drop impl changed them', [
        ("""      | .ok (.struct _ fs') tr' => dropAll H fs' tr'""",
         """      | .ok (.struct _ _) tr' => dropAll H fs tr'"""),
    ]),
    ('box_content_not_dropped', BASIC, 'core,drops,flat', 'dropping a box forgets its content', [
        ("""  | .box v, tr => H.drop v tr""", """  | .box _, tr => .ok () tr"""),
    ]),
    ('no_overflow_check', BASIC, 'core,drops,flat', 'arithmetic never overflows', [
        ("""  if t.inRange i then pure (.int t i) else M.panic""", """  pure (.int t i)"""),
    ]),
    ('rem_sign', BASIC, 'core,drops,flat', '`%` takes the sign of the divisor', [
        ("""else if t.inRange (a.tdiv b) then checked t (a.tmod b) else M.panic""",
         """else if t.inRange (a.tdiv b) then checked t (a.fmod b) else M.panic"""),
    ]),
    ('div_floor', BASIC, 'core,drops,flat', '`/` rounds toward negative infinity', [
        ("""  | .div => if b = 0 then M.panic else checked t (a.tdiv b)""",
         """  | .div => if b = 0 then M.panic else checked t (a.fdiv b)"""),
    ]),
    ('min_rem_no_panic', BASIC, 'core,drops,flat', '`MIN % -1` gives 0 instead of panicking', [
        ("""            else if t.inRange (a.tdiv b) then checked t (a.tmod b) else M.panic""",
         """            else checked t (a.tmod b)"""),
    ]),
    ('neg_unchecked', BASIC, 'core,drops,flat', '`-MIN` does not panic', [
        ("""  | .neg, .int t i => if t.signed then checked t (-i) else M.stuck""",
         """  | .neg, .int t i => if t.signed then pure (.int t (-i)) else M.stuck"""),
    ]),
    ('lower_forgets_param_drop', LOWER, 'drops,flat', 'the drop lowering forgets to drop the first parameter', [
        ("""      (dropVars (params d.params.length)))""",
         """      (dropVars (params d.params.length).dropLast))"""),
    ]),
    ('lower_forgets_scope_drop', LOWER, 'drops,flat', 'the drop lowering forgets the drop at the end of a `let` scope', [
        ("""(.seq (.setFlag x true) (.after (lowerE self (x :: brk) (x :: ret) body) (dropIfLive x)))""",
         """(.seq (.setFlag x true) (.after (lowerE self (x :: brk) (x :: ret) body) .unit))"""),
    ]),
    ('lower_forgets_field_assign_drop', LOWER, 'drops,flat',
     'the drop lowering forgets to drop the old value of an assigned field', [
        ("""      .store ⟨x, pr :: ps⟩ (.after (lowerE self brk ret e) (.drop ⟨x, pr :: ps⟩))""",
         """      .store ⟨x, pr :: ps⟩ (lowerE self brk ret e)"""),
    ]),
    ('flatten_forgets_discard', FLATTEN, 'flat',
     'the flattener forgets to drop the value of a statement `e;`', [
        ("""  | .discard e, dst, k =>
      .seq (expr e k (k + 1)) (.seq (.drop ⟨k, []⟩) (unitTo dst))""",
         """  | .discard e, dst, k =>
      .seq (expr e k (k + 1)) (unitTo dst)"""),
    ]),
    # ---- milestone 2: enums, match, loops, early exits, compound assignment
    ('arm_vars_first_to_last', CORE, 'core', 'the variables of a match arm are dropped first to last', [
        ("""  | (_, x) :: bs => do closeArm endVar bs; endVar x""",
         """  | (_, x) :: bs => do endVar x; closeArm endVar bs"""),
    ]),
    ('continue_is_break', CORE, 'core', '`continue` leaves the loop like `break`', [
        ("""  | .cont => M.exit .cont""",
         """  | .cont => M.exit .brk"""),
    ]),
    ('exit_skips_scope_end', CORE, 'core',
     '`break`, `continue` and `return` do not end the scopes they leave', [
        ("""      M.ensure (eval H body) (endScope H x)""",
         """      let v ← eval H body
      endScope H x
      pure v"""),
    ]),
    ('op_assign_target_first', ELAB, 'core,drops,flat',
     '`p += e` reads p before evaluating e (the elaborator)', [
        ("""            some (.letE Δ.length (.int t) c
              (.assign p (.bin op (.copy p) (.copy ⟨Δ.length, []⟩))), .unit)""",
         """            some (.assign p (.bin op (.copy p) c), .unit)"""),
    ]),
    ('for_end_inclusive', SPEC_ELAB, 'core,drops,flat', '`for x in a..b` runs for `x = b` too', [
        ("""    .ite (.bin .lt (.copy ⟨i, []⟩) (.copy ⟨e, []⟩))""",
         """    .ite (.bin .le (.copy ⟨i, []⟩) (.copy ⟨e, []⟩))"""),
    ]),
    ('lower_break_forgets_drops', LOWER, 'drops,flat',
     '`break` does not drop the variables of the loop body it leaves (the drop lowering)', [
        ("""  | .brk => .seq (dropVars brk) .brk""",
         """  | .brk => .brk"""),
    ]),
    ('lower_return_forgets_drops', LOWER, 'drops,flat',
     '`return` does not drop the variables it leaves (the drop lowering)', [
        ("""      if self then .ret (.seq (.discard (.after (lowerE self brk ret e) (dropVars ret))) (.move 0))
      else .ret (.after (lowerE self brk ret e) (dropVars ret))""",
         """      if self then .ret (.seq (.discard (lowerE self brk ret e)) (.move 0))
      else .ret (lowerE self brk ret e)"""),
    ]),
    ('flatten_arm_value_lost', FLATTEN, 'flat',
     'the flattener stores the value of a variant arm in a temporary instead of the destination', [
        ("""      .cons v moves bs (.seq (expr body dst k) (deads bs)) (arms rest dst k)""",
         """      .cons v moves bs (.seq (expr body k (k + 1)) (deads bs)) (arms rest dst k)"""),
    ]),
]


def make(root, outdir):
    ok = True
    for name, path, levels, desc, edits in BUGS:
        with open(os.path.join(root, path)) as f:
            old = f.read()
        new = old
        for a, b in edits:
            n = new.count(a)
            if n != 1:
                print('%s: anchor occurs %d times in %s:\n%s' % (name, n, path, a[:200]))
                ok = False
                break
            new = new.replace(a, b)
        else:
            diff = difflib.unified_diff(old.splitlines(True), new.splitlines(True),
                                        'a/' + path, 'b/' + path, n=3)
            out = os.path.join(outdir, name + '.patch')
            with open(out, 'w') as f:
                f.write('Bug: %s\nKnob: %s\nLevels: %s\n\n' % (desc, name, levels))
                f.writelines(diff)
            r = subprocess.run(['patch', '-p1', '-F0', '--dry-run', '-s', '-i', out],
                               cwd=root, capture_output=True, text=True)
            if r.returncode != 0:
                print('%s: patch does not apply: %s' % (name, r.stdout + r.stderr))
                ok = False
    return ok


if __name__ == '__main__':
    root = sys.argv[1] if len(sys.argv) > 1 else ROOT
    sys.exit(0 if make(root, HERE) else 1)
