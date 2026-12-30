// Loopback HTTP carrier for the resolve endpoint.
//
// Split into two pieces on purpose:
//   * `handleResolve` — a pure request-map -> (status, body) function, so the
//     protocol can be tested and reused without a socket;
//   * `StarryLocalInjectionServer` — binds `dart:io`, checks auth, writes the
//     discovery file.
//
// The Flutter app will drive the same class (it has `dart:io` too) or call
// `handleResolve` from a carrier of its own; either way the business rules stay
// in one place. That split is also why fault injection lives in `bin/`, not here:
// a test hook inside the handler would ship inside the app.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../application/injection_resolver.dart';
import '../ffi/prompt_compiler_ffi.dart';
import '../protocol/health.dart';
import '../application/resolve_snapshot_json.dart';
import '../protocol/resolve_injections.dart';
import 'bindings_read_source.dart';
import 'workspace_request_rewrite.dart';
import '../application/workspace_resolution.dart';

/// The injection endpoint path.
const String resolveInjectionsPath = '/v1/injections:resolve';

/// Local snapshot resolution accepts snapshot, request and optional worldInfo.
const String corePath = '/v1/core';

/// The read-only bindings view path.
///
/// GET only, and there is no sibling write path. Bindings have exactly one
/// writer -- the control plane that owns the installation-global database --
/// and a second writer here would reproduce the `settings.bindings` problem the
/// DSH plugin already documents, one layer lower, where two writers disagreeing
/// shows up as the wrong character card instead of an error.
const String bindingsPath = '/v1/bindings';

/// Protocol version, echoed in `X-Starry-Api-Version`.
const String starryApiVersion = '1';

/// Largest request body accepted, so a runaway caller cannot exhaust memory.
/// Largest snapshot body accepted by `/v1/core`. The DSH and Workspace Host
/// clients enforce the same UTF-8 byte limit before sending.
const int maxRequestBodyBytes = 32 << 20;

/// A status code plus JSON body, ready to write.
class InjectionHttpResponse {
  const InjectionHttpResponse(this.statusCode, this.body);

  final int statusCode;
  final Map<String, dynamic> body;
}

/// Runs one resolve call, mapping typed failures onto status codes.
///
/// 400 malformed input, 401 not signed in, 404 unbound id or missing file,
/// 422 an asset that exists but cannot be decoded. Each carries a distinct
/// `error` code so a host can report which of the four it hit rather than
/// guessing. Unexpected errors are still *not* swallowed -- the carrier turns
/// them into 500, because a silent 200 with an empty plan would look to the
/// host exactly like "nothing to inject" and hide the bug.
Future<InjectionHttpResponse> handleResolve(
  Map<String, dynamic> json,
  InjectionResolver resolver, {
  BindingsReadSource bindings = const EmptyBindingsReadSource(),
  WorkspaceAssetProbe? assetProbe,
}) async {
  final ResolveInjectionsRequest request;
  try {
    request = ResolveInjectionsRequest.fromJson(json);
  } on InjectionProtocolException catch (error) {
    return InjectionHttpResponse(400, <String, dynamic>{
      'error': 'bad_request',
      'message': error.message,
    });
  }

  try {
    // A workspace request names no resources; the planner resolves the
    // binding first and hands the resolver an explicit request. Binding
    // resolution therefore reports failures through the same exceptions as
    // asset loading, so the four distinguishable outcomes stay distinguishable
    // no matter which stage discovered the problem.
    final rewrite = await rewriteWorkspaceRequest(
      request,
      bindings,
      assetProbe: assetProbe,
    );
    if (rewrite != null && rewrite.isNoBinding) {
      // Answered here, not by the resolver: see WorkspaceRequestRewrite
      // .isNoBinding. Passing it downstream produces outcome: resolved.
      return InjectionHttpResponse(200, ResolveInjectionsResult.empty.toJson());
    }
    final effective = rewrite?.request ?? request;
    final result = await resolver.resolve(
      effective,
      assetLocators: rewrite?.resolution.assets
          .map((asset) => asset.locator)
          .toList(growable: false),
    );
    return InjectionHttpResponse(200, result.toJson());
  } on InjectionProtocolException catch (error) {
    // Reachable from binding resolution, not just from parsing: an unusable
    // workspacePath is a bad request, and letting it escape would report a
    // host mistake as a server fault.
    return InjectionHttpResponse(400, <String, dynamic>{
      'error': 'bad_request',
      'message': error.message,
    });
  } on InjectionNotSignedInException catch (error) {
    // 401, not 404: the assets were never looked up, so claiming the card is
    // missing would send the user hunting for a deleted asset instead of
    // signing in. The host fails open either way; only the log differs.
    return InjectionHttpResponse(401, <String, dynamic>{
      'error': 'not_signed_in',
      'message': error.message,
    });
  } on InjectionLibraryUnavailableException catch (error) {
    // 409, not 404: the request is fine and the asset may exist. Never falls
    // back to whichever library is open -- that would inject one account's
    // card under another's session and look like success.
    return InjectionHttpResponse(409, <String, dynamic>{
      'error': error.errorCode,
      'message': error.message,
      'library': error.library,
      if (error.kind != null) 'assetKind': error.kind,
      if (error.id != null) 'assetId': error.id,
    });
  } on InjectionBindingBrokenException catch (error) {
    // 409, same reasoning as library_unavailable: the request is well-formed and
    // the conflict is with stored state. A 200 empty plan would read as "never
    // configured", and the default profile must not be substituted. The message
    // carries the dangling profile id only -- never the matched absolute path.
    return InjectionHttpResponse(409, <String, dynamic>{
      'error': error.errorCode,
      'message': error.message,
      if (error.profileId != null) 'profileId': error.profileId,
    });
  } on InjectionAssetNotFoundException catch (error) {
    // Four outcomes have to stay distinguishable, because each sends the user
    // somewhere different. An unbound id is a binding-table problem (404); a
    // missing file is a filesystem problem (404 with its own code); an
    // undecodable file is a content problem and NOT a 404 -- the asset is
    // there. It is also not a 500: the service is fine, one file is not.
    // Reporting it as either would send the user hunting for the wrong thing,
    // which is exactly what the previous behaviour did -- a corrupt card
    // surfaced as `unknown characterCard`, i.e. "it was deleted".
    final status = error.failure == InjectionAssetFailure.undecodable
        ? 422
        : 404;
    return InjectionHttpResponse(status, <String, dynamic>{
      'error': error.errorCode,
      'message': error.message,
      'assetKind': error.kind,
      'assetId': error.id,
    });
  }
}

/// Optional hook for the development carrier to distort responses.
///
/// Production callers leave this null; `bin/serve.dart` uses it to exercise the
/// host's fail-open paths without the real handler ever producing bad output.
typedef ResponseInterceptor =
    Future<InjectionHttpResponse?> Function(InjectionHttpResponse response);

/// Internal ABI handshake path exposed when running as a Rust-authorized DSH
/// gateway sidecar.
const String sidecarInternalAbiPath = '/internal/abi';

/// Header carrying the Sidecar/DSH internal ABI digest.
const String sidecarAbiDigestHeader = 'X-Starry-Sidecar-Abi-Digest';

/// Header carrying the one-time boot secret from the Rust Host.
const String sidecarBootSecretHeader = 'X-Starry-Sidecar-Boot-Secret';

/// Header carrying a Rust-signed restricted grant.
const String sidecarGrantHeader = 'X-Starry-Sidecar-Grant';

/// Correlation header shared across Rust Host <-> Sidecar/DSH calls.
const String starryRequestIdHeader = 'X-Starry-Request-Id';

/// Outcome of an external request authorization hook (for example, Rust Host
/// `SidecarGrant` verification for `:44777` or `/api/workspace/v1/gateway/*`).
class InjectionAuthDecision {
  const InjectionAuthDecision.allowed({this.context})
    : statusCode = 200,
      errorCode = null,
      message = null;

  const InjectionAuthDecision.denied({
    required this.statusCode,
    required this.errorCode,
    this.message,
  }) : context = null;

  final int statusCode;
  final String? errorCode;
  final String? message;
  final Object? context;

  bool get isAllowed => errorCode == null;
}

final _injectionAuthKey = Object();

/// Only available to the async call chain of this authorized request. Never
/// cache a caller's grant on the shared resolver or asset source.
Object? get currentInjectionAuthContext => Zone.current[_injectionAuthKey];

/// Authorizes an incoming HTTP request before any business read or resolution.
typedef InjectionRequestAuthorizer =
    Future<InjectionAuthDecision> Function(
      HttpRequest request,
      String normalizedPath,
    );

/// Re-verifies live authorization after resolving assets and before disclosing
/// response bytes to the caller.
typedef InjectionPostResponseAuthorizer =
    Future<InjectionAuthDecision> Function(
      HttpRequest request,
      String normalizedPath,
      Object? authContext,
    );

/// Optional V1 gateway binding management handler served under
/// `/api/workspace/v1/gateway`, `/api/workspace/v1/gateway/candidates`, and
/// `/api/workspace/v1/gateway/operations/<id>` after SidecarGrant authorization
/// (`B3-07.c`).
typedef InjectionGatewayManagementHandler =
    Future<InjectionHttpResponse> Function(
      HttpRequest request,
      String managementPath,
      Object? authContext,
    );

/// The loopback HTTP server.
class StarryLocalInjectionServer {
  StarryLocalInjectionServer({
    required this.resolver,
    required this.apiKey,
    this.port = 44777,
    this.interceptor,
    InjectionHealthSource? healthSource,
    BindingsReadSource? bindingsSource,
    this.assetProbe,
    this.nativeReadiness,
    this.coreSnapshotResolver,
    this.requestAuthorizer,
    this.postResponseAuthorizer,
    this.gatewayManagementHandler,
    this.sidecarAbiDigest,
    this.sidecarBootSecret,
    this.enableGatewayPrefix = false,
    this.allowLegacyApiKey = true,
    void Function(String message)? logger,
  }) : healthSource = healthSource ?? const _AlwaysReadyHealthSource(),
       bindingsSource = bindingsSource ?? const EmptyBindingsReadSource(),
       _log = logger ?? _noopLog;

  final InjectionResolver resolver;
  final String apiKey;
  final int port;
  final ResponseInterceptor? interceptor;

  /// Optional Rust restricted-grant authorizer. When set with
  /// [allowLegacyApiKey] == false, static bearer API keys are rejected and
  /// every request must present a verified Rust Sidecar grant.
  final InjectionRequestAuthorizer? requestAuthorizer;

  /// Optional live post-response re-verification hook invoked before writing
  /// the response body to prevent disclosure after mid-flight revocation.
  final InjectionPostResponseAuthorizer? postResponseAuthorizer;

  /// Optional V1 gateway management handler (`GET/PUT /api/workspace/v1/gateway`,
  /// `POST /api/workspace/v1/gateway/candidates`,
  /// `GET /api/workspace/v1/gateway/operations/<id>`).
  final InjectionGatewayManagementHandler? gatewayManagementHandler;

  /// Optional internal ABI digest served at `GET /internal/abi` and echoed in
  /// `X-Starry-Sidecar-Abi-Digest` when configured for Rust Host proxying.
  final String? sidecarAbiDigest;

  /// Optional ephemeral boot secret verified on `GET /internal/abi` when set.
  final String? sidecarBootSecret;

  /// When true, accepts Rust Host proxied `/api/workspace/v1/gateway/*` paths
  /// in addition to direct `/v1/*` routes.
  final bool enableGatewayPrefix;

  /// Whether legacy static `Authorization: Bearer <apiKey>` remains accepted
  /// when no `X-Starry-Sidecar-Grant` header is supplied.
  final bool allowLegacyApiKey;

  /// Answers `GET /v1/health`.
  ///
  /// Defaults to a fixed `ready`, which is the truth for a carrier whose assets
  /// come from the filesystem: there is no session to be signed out of. A host
  /// with accounts supplies its own.
  final InjectionHealthSource healthSource;

  /// Answers `GET /v1/bindings`.
  ///
  /// Typed as a read-only source, so this field cannot be used to write even by
  /// a caller who wants to. Defaults to an empty view rather than being required
  /// because a host that resolves its own bindings still needs the resolve
  /// endpoint, and an empty list is the truthful answer for it.
  final BindingsReadSource bindingsSource;

  /// How the planner decides whether a bound asset is usable.
  ///
  /// Optional because the answer differs by deployment: the dev carrier reads
  /// files, the app reads its libraries. Absent means existence is not checked
  /// here, and a missing asset is then reported by the asset source during
  /// loading -- the same outcome, discovered one step later.
  final WorkspaceAssetProbe? assetProbe;

  /// Optional startup gate for carriers that require the Rust compiler.
  ///
  /// Library-level protocol tests may omit this gate and exercise HTTP with a
  /// fake resolver. Production carriers pass the native compiler readiness
  /// check so health cannot point at a service that cannot execute core work.
  final void Function()? nativeReadiness;

  /// Snapshot bridge used by `POST /v1/core`; defaults to the native compiler.
  ///
  /// Tests inject a failing resolver to exercise the error mapping without
  /// unloading the process-wide compiler singleton.
  final Future<String> Function(String input)? coreSnapshotResolver;

  final void Function(String message) _log;

  HttpServer? _server;

  /// The port actually bound (differs from [port] only when [port] is 0).
  int get boundPort => _server?.port ?? port;

  bool get isRunning => _server != null;

  Future<void> start() async {
    if (_server != null) return;
    nativeReadiness?.call();
    // InternetAddress.loopbackIPv4 only: this service must never be reachable
    // off-box, and binding "any" would expose a user's cards to the network.
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    _server = server;
    server.listen(_handle, onError: _onSocketError);
  }

  void _onSocketError(Object error) {
    _log('socket error: ${describeSocketError(error)}');
  }

  /// Renders a transport-level stream error as a safe single-line diagnostic.
  ///
  /// Kept as a pure, static formatter so the exact line a dropped connection
  /// produces can be pinned without driving a real socket. Preserves the error
  /// runtime type and the numeric [OSError] code (directly, or wrapped in a
  /// [SocketException]); the free-text message is run through [_sanitizeMessage]
  /// rather than recorded verbatim, because an OS message can quote the path it
  /// failed on.
  ///
  /// Deliberately never uses `error.toString()`: that can carry arbitrary text,
  /// and a diagnostics line must not grow an absolute filesystem path by accident.
  static String describeSocketError(Object error) {
    final osError = error is OSError
        ? error
        : error is SocketException
        ? error.osError
        : null;
    if (osError != null) {
      return '${error.runtimeType} code=${osError.errorCode} '
          'message=${_sanitizeMessage(osError.message)}';
    }
    return error.runtimeType.toString();
  }

  /// Conservative, local redaction for a transport error message.
  ///
  /// This package cannot import the host's sanitizer, so the guarantee is made
  /// here and kept deliberately narrow:
  ///
  ///   * absolute path shapes (UNC, Windows drive, POSIX absolute) are replaced
  ///     with `<path>`;
  ///   * the message is collapsed to a single line and length-capped;
  ///   * non-path text survives, so a generic message like
  ///     "Connection reset by peer" stays readable.
  ///
  /// It errs toward redacting rather than toward preserving -- leaking a home
  /// directory is the failure this guards against, and over-redacting a harmless
  /// word costs nothing.
  static String _sanitizeMessage(String raw) {
    var out = raw;
    // UNC: \\server\share.
    out = out.replaceAll(RegExp(r'\\\\[^\s\r\n]*'), '<path>');
    // Windows drive paths: C:\dir, C:/dir.
    out = out.replaceAll(RegExp(r'[a-zA-Z]:[\\/][^\s\r\n]*'), '<path>');
    // POSIX absolute paths: a slash-led token.
    out = out.replaceAll(RegExp(r'(?<=^|\s)/[^\s\r\n]*'), '<path>');
    // Single line + cap.
    out = out.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (out.length > 160) out = '${out.substring(0, 160)}…';
    return out.isEmpty ? '<empty>' : out;
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    final started = DateTime.now();
    var status = 500;
    try {
      final response = await _route(request);
      final effective = await interceptor?.call(response) ?? response;
      status = effective.statusCode;
      final rawReqIds = request.headers[starryRequestIdHeader];
      final reqId = (rawReqIds == null || rawReqIds.isEmpty)
          ? null
          : rawReqIds.first.trim();
      request.response
        ..statusCode = effective.statusCode
        ..headers.contentType = ContentType.json
        ..headers.set('X-Starry-Api-Version', starryApiVersion);
      if (effective.statusCode == 405 && effective.body['allow'] is String) {
        request.response.headers.set(
          HttpHeaders.allowHeader,
          effective.body['allow'] as String,
        );
      }
      if (reqId != null && reqId.isNotEmpty) {
        request.response.headers.set(starryRequestIdHeader, reqId);
      }
      if (sidecarAbiDigest != null &&
          request.uri.path == sidecarInternalAbiPath &&
          effective.statusCode == 200) {
        request.response.headers.set(sidecarAbiDigestHeader, sidecarAbiDigest!);
      }
      request.response.write(jsonEncode(effective.body));
      _logRequest(request, effective, started);
    } catch (error) {
      // Deliberately terse: an error path must not echo card or worldbook text.
      // Recording the runtimeType makes a 500 diagnosable (which kind of thing
      // blew up) without recording its message -- that can quote a filesystem
      // path or private asset text.
      _log(
        'unhandled error while serving ${request.uri.path}: '
        '${error.runtimeType}',
      );
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(<String, dynamic>{'error': 'internal'}));
    } finally {
      await request.response.close();
    }
  }

  static bool _constantTimeEquals(String a, String b) {
    final aUnits = a.codeUnits;
    final bUnits = b.codeUnits;
    if (aUnits.length != bUnits.length || aUnits.isEmpty) return false;
    var diff = 0;
    for (var i = 0; i < aUnits.length; i++) {
      diff |= aUnits[i] ^ bUnits[i];
    }
    return diff == 0;
  }

  /// Maps `/api/workspace/v1/gateway/*` onto canonical injection routes when
  /// [enableGatewayPrefix] is enabled.
  ({String path, bool gatewayPrefixed, bool management})? _normalizePath(
    String rawPath,
  ) {
    if (rawPath == resolveInjectionsPath ||
        rawPath == corePath ||
        rawPath == healthPath ||
        rawPath == bindingsPath) {
      return (path: rawPath, gatewayPrefixed: false, management: false);
    }
    if (!enableGatewayPrefix) return null;
    const prefix = '/api/workspace/v1/gateway';
    if (gatewayManagementHandler != null && rawPath == prefix) {
      return (path: '/gateway', gatewayPrefixed: true, management: true);
    }
    if (!rawPath.startsWith('$prefix/')) return null;
    final sub = rawPath.substring(prefix.length);
    if (sub == '/inject') {
      return (
        path: resolveInjectionsPath,
        gatewayPrefixed: true,
        management: false,
      );
    }
    if (sub == resolveInjectionsPath ||
        sub == corePath ||
        sub == healthPath ||
        sub == bindingsPath) {
      return (path: sub, gatewayPrefixed: true, management: false);
    }
    if (gatewayManagementHandler != null &&
        (sub == '/candidates' ||
            (sub.startsWith('/operations/') &&
                sub.length > '/operations/'.length))) {
      return (path: '/gateway$sub', gatewayPrefixed: true, management: true);
    }
    return null;
  }

  /// One structured line per request, carrying shapes and counts but no content.
  ///
  /// Everything logged is metadata: the number of books asked for, how many
  /// entries came back, the status and the latency. Deliberately absent are the
  /// probe text, card text, worldbook text, asset ids and the API key — this log
  /// is meant to be safe to read over someone's shoulder or paste into a bug
  /// report, and an operator debugging "why did nothing inject" needs the counts,
  /// not the private prose.
  void _logRequest(
    HttpRequest request,
    InjectionHttpResponse response,
    DateTime started,
  ) {
    final elapsedMs = DateTime.now().difference(started).inMilliseconds;
    final body = response.body;
    final entries = body['entries'];
    final fields = <String>[
      'method=${request.method}',
      'path=${request.uri.path}',
      'status=${response.statusCode}',
      'ms=$elapsedMs',
      if (response.statusCode == 200 && body.containsKey('card'))
        'card=${body['card'] != null}',
      if (entries is List) 'entries=${entries.length}',
      // The health status is metadata of the same kind as the counts above:
      // whether an account is bound, not who it is.
      if (body['status'] != null) 'health=${body['status']}',
      if (response.statusCode != 200 && body['error'] != null)
        'error=${body['error']}',
    ];
    _log('starry-injection ${fields.join(' ')}');
  }

  static bool _hasForbiddenQueryToken(Uri uri) {
    final raw = uri.query;
    if (raw.isEmpty) return false;
    for (final segment in raw.split('&')) {
      if (segment.isEmpty) continue;
      final eq = segment.indexOf('=');
      final rawKey = eq >= 0 ? segment.substring(0, eq) : segment;
      String decodedKey;
      try {
        decodedKey = Uri.decodeQueryComponent(rawKey).trim().toLowerCase();
      } on ArgumentError {
        decodedKey = rawKey.trim().toLowerCase();
      }
      if (decodedKey == 'token' ||
          decodedKey == 'access_token' ||
          decodedKey == 'auth' ||
          decodedKey == 'bearer' ||
          decodedKey == 'api_key') {
        return true;
      }
    }
    return false;
  }

  Future<InjectionHttpResponse> _route(HttpRequest request) async {
    if (_hasForbiddenQueryToken(request.uri)) {
      return const InjectionHttpResponse(400, <String, dynamic>{
        'error': 'query_token_forbidden',
        'message': 'Query parameter tokens are forbidden',
      });
    }
    final rawPath = request.uri.path;
    if (sidecarAbiDigest != null && rawPath == sidecarInternalAbiPath) {
      if (request.method != 'GET') {
        return const InjectionHttpResponse(405, <String, dynamic>{
          'error': 'method_not_allowed',
          'allow': 'GET',
        });
      }
      if (sidecarBootSecret != null && sidecarBootSecret!.isNotEmpty) {
        final gotSecret = request.headers.value(sidecarBootSecretHeader);
        if (gotSecret == null ||
            !_constantTimeEquals(gotSecret, sidecarBootSecret!)) {
          return const InjectionHttpResponse(401, <String, dynamic>{
            'error': 'unauthorized',
            'message': 'invalid sidecar boot secret',
          });
        }
      }
      return InjectionHttpResponse(200, <String, dynamic>{
        'abi_digest': sidecarAbiDigest,
      });
    }

    final normalized = _normalizePath(rawPath);
    if (normalized == null) {
      return const InjectionHttpResponse(404, <String, dynamic>{
        'error': 'not_found',
        'message': 'unknown path',
      });
    }
    final path = normalized.path;

    // Read paths are GET, resolve is POST. Any other verb on a read path is
    // rejected rather than tolerated: a POST or DELETE reaching /v1/bindings is
    // a caller trying to write, and answering it with anything except 405 --
    // including a friendly 200 that ignores the body -- would suggest the write
    // was accepted.
    if (normalized.management) {
      final allowedMethods = path == '/gateway'
          ? const <String>{'GET', 'PUT'}
          : path == '/gateway/candidates'
          ? const <String>{'POST'}
          : const <String>{'GET'};
      if (!allowedMethods.contains(request.method)) {
        return InjectionHttpResponse(405, <String, dynamic>{
          'error': 'method_not_allowed',
          'allow': allowedMethods.join(', '),
        });
      }
    } else {
      final expectedMethod = path == resolveInjectionsPath || path == corePath
          ? 'POST'
          : 'GET';
      if (request.method != expectedMethod) {
        return InjectionHttpResponse(405, <String, dynamic>{
          'error': 'method_not_allowed',
          'allow': expectedMethod,
        });
      }
    }

    // Version before auth: a version mismatch means the caller speaks a
    // different protocol, and reporting that is more useful than a 401 that
    // suggests a bad key.
    final apiVersionHeader = request.headers.value('X-Starry-Api-Version');
    if (normalized.gatewayPrefixed) {
      if (apiVersionHeader != null && apiVersionHeader != starryApiVersion) {
        return const InjectionHttpResponse(400, <String, dynamic>{
          'error': 'bad_request',
          'message': 'unsupported X-Starry-Api-Version',
        });
      }
    } else if (apiVersionHeader != starryApiVersion) {
      return const InjectionHttpResponse(400, <String, dynamic>{
        'error': 'bad_request',
        'message': 'unsupported or missing X-Starry-Api-Version',
      });
    }

    Object? authContext;
    var usedSidecarAuth = false;
    if (requestAuthorizer != null) {
      // Fail-closed (`B3-07.a`): whenever a restricted SidecarGrant authorizer
      // is configured, NEVER allow legacy static API keys to bypass it.
      usedSidecarAuth = true;
      final decision = await requestAuthorizer!(request, path);
      if (!decision.isAllowed) {
        return InjectionHttpResponse(decision.statusCode, <String, dynamic>{
          'error': decision.errorCode,
          if (decision.message != null) 'message': decision.message,
        });
      }
      authContext = decision.context;
    } else if (!allowLegacyApiKey) {
      return const InjectionHttpResponse(401, <String, dynamic>{
        'error': 'unauthorized',
        'message': 'restricted sidecar grant required',
      });
    } else {
      final gotAuth = request.headers.value('Authorization');
      if (gotAuth == null || !_constantTimeEquals(gotAuth, 'Bearer $apiKey')) {
        return const InjectionHttpResponse(401, <String, dynamic>{
          'error': 'unauthorized',
        });
      }
    }

    final response = normalized.management
        ? await gatewayManagementHandler!(request, path, authContext)
        : await runZoned(
            () => _dispatchAuthorized(
              request,
              path,
              gatewayPrefixed: normalized.gatewayPrefixed,
            ),
            zoneValues: {_injectionAuthKey: authContext},
          );
    if (usedSidecarAuth && postResponseAuthorizer != null) {
      final post = await postResponseAuthorizer!(request, path, authContext);
      if (!post.isAllowed) {
        return InjectionHttpResponse(post.statusCode, <String, dynamic>{
          'error': post.errorCode,
          if (post.message != null) 'message': post.message,
        });
      }
    }
    return response;
  }

  Future<InjectionHttpResponse> _dispatchAuthorized(
    HttpRequest request,
    String path, {
    required bool gatewayPrefixed,
  }) async {
    // Health carries no body, so the JSON content type and size checks below
    // would reject a perfectly well-formed probe.
    if (path == healthPath) {
      final health = await healthSource.health();
      return InjectionHttpResponse(200, health.toJson());
    }

    if (path == bindingsPath) {
      final view = await bindingsSource.read();
      // Additively report stored rows whose path key will not normalize on this
      // platform. They are silently skipped during resolution (or surface as
      // 409 when they recover to the request); this is the diagnostic surface
      // that makes the skipped ones visible without changing resolve. The
      // summary carries no path -- only a one-way id, a reason, and the profile
      // id.
      final body = view.toJson();
      body['ignoredBrokenBindings'] = summarizeIgnoredBrokenBindings(
        view,
      ).toJson();
      return InjectionHttpResponse(200, body);
    }

    // The body must actually be JSON. A caller sending form-encoded or plain text
    // is speaking a different protocol, and saying so beats letting `jsonDecode`
    // fail later with a vaguer message.
    if (!_isJsonContentType(request.headers.contentType)) {
      return InjectionHttpResponse(
        gatewayPrefixed ? 415 : 400,
        <String, dynamic>{
          'error': gatewayPrefixed ? 'unsupported_media_type' : 'bad_request',
          'message': 'Content-Type must be application/json',
        },
      );
    }

    final declared = request.headers.contentLength;
    if (declared > maxRequestBodyBytes) {
      await _drain(request);
      return const InjectionHttpResponse(413, <String, dynamic>{
        'error': 'payload_too_large',
      });
    }

    final body = await _readBody(request);
    if (body == null) {
      return const InjectionHttpResponse(413, <String, dynamic>{
        'error': 'payload_too_large',
      });
    }

    if (body.trim().isEmpty) {
      // An absent body is a caller bug, not "an empty request": answering 200
      // with an empty plan would make a broken host look like a host with
      // nothing bound, and that is exactly the kind of silent failure the
      // previous mock-based setup suffered from.
      return const InjectionHttpResponse(400, <String, dynamic>{
        'error': 'bad_request',
        'message': 'body is required',
      });
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      return const InjectionHttpResponse(400, <String, dynamic>{
        'error': 'bad_request',
        'message': 'body is not valid JSON',
      });
    }
    if (decoded is! Map) {
      return const InjectionHttpResponse(400, <String, dynamic>{
        'error': 'bad_request',
        'message': 'body must be a JSON object',
      });
    }

    if (path == corePath) {
      // Keep rejected snapshots in the normal envelope, but report a missing
      // native compiler as a service failure without returning its details.
      try {
        final resolver = coreSnapshotResolver ?? resolveSnapshotJson;
        final envelope =
            jsonDecode(await resolver(jsonEncode(decoded)))
                as Map<String, dynamic>;
        final error = envelope['error'];
        if (envelope['ok'] == false &&
            error is Map &&
            error['code'] == 'native_unavailable') {
          return const InjectionHttpResponse(503, <String, dynamic>{
            'error': 'native_unavailable',
          });
        }
        return InjectionHttpResponse(200, envelope);
      } on PromptCompilerFfiException catch (error) {
        if (error.code == 'native_unavailable') {
          return const InjectionHttpResponse(503, <String, dynamic>{
            'error': 'native_unavailable',
          });
        }
        rethrow;
      }
    }

    return handleResolve(
      Map<String, dynamic>.from(decoded),
      resolver,
      bindings: bindingsSource,
      assetProbe: assetProbe,
    );
  }

  /// Reads the body, refusing to *buffer* more than [maxRequestBodyBytes].
  ///
  /// Once the cap is passed the remaining bytes are still consumed but discarded:
  /// closing the response while the client is mid-upload resets the connection,
  /// and the caller would see a transport error instead of the 413 that tells it
  /// what actually went wrong. Memory stays bounded because nothing past the cap
  /// is retained.
  Future<String?> _readBody(HttpRequest request) async {
    final chunks = <List<int>>[];
    var total = 0;
    var overflowed = false;
    await for (final chunk in request) {
      total += chunk.length;
      if (total > maxRequestBodyBytes) {
        overflowed = true;
        chunks.clear();
        continue;
      }
      chunks.add(chunk);
    }
    if (overflowed) return null;
    return utf8.decode(chunks.expand((chunk) => chunk).toList());
  }

  /// Consumes and discards a request body we have already decided to reject.
  Future<void> _drain(HttpRequest request) async {
    try {
      await request.drain<void>();
    } catch (_) {
      // The caller may have hung up already; nothing to recover.
    }
  }

  /// Whether the declared media type is JSON.
  ///
  /// Only the media type is inspected; parameters such as `charset=utf-8` are
  /// accepted, since well-behaved clients routinely send them.
  static bool _isJsonContentType(ContentType? type) {
    if (type == null) return false;
    return type.mimeType.toLowerCase() == 'application/json';
  }

  static void _noopLog(String message) {}
}

/// Reports `ready` unconditionally, with no assets declared.
///
/// The fallback for a carrier that has no account to be signed out of: the only
/// way it can fail to serve is by not running, which a host observes as a
/// refused connection rather than as a status.
///
/// The zero counts are why this is only a fallback. A carrier that does know how
/// many assets it holds should pass its own source, otherwise a host renders
/// "connected, library empty" over a perfectly well-stocked binding — advice to
/// go import something the user already has.
class _AlwaysReadyHealthSource implements InjectionHealthSource {
  const _AlwaysReadyHealthSource();

  @override
  Future<InjectionHealth> health() async => const InjectionHealth.ready(
    account: InjectionHealthAccount(displayName: 'local', accountRef: 'local'),
    assets: InjectionHealthAssets(characterCards: 0, worldbooks: 0),
  );
}
