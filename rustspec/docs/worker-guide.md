# Guide for workers

Read `docs/milestone-2.md`, then `docs/milestone-1.md`, then all of `RustSpec/Spec/`
(about 1,950 lines). The spec files are the only interface between packages.

**Phase B of milestone 2, the proofs.** The spec is frozen: see "Rules about proofs". The
passes are finished and tested; only change one if a proof shows that it is wrong, or if a
small change makes the proof much simpler, and then run its tests again. The proofs of
milestone 1 in `RustSpec/Proofs/` are the starting point. They do not build until their
workers have adapted them, so build single modules, such as
`lake build RustSpec.Proofs.Check`, not plain `lake build`. The names and types of the
final theorems are fixed by `scripts/Gate.lean`.

## Where you work

- Your own git worktree and branch, given in your task. Work only there. Do not touch
  the other worktrees or the main checkout at `/home/users/shuai/rusty-cpp`.
- Only create or change the files of your package. `RustSpec.lean` is the one shared
  file: add your `import` lines to it.
- Setup for every shell:
  ```bash
  export PATH=$HOME/.elan/bin:$PATH
  export TMPDIR=<scratch directory given in your task>
  export GIT_AUTHOR_NAME="$(git log -1 --format=%an)" GIT_AUTHOR_EMAIL="$(git log -1 --format=%ae)"
  export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
  ```
- The local disk has about 40 GB free and is shared. Keep temporary files small and delete
  them. Never write to `/tmp`. Other people use this machine: at most 8 parallel jobs.
- Every Lean process takes 3 to 4 seconds to start (network disk). Prefer a few larger
  files to many small ones. Check one file with `lake env lean FILE`.
- There is no Mathlib and no internet dependency. Use core Lean 4.37 only.
- Commit to your branch often. Never push. Never change git config. Never use `git stash`.
  End commit messages with: `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`

## Rules about proofs

1. `RustSpec/Spec/` is read-only. `sha256sum -c scripts/spec.sha256` must keep passing.
2. Never weaken or restate a theorem to make it provable. The final theorem must have
   exactly the type in `RustSpec/Spec/Statements.lean`, for the real pass.
3. The only reason to reopen a statement or a rule is a **counterexample**: a concrete
   input, checked by running it (`#eval`), that shows the statement is false or that the
   spec disagrees with rustc. Write it to `docs/spec-issues/<package>-<n>.md` with the
   input, what happens, and a suggested fix. If it blocks you, stop and report it. If
   not, continue with the rest.
4. No `sorry`, `axiom`, `native_decide`, `unsafe`, `partial`, `implemented_by`, `extern`
   in finished work. `partial` is allowed in the parser and printer only. While working,
   `sorry` is fine as a placeholder, but say exactly where any remain.
5. Before you finish, run `#print axioms` on your theorems: only `propext`,
   `Classical.choice` and `Quot.sound` may appear.
6. Test a pass with `#eval` on real examples before proving it. Proving a wrong function
   correct is impossible, and you will lose a lot of time finding that out.

## Proof advice

- The evaluators are structurally recursive over expressions and take the handlers as a
  parameter. Prove things in two layers: a lemma about `eval H` by mutual structural
  recursion over `Expr`/`Args`, assuming what you need about `H`; then induction on fuel
  for `handlers P n`.
- `induction` does not work on mutual or nested inductives. Write `mutual theorem ... end`
  with pattern matching, or use the generated recursor.
- Set up simp lemmas for `M` first (`pure`, `bind`, `get`, `put`, `lift` applied to a
  state and a trace). Most proofs then become case splits on `Res`.

## Reporting

Your final message goes to the coordinator, who will re-run everything. State plainly:
what is finished, with the commit hash; what is not, and why; every remaining `sorry`;
every spec issue filed. Include the exact commands you ran to check it and their output.
Do not describe something as done if you have not run the check.
