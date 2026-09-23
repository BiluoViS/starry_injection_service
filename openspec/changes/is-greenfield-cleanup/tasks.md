## 1. Correct the stale outcome governance note

- [ ] 1.1 Update the `outcome` bullet in `openspec/project.md`: `outcome` is produced by the server (`resolve_injections.dart:334/339`) and consumed end-to-end by the dsh-plugin client (`resolve-injections.ts`, `index.ts:760`), not emitted with no consumer

## 2. Gate verification

- [ ] 2.1 `dart analyze` in this package — no issues introduced
