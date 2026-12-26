# Starry Injection Service

Dart loopback service and client-facing protocol for resolved prompt injections.
The service consumes the separate Rust prompt compiler through its pinned C ABI.

## Boundary

- Owns the HTTP injection/binding protocol and endpoint discovery contract.
- Owns Dart-side authorization, request/response shaping and compiler FFI
  adaptation. Prompt compilation and ranking belong to the Rust compiler.
- The external DSH plugin consumes this protocol and paired Workspace Host
  results; it is not a second compiler. Other clients may use the documented
  direct injection contract.
- Discovery metadata that carries authorization must be protected by the
  platform's actual owner-only storage semantics. Fail closed when the required
  compiler, authorized input or secure discovery capability is unavailable.

## Conventions and verification

Use `README.md`, `AGENTS.md`, the public Dart entrypoint
`lib/starry_injection_service.dart` and the current protocol implementation.
Run the required Dart analysis/tests and verified compiler build/ABI pairing.
Include real applicable platform permission tests, including
`test/endpoint_discovery_file_test.dart`; an environment without equivalent
ownership semantics cannot certify the POSIX owner-only guarantee.

A contract field is end-to-end only when the producer and authorized consumer
agree. Verify actual code and test results, not historical source line numbers,
timings or past defect observations.
