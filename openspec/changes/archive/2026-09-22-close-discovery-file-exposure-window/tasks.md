## 1. Baseline capture

- [x] 1.1 Record the pre-change `dart analyze` / `dart test` / `dart format --set-exit-if-changed .` results. Current known state: 0 issues, 261 passed + 2 skipped on Windows, 35 files 0 changed
- [x] 1.2 Record the observer measurement as the control: `.tmp` at `0o644` on 8 of 8 attempts, median ~29 ms (21.6–38.3 ms)
- [x] 1.3 Note the platform each figure came from. The 2 skipped are the POSIX permission cases; a Windows-green run says nothing about them

## 2. Regression coverage first

- [x] 2.1 Add a test that asserts the permission bits of the **intermediate** artifact, not only the final file
- [x] 2.2 Run it on native Linux against the **current, unfixed** implementation and confirm it FAILS. A test that was never red proves nothing
- [x] 2.3 Rename the existing test that promises "never briefly world-readable" so its name matches what it asserts, or extend its assertions to cover the interval

## 3. Close the window

- [x] 3.1 Create the temporary file owner-only at creation time, rather than at the umask default (`endpoint_discovery_file.dart:91-100`)
- [x] 3.2 Replace the `chmod` subprocess at `:108-115` with an in-process permission operation
- [x] 3.3 Keep the tighten step and keep it BEFORE `renameSync`. `AGENTS.md` §4 records this order as deliberate — rename is the publish action, and tightening after it would be strictly worse. Do not reorder
- [x] 3.4 Keep swallowing a permission failure so the service still starts, but make the outcome observable rather than silent
- [x] 3.5 Re-run 2.1 on native Linux and confirm it now passes
- [x] 3.6 Re-run the observer measurement and confirm zero `0o644` samples across at least as many attempts as the original 8

## 4. Document what cannot be fixed here

- [x] 4.1 State the DrvFs (`/mnt/*`) limitation in the same place the 0600 guarantee is stated — mode resolves to `777` there and the guarantee does not hold
- [x] 4.2 Record that cross-uid theft was NOT demonstrated: single non-root user, `strace` unavailable. The finding rests on mode bits plus a reading observer. Do not let any summary upgrade this
- [x] 4.3 Confirm the change touched neither the file's contents, its location, nor the consumer contract
- [x] 4.4 Confirm Linux discovery path alignment with the plugin was not modified — it is already correct and out of scope

## 5. Gate verification

- [x] 5.1 `dart analyze`
- [x] 5.2 `dart test` on native Linux — the two POSIX cases MUST run, not skip; expect the trailing count to include them
- [x] 5.3 `dart format --set-exit-if-changed .`
- [x] 5.4 Compare against 1.1 and confirm every delta is attributable to an item above
