/// Development and test adapters for `starry_injection_service`.
///
/// Kept out of the main library on purpose. These two pieces reach into the
/// machine rather than into the domain:
///
/// * `FileInjectionAssetSource` reads cards and worldbooks off the filesystem —
///   fine for `bin/serve.dart` and tests, wrong for the Flutter app, which owns
///   its assets in a database and must not gain a second, unsynchronized path to
///   them.
/// * `EndpointDiscoveryFile` writes the machine-wide `endpoint.json` that plugins
///   read to find the running service. Only the process that actually owns the
///   port may publish it, so this must not be casually importable.
/// * `FileBindingsReadSource` reads a bindings view off the filesystem. Bindings
///   have exactly one owner -- the Flutter control plane's global database -- and
///   an app that could also read them from a file would be the second source that
///   `bindings_read_source.dart` explains at length must not exist.
///
/// A host that imports only `starry_injection_service.dart` therefore cannot
/// accidentally acquire either capability.
library;

export 'src/assets/file_bindings_read_source.dart';
export 'src/assets/file_injection_asset_source.dart';
export 'src/server/endpoint_discovery_file.dart';
