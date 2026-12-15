// Development / test carrier for the injection service.
//
// This is the entry point used before the Flutter app hosts the service itself.
// It owns only process concerns: argument parsing, discovery-file publication,
// signal handling, and the fault switches used to exercise a host's fail-open
// paths. All business behavior comes from `lib/`.
//
// Fault injection lives *here* rather than in the server so the shipped library
// has no test backdoor: the real handler always produces a truthful response,
// and only this carrier distorts it on the way out.
//
// Usage:
//   dart run bin/serve.dart --binding assets/binding.json
//   dart run bin/serve.dart --port 44778 --fault=fail401
//   dart run bin/serve.dart --publish-discovery=true   # headless, no Flutter app

import 'dart:async';
import 'dart:io';

import 'package:starry_injection_service/starry_injection_service.dart';
// The filesystem asset source and the discovery-file writer are development
// adapters, kept out of the stable library so an embedding app cannot pick them
// up by accident. This CLI is exactly the carrier they exist for.
import 'package:starry_injection_service/starry_injection_service_dev.dart';

Future<int> main(List<String> args) async {
  final Options options;
  try {
    options = Options.parse(args);
  } on ArgumentError catch (error) {
    stderr.writeln('argument error: ${error.message}');
    stderr.writeln(Options.usage);
    return _finish(64);
  }

  if (options.help) {
    stdout.writeln(Options.usage);
    return _finish(0);
  }

  final discovery = EndpointDiscoveryFile(path: options.discoveryPath);

  // Reuse an existing key when publishing, so a restart does not invalidate the
  // key a host already read.
  final existing = options.publishDiscovery ? discovery.read() : null;
  final apiKey =
      options.apiKey ??
      existing?.apiKey ??
      EndpointDiscoveryFile.generateApiKey();

  // Concretely typed, not as the interface: the health source below reads the
  // declared inventory, which only the file-backed implementation exposes.
  final FileInjectionAssetSource assetSource;
  try {
    assetSource = await FileInjectionAssetSource.fromBindingFile(
      options.bindingPath,
    );
  } on FileSystemException catch (error) {
    stderr.writeln('cannot read binding file: ${error.path}');
    return _finish(66);
  } on FormatException catch (error) {
    stderr.writeln('invalid binding file: ${error.message}');
    return _finish(65);
  }

  // Workspace-form requests need a bindings view. The carrier has no database,
  // so without --bindings every workspace resolves to noBinding -- correct for a
  // carrier that serves none, but it makes the path the DSH host now uses
  // exclusively impossible to exercise outside the Flutter app.
  BindingsReadSource bindingsSource = const EmptyBindingsReadSource();
  if (options.bindingsPath != null) {
    try {
      bindingsSource = await FileBindingsReadSource.fromFile(
        options.bindingsPath!,
      );
    } on FileSystemException catch (error) {
      stderr.writeln('cannot read bindings file: ${error.path}');
      return _finish(66);
    } on FormatException catch (error) {
      stderr.writeln('invalid bindings file: ${error.message}');
      return _finish(65);
    }
  }
  final server = StarryLocalInjectionServer(
    resolver: InjectionResolver(assetSource: assetSource),
    apiKey: apiKey,
    port: options.port,
    healthSource: _BindingHealthSource(assetSource),
    bindingsSource: bindingsSource,
    nativeReadiness: options.requireNative
        ? () => PromptCompilerFfi.instance().ensureReady()
        : null,
    interceptor: options.buildInterceptor(),
    logger: stderr.writeln,
  );

  try {
    await server.start();
  } on PromptCompilerFfiException catch (error) {
    stderr.writeln('native compiler unavailable: ${error.code}');
    return _finish(70);
  } on SocketException catch (error) {
    // Never take over a port that is already serving: another instance (or an
    // unrelated process) owns it, and stealing it would silently split traffic.
    stderr.writeln(
      'cannot bind 127.0.0.1:${options.port} '
      '(${error.osError?.message ?? 'unavailable'}); '
      'another instance may already be running',
    );
    return _finish(69);
  }

  // Publish only after a successful bind, so a failed start never leaves hosts
  // pointing at a port nothing is listening on.
  if (options.publishDiscovery) {
    discovery.write(port: server.boundPort, apiKey: apiKey);
  }

  stdout.writeln(
    'starry-injection-service listening on 127.0.0.1:${server.boundPort} '
    'fault=${options.fault.name} delayMs=${options.delayMs} '
    'discovery=${options.publishDiscovery ? discovery.path : 'disabled'}',
  );

  final done = Completer<void>();
  Future<void> shutdown() async {
    if (done.isCompleted) return;
    await server.stop();
    if (options.publishDiscovery) {
      discovery.clearIfOwnedBy(port: server.boundPort, apiKey: apiKey);
    }
    done.complete();
  }

  ProcessSignal.sigint.watch().listen((_) => shutdown());
  if (!Platform.isWindows) {
    ProcessSignal.sigterm.watch().listen((_) => shutdown());
  }

  await done.future;
  return _finish(0);
}

int _finish(int code) {
  // The test suite imports [main] and asserts its returned code. The Dart
  // runner does not propagate a Future<int> return value to the process, so
  // the standalone carrier sets the process exit code explicitly while the
  // imported test entry point remains side-effect free.
  final script = Platform.script.toFilePath();
  if (script.endsWith('${Platform.pathSeparator}serve.dart')) {
    exitCode = code;
  }
  return code;
}

/// Response distortions used to drive a host's failure classification.
enum FaultMode { none, fail400, fail401, fail404, fail500, malformed200 }

/// Reports what the binding file actually declares.
///
/// The library's fallback answers `ready` with zero counts, which would have a
/// host render "connected, library empty" over a fully populated binding — and
/// send the user off to import assets they already have. A carrier that knows
/// its own inventory should say so.
///
/// There is no account here, so `ready` is unconditional: a filesystem-backed
/// service cannot be signed out of, and the only way it fails to serve is by not
/// running, which a host sees as a refused connection.
class _BindingHealthSource implements InjectionHealthSource {
  const _BindingHealthSource(this._source);

  final FileInjectionAssetSource _source;

  @override
  Future<InjectionHealth> health() async => InjectionHealth.ready(
    account: const InjectionHealthAccount(
      displayName: 'local',
      accountRef: 'local',
    ),
    assets: InjectionHealthAssets(
      characterCards: _source.cardCount,
      worldbooks: _source.worldbookCount,
    ),
  );
}

/// Parsed CLI options.
class Options {
  const Options({
    required this.bindingPath,
    this.bindingsPath,
    required this.port,
    required this.publishDiscovery,
    required this.fault,
    required this.delayMs,
    this.requireNative = false,
    this.apiKey,
    this.discoveryPath,
    this.help = false,
  });

  static const String usage = '''
Usage: dart run bin/serve.dart [options]

  --binding <path>            Asset binding file (default: assets/binding.json)
  --bindings <path>           Workspace bindings file, so workspace-form
                              requests resolve. Without it the carrier has no
                              bindings and every workspace answers noBinding.
  --port <n>                  Port to bind (default: 44777)
  --api-key <key>             Use this key instead of reading/generating one
  --discovery-file <path>     Override the discovery file location
  --publish-discovery=<bool>  Write the discovery file (default: false)
                              Off by default since the Flutter app owns that
                              file; opt in only when running without the app.
  --fault=<mode>              none|fail400|fail401|fail404|fail500|malformed200
  --delay-ms <n>              Delay each response by n ms (host timeout tests)
  --require-native             Fail startup when the Rust compiler is unavailable
  -h, --help                  Show this message
''';

  final String bindingPath;

  /// Workspace bindings file, or null when the carrier serves none.
  ///
  /// Optional because the explicit form needs no bindings at all: a host that
  /// names ids directly is fully served without one.
  final String? bindingsPath;
  final int port;
  final bool publishDiscovery;
  final FaultMode fault;
  final int delayMs;
  final bool requireNative;
  final String? apiKey;
  final String? discoveryPath;
  final bool help;

  factory Options.parse(List<String> args) {
    var bindingPath = 'assets/binding.json';
    String? bindingsPath;
    var port = 44777;
    // Off by default: the Flutter app publishes the discovery file now, and
    // every host reads it to find "the" service. A dev or test instance that
    // published by default would silently repoint the user's real DSH at a
    // fixture-backed server — a failure that looks like "my cards vanished"
    // rather than like a misconfigured flag. Opt in when running headless.
    var publishDiscovery = false;
    var fault = FaultMode.none;
    var delayMs = 0;
    var requireNative = false;
    String? apiKey;
    String? discoveryPath;
    var help = false;

    for (var i = 0; i < args.length; i++) {
      final arg = args[i];
      String next(String flag) {
        if (i + 1 >= args.length) {
          throw ArgumentError('$flag needs a value');
        }
        return args[++i];
      }

      switch (arg) {
        case '-h':
        case '--help':
          help = true;
        case '--binding':
          bindingPath = next(arg);
        case '--bindings':
          bindingsPath = next(arg);
        case '--port':
          port = _parseInt(arg, next(arg));
        case '--api-key':
          apiKey = next(arg);
        case '--discovery-file':
          discoveryPath = next(arg);
        case '--delay-ms':
          delayMs = _parseInt(arg, next(arg));
        case '--require-native':
          requireNative = true;
        default:
          if (arg.startsWith('--publish-discovery=')) {
            publishDiscovery = _parseBool(arg, arg.split('=').last);
          } else if (arg == '--publish-discovery') {
            publishDiscovery = _parseBool(arg, next(arg));
          } else if (arg.startsWith('--fault=')) {
            fault = _parseFault(arg.split('=').last);
          } else if (arg == '--fault') {
            fault = _parseFault(next(arg));
          } else {
            throw ArgumentError('unknown option: $arg');
          }
      }
    }

    return Options(
      bindingPath: bindingPath,
      bindingsPath: bindingsPath,
      port: port,
      publishDiscovery: publishDiscovery,
      fault: fault,
      delayMs: delayMs,
      requireNative: requireNative,
      apiKey: apiKey,
      discoveryPath: discoveryPath,
      help: help,
    );
  }

  /// Builds the outbound distortion, or null when running truthfully.
  ResponseInterceptor? buildInterceptor() {
    if (fault == FaultMode.none && delayMs <= 0) return null;
    return (InjectionHttpResponse response) async {
      if (delayMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: delayMs));
      }
      return switch (fault) {
        FaultMode.none => response,
        FaultMode.fail400 => const InjectionHttpResponse(400, <String, dynamic>{
          'error': 'bad_request',
          'message': 'injected fault',
        }),
        FaultMode.fail401 => const InjectionHttpResponse(401, <String, dynamic>{
          'error': 'unauthorized',
          'message': 'injected fault',
        }),
        FaultMode.fail404 => const InjectionHttpResponse(404, <String, dynamic>{
          'error': 'not_found',
          'message': 'injected fault',
        }),
        FaultMode.fail500 => const InjectionHttpResponse(500, <String, dynamic>{
          'error': 'internal',
          'message': 'injected fault',
        }),
        // 200 with the wrong shape: the host must reject this rather than treat
        // it as an empty plan, so it is worth testing explicitly.
        FaultMode.malformed200 => const InjectionHttpResponse(
          200,
          <String, dynamic>{'unexpected': 'shape'},
        ),
      };
    };
  }

  static int _parseInt(String flag, String raw) {
    final value = int.tryParse(raw);
    if (value == null || value < 0) {
      throw ArgumentError('$flag expects a non-negative integer, got "$raw"');
    }
    return value;
  }

  static bool _parseBool(String flag, String raw) {
    return switch (raw.toLowerCase()) {
      'true' || '1' || 'yes' => true,
      'false' || '0' || 'no' => false,
      _ => throw ArgumentError('$flag expects true/false, got "$raw"'),
    };
  }

  static FaultMode _parseFault(String raw) {
    for (final mode in FaultMode.values) {
      if (mode.name == raw) return mode;
    }
    throw ArgumentError('unknown --fault mode: "$raw"');
  }
}
