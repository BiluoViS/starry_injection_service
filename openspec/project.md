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

## Known governance context (2026-09-19)

- The `.tmp` intermediate file is created at umask default (`0o644`) and only tightened afterwards,
  leaving a measured ~29 ms window in which the full apiKey is world-readable.
- Permission tightening uses a `chmod` subprocess (~6.3 ms) instead of an in-process syscall (~0.2 ms);
  the subprocess overhead is the direct cause of the window width.
- Existing POSIX tests assert only the final file mode, so the window stays invisible to them.
- On DrvFs (`/mnt/*`) the resulting mode is `777`, so the 0600 guarantee does not hold there.
- `outcome` is produced by this service and consumed end-to-end by the dsh-plugin client. The
  server serializes it on the resolve response (`lib/src/protocol/resolve_injections.dart:334,339`);
  the plugin reads `body.outcome` and branches on `plan.outcome === "noBinding"`
  (`starry-dsh-plugin/src/dsh/index.ts:760`). `recall` wiring is still inconsistent between the
  injection path and the host application path and is tracked separately.
- Resource locator parsing exists three times / four functions inside this package.
