# Injection Service Greenfield Cleanup

## Why

The 2026-09-23 greenfield audit found one stale governance note in this package, verified
end-to-end against both halves of the contract:

- `openspec/project.md` claims "`outcome` is emitted unconditionally but has no consumer". That is
  no longer true. The archived change `2026-09-22-converge-unwired-plugin-surfaces` wired the
  client side: the server serializes `ResolveOutcome` to JSON
  (`lib/src/protocol/resolve_injections.dart`), the dsh-plugin client reads `body.outcome`
  (`starry-dsh-plugin/src/client/resolve-injections.ts`) and branches on
  `plan.outcome === "noBinding"` (`starry-dsh-plugin/src/dsh/index.ts:760`).

## What Changes

- Correct the `outcome` bullet in `openspec/project.md` to record that `outcome` is produced by
  the server and consumed end-to-end by the dsh-plugin client.

## Out of Scope

- The remaining "Known governance context" bullets (discovery-file umask window, `chmod`
  subprocess, DrvFs mode, resource-locator parsing) are unchanged by this audit and are not
  re-litigated here.
