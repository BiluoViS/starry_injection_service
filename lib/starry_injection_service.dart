/// starry_injection_service — Starry's local injection service.
///
/// Answers one question over HTTP: *what should be injected for this turn?*
/// Assets are translated to Starry canonical by `starry_character_card_codec`,
/// then all selection, ordering and budget admission is delegated to the Rust
/// prompt compiler through `dart:ffi`. This package adds no matching rules of
/// its own; the DSH local-prompt helpers are adapter code, not compiler rules.
///
/// Layering:
/// * `InjectionResolver` — business core; no HTTP, no filesystem.
/// * `InjectionAssetSource` — storage seam; the Flutter app supplies a
///   repository-backed implementation.
/// * `StarryLocalInjectionServer` — loopback HTTP carrier plus auth.
/// * the protocol DTOs — exported because they appear in the signatures above,
///   so a caller cannot use the resolver without them.
///
/// This is the **stable** entrypoint: what a host (the Flutter app, a plugin)
/// needs to run the service. Development-only adapters — the filesystem asset
/// source, the discovery-file writer — live in
/// `starry_injection_service_dev.dart` so that importing the service does not
/// hand an app the ability to read cards off disk or rewrite the machine's
/// discovery file.
///
/// Only the symbols exported here are stable; callers must not reach into `src/`.
library;

export 'src/application/injection_resolver.dart';
export 'src/application/resolve_snapshot_json.dart' show resolveSnapshotJson;
export 'src/application/workspace_path.dart';
export 'src/application/workspace_resolution.dart';
export 'src/assets/injection_asset_source.dart';
export 'src/ffi/prompt_compiler_ffi.dart';
export 'src/protocol/health.dart';
export 'src/protocol/resolve_injections.dart';
export 'src/render/card_system_text_renderer.dart';
export 'src/server/bindings_read_source.dart';
export 'src/server/workspace_request_rewrite.dart';
export 'src/server/starry_local_injection_server.dart';
