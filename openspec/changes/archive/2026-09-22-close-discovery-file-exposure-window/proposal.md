## Why

The discovery file carries a bearer apiKey. Its final mode is correctly `0600`, but an independent observer caught the intermediate `.tmp` at `0o644` with the apiKey readable — **8 of 8 attempts**, median window ~29 ms (21.6–38.3 ms). The `.tmp` path is fully predictable.

The cause is measured, not inferred: `endpoint_discovery_file.dart:108-115` tightens permissions via `Process.runSync('chmod', ...)`, a subprocess costing ~6.3 ms against ~0.2 ms for an in-process syscall. The write order at `:91-100` is `writeAsStringSync` → chmod → `renameSync`, so the gap is the fork/exec cost.

The existing POSIX tests assert only the final path's mode, never the `.tmp`. One is named "never briefly world-readable" while asserting nothing about the brief interval — a coverage gap, and the reason this went unnoticed.

Separately, on DrvFs (`/mnt/*`) the resulting mode is `777` — a mount property, not an application defect, but a deployment placing the file there loses the guarantee.

## What Changes

- Create the temporary file so that it is never group- or world-readable at any point, rather
  than creating it at the umask default and tightening afterwards.
- Replace the `chmod` subprocess with an in-process permission operation, removing the
  fork/exec window.
- **Keep the existing tighten-before-rename order.** `AGENTS.md` §4 records that ordering as
  deliberate: `renameSync` is the publish step, so tightening after publish would open a
  strictly worse window. This change narrows the window inside that order; it does not reorder
  the sequence.
- Add a regression test that asserts the **intermediate** file's mode, not only the final one,
  so the window cannot silently return.
- Rename or correct the test that currently promises "never briefly world-readable" so its name
  matches what it asserts.
- Document the DrvFs limitation where the guarantee is stated.

## Capabilities

### New Capabilities

- `discovery-file-confidentiality` — the confidentiality guarantee for the endpoint discovery
  file across its entire write sequence, including intermediate states.

## Impact

- No change to the file's contents, location, or consumer contract; only how it is created.
- Files: `lib/src/server/endpoint_discovery_file.dart` and its POSIX tests.
- Verification requires Linux: on Windows the two POSIX cases skip. Verified previously with
  native Linux Dart (11/11, 0 skipped) against Windows (9 passed + 2 skipped).
- Linux discovery path alignment with the plugin is already correct and is **not** in scope —
  do not reopen it as a defect.

## Non-goals

- Rotating or changing the apiKey scheme.
- Changing where deployments place the discovery file, or making DrvFs behave differently.
- Proving cross-uid theft empirically: that was **not** verified. The local machine has a
  single non-root user and `strace` is unavailable, so the exposure is established from mode
  bits and a reading observer, not from a syscall trace of another account.
