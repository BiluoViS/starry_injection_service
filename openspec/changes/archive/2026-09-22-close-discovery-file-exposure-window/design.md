## Context

The final mode of the discovery file is already correct. What was wrong is everything before
that: the `.tmp` is created at the umask default and only tightened afterwards, so for the
duration of one subprocess the bearer apiKey sits at `0o644` at a fully predictable path.

The window was observed, not deduced: an independent observer process caught `0o644` on 8 of 8
attempts, median ~29 ms (21.6–38.3 ms). The width matches the measured cost of
`Process.runSync('chmod', ...)` (~6.3 ms) against an in-process syscall (~0.2 ms).

What was **not** established, and must not be implied anywhere downstream:

- **Cross-uid theft was never demonstrated.** The machine has a single non-root user and
  `strace` was unavailable. The finding rests on mode bits plus a reading observer, not on a
  syscall trace from another account.
- **DrvFs (`/mnt/*`) yields `777` regardless.** That is a mount property. It is a deployment
  constraint to document, not a defect this change can fix.

Two pieces of existing repo knowledge constrain the fix and must not be re-litigated:

- `AGENTS.md` §4 records that tightening **before** `renameSync` is deliberate. `renameSync`
  is the publish step; tightening after it would expose the credential at the path consumers
  actually read. The window is inside the current order, not caused by it.
- Linux discovery path alignment between this service and the plugin is already correct.
  Do not reopen it.

## Goals / Non-Goals

Goals:

- No artifact carrying the apiKey is group- or world-readable at any instant.
- The regression suite can fail when the window exists.
- The DrvFs limitation is stated where the guarantee is stated.

Non-Goals:

- Changing the apiKey scheme, the file's contents, its location, or the consumer contract.
- Making DrvFs honour the mode.
- Reordering tighten and rename.
- Proving cross-uid theft.

## Decisions

**Decision: create the temporary file owner-only, rather than tightening it after creation.**
Tightening after creation can only ever shrink the window, never remove it. Creating with
restrictive permissions removes the concept of a loose interval entirely, which is what the
requirement asks for.
Alternative considered: keep create-then-tighten but make the tighten faster. Rejected — it
turns a correctness property into a latency race, and the next slow filesystem reopens it.

**Decision: replace the `chmod` subprocess with an in-process operation, but keep it.**
Even with owner-only creation, the explicit tightening step stays as a belt-and-braces
assertion on the final artifact. It just stops costing a fork/exec.
Alternative considered: drop the tighten step once creation is restrictive. Rejected — it
would leave nothing asserting the final mode if the creation path is ever changed.

**Decision: keep tighten-before-rename exactly as it is.**
This is recorded in `AGENTS.md` §4 for a reason. Any future reading of this change that
concludes "the order is the bug" is wrong: the order is the mitigation, and the subprocess was
the bug.

**Decision: keep swallowing a permission failure, but make it observable.**
A discovery file with loose permissions is worse than a tight one, and far better than a
service that will not start — the plugin cannot find the app at all without this file. The
existing swallow stays; what changes is that the outcome is no longer invisible.

**Decision: the regression test asserts the intermediate artifact, and must be shown to fail
against the current implementation.**
A test added alongside a fix that was never run against the unfixed build proves nothing. Run
it against the pre-fix code first and confirm it goes red.

## Risks / Trade-offs

- **The Linux-only cases skip on Windows.** → A Windows-green run is not evidence. The
  acceptance run must be native Linux, and the skipped count must be zero there.
- **DrvFs silently voids the guarantee.** → Cannot be fixed here. Documented instead, in the
  same place the guarantee is stated, so a deployment decision is made with it visible.
- **Belt-and-braces tightening could mask a regression in the creation path.** → The
  intermediate-state test is what catches that; the final-mode assertion alone would not.
- **The cross-uid claim is tempting to overstate.** → The proposal, this design and the tasks
  all state it was not verified. Do not let a summary upgrade it.

## Migration Plan

1. Add the intermediate-state regression test first; run it on Linux against the current code
   and confirm it fails.
2. Create the temporary artifact owner-only; re-run and confirm the test now passes.
3. Replace the `chmod` subprocess with the in-process operation, keeping it before the rename.
4. Correct the misleading test name so it matches what it asserts.
5. Document the DrvFs limitation alongside the guarantee.
6. Full acceptance on native Linux: the two POSIX cases must run, not skip.

Rollback: nothing about the file's contents, location or contract changes, so reverting
restores the previous behaviour exactly — including the window.

## Open Questions

- Whether a deployment is permitted to place the discovery file on a mount that cannot honour
  the mode, or whether the service should refuse. Not decided here; the change only documents
  the limitation.
- Whether the swallowed permission failure should also be surfaced to the host application
  rather than only recorded locally.
