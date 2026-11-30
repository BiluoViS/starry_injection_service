# Starry Injection Service

Local loopback service that exposes resolved prompt injections to external plugins.

## Boundary

- Owns the HTTP contract consumed by `starry-dsh-plugin` (`/v1/injections:resolve`, `/v1/bindings`).
- Owns endpoint discovery file creation, including its POSIX permission hardening.
- The Flutter host application embeds the server side; the plugin is the client side.

## Conventions

- The discovery file must never be readable by other users: it carries a bearer apiKey.
- Fail-closed validation is intentional and must not be relaxed into fail-open behaviour.
- Tests: `dart test` must pass on Linux as well as Windows; two POSIX permission cases only
  execute on Linux.

## Known governance context

- The `.tmp` file is created owner-only (0600) before it holds the apiKey; `_restrictToOwner`
  re-asserts the mode before `renameSync`, which is the step that publishes the file.
  `endpoint_discovery_file_test.dart` observes the intermediate state from a concurrent isolate.
- Permission tightening is an in-process `chmod(2)`, not a `chmod(1)` subprocess. The subprocess's
  fork/exec used to hold a world-readable window open (~6.5 ms measured, against ~0.002 ms for
  the syscall).
- On DrvFs/9p `/mnt/*` mounts the resulting mode stays `777`; `chmod` is silently ignored, so the
  0600 guarantee does not hold there. That is a mount property, not an application defect.
- `outcome` is produced by this service and consumed end-to-end by the dsh-plugin client. The
  server serializes it on the resolve response (`lib/src/protocol/resolve_injections.dart:334,339`);
  the plugin reads `body.outcome` and branches on `plan.outcome === "noBinding"`
  (`starry-dsh-plugin/src/dsh/index.ts:760`). `recall` wiring is still inconsistent between the
  injection path and the host application path and is tracked separately.
- Resource locator parsing exists three times / four functions inside this package.
