## Context

A one-line-of-governance cleanup. The `outcome` field on the injection resolution response was
historically emitted with no client reading it. The archived change
`2026-09-22-converge-unwired-plugin-surfaces` wired the dsh-plugin client end-to-end, but the
governance note in `openspec/project.md` was not updated.

Verified in the tree:

- Server produces it: `lib/src/protocol/resolve_injections.dart:334` declares
  `final ResolveOutcome outcome;` and `:339` serializes it as `'outcome': outcome.name`.
- Client consumes it: `starry-dsh-plugin/src/client/resolve-injections.ts` reads `body.outcome` and
  `starry-dsh-plugin/src/dsh/index.ts:760` branches on `plan.outcome === "noBinding"`.

## Goals / Non-Goals

Goals:

- The governance note matches the actual wired contract.

Non-Goals:

- Changing the server protocol, the `ResolveOutcome` enum, or any behavior.
- Re-adjudicating the other governance bullets (discovery-file umask window, `chmod` subprocess,
  DrvFs mode, resource-locator parsing count).

## Decisions

**Decision: correct, not delete, the bullet.** The field is real and now consumed; replacing the
false claim with an accurate one preserves the governance history of why it was once flagged.

## Risks / Trade-offs

- Documentation-only change. No code path changes. `dart analyze` confirms nothing broke.

## Migration Plan

1. Edit the `outcome` bullet in `openspec/project.md`.
2. Run `dart analyze`.

Rollback: a one-line doc revert.

## Open Questions

None.
