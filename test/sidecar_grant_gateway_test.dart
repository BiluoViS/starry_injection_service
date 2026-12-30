import 'dart:convert';
import 'dart:io';

import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:test/test.dart';

class _EmptyAssetSource implements InjectionAssetSource {
  @override
  Future<InjectionBinding> load({
    required String characterCardId,
    required List<String> worldbookIds,
  }) async => const InjectionBinding(card: null, worldbooks: []);
}

class _CountingHealthSource implements InjectionHealthSource {
  int calls = 0;
  Object? lastContext;

  @override
  Future<InjectionHealth> health() async {
    calls++;
    await Future<void>.delayed(Duration.zero);
    lastContext = currentInjectionAuthContext;
    return const InjectionHealth.ready(
      account: InjectionHealthAccount(
        displayName: 'TestUser',
        accountRef: 'ref-1',
      ),
      assets: InjectionHealthAssets(characterCards: 2, worldbooks: 1),
    );
  }
}

void main() {
  group('StarryLocalInjectionServer Rust restricted grant & /internal/abi', () {
    const abiDigest = 'abi-test-digest-dsh-v1';
    const bootSecret = 'boot-secret-ephemeral-123';
    const legacyKey = 'legacy-static-key-must-be-rejected';

    Future<({int status, Map<String, dynamic> body, HttpHeaders headers})> send(
      int port,
      String method,
      String path, {
      Map<String, String> headers = const {},
      Object? jsonBody,
    }) async {
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      try {
        final req = await client.openUrl(
          method,
          Uri.parse('http://127.0.0.1:$port$path'),
        );
        headers.forEach(req.headers.set);
        if (jsonBody != null) {
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode(jsonBody));
        }
        final resp = await req.close();
        final text = await utf8.decodeStream(resp);
        return (
          status: resp.statusCode,
          body: jsonDecode(text) as Map<String, dynamic>,
          headers: resp.headers,
        );
      } finally {
        client.close(force: true);
      }
    }

    test(
      '/internal/abi enforces boot secret and GET-only when configured',
      () async {
        final server = StarryLocalInjectionServer(
          resolver: InjectionResolver(assetSource: _EmptyAssetSource()),
          apiKey: legacyKey,
          port: 0,
          sidecarAbiDigest: abiDigest,
          sidecarBootSecret: bootSecret,
          enableGatewayPrefix: true,
          allowLegacyApiKey: false,
          requestAuthorizer: (_, _) async =>
              const InjectionAuthDecision.allowed(),
        );
        await server.start();
        addTearDown(server.stop);

        final badSecret = await send(
          server.boundPort,
          'GET',
          sidecarInternalAbiPath,
          headers: const {sidecarBootSecretHeader: 'wrong'},
        );
        expect(badSecret.status, 401);

        final wrongMethod = await send(
          server.boundPort,
          'POST',
          sidecarInternalAbiPath,
          headers: const {sidecarBootSecretHeader: bootSecret},
        );
        expect(wrongMethod.status, 405);

        final ok = await send(
          server.boundPort,
          'GET',
          sidecarInternalAbiPath,
          headers: const {sidecarBootSecretHeader: bootSecret},
        );
        expect(ok.status, 200);
        expect(ok.body['abi_digest'], abiDigest);
        expect(ok.headers.value(sidecarAbiDigestHeader), abiDigest);
      },
    );

    test(
      'strict Rust grant mode rejects legacy apiKey and enforces pre + post revocation',
      () async {
        final health = _CountingHealthSource();
        var revokedPre = false;
        var revokedMidFlight = false;

        final server = StarryLocalInjectionServer(
          resolver: InjectionResolver(assetSource: _EmptyAssetSource()),
          apiKey: legacyKey,
          port: 0,
          healthSource: health,
          sidecarAbiDigest: abiDigest,
          sidecarBootSecret: bootSecret,
          enableGatewayPrefix: true,
          allowLegacyApiKey: false,
          requestAuthorizer: (request, normalizedPath) async {
            if (revokedPre) {
              return const InjectionAuthDecision.denied(
                statusCode: 403,
                errorCode: 'authorization_revoked',
                message: 'revoked before execution',
              );
            }
            if (request.headers.value(sidecarGrantHeader) != 'valid-grant') {
              return const InjectionAuthDecision.denied(
                statusCode: 401,
                errorCode: 'unauthorized',
                message: 'missing grant',
              );
            }
            return const InjectionAuthDecision.allowed(context: 'grant-ctx-1');
          },
          postResponseAuthorizer: (request, normalizedPath, authContext) async {
            expect(authContext, 'grant-ctx-1');
            if (revokedMidFlight) {
              return const InjectionAuthDecision.denied(
                statusCode: 403,
                errorCode: 'authorization_revoked',
                message: 'revoked before disclosure',
              );
            }
            return const InjectionAuthDecision.allowed();
          },
        );
        await server.start();
        addTearDown(server.stop);

        // 1. Legacy static Bearer API key MUST be rejected when allowLegacyApiKey=false.
        final legacyResp = await send(
          server.boundPort,
          'GET',
          '/v1/health',
          headers: const {
            'X-Starry-Api-Version': '1',
            'Authorization': 'Bearer $legacyKey',
          },
        );
        expect(legacyResp.status, 401);
        expect(health.calls, 0);

        // 2. Direct /v1/health with valid restricted grant succeeds and echoes request id.
        final directOk = await send(
          server.boundPort,
          'GET',
          '/v1/health',
          headers: const {
            'X-Starry-Api-Version': '1',
            sidecarGrantHeader: 'valid-grant',
            starryRequestIdHeader: 'req-direct-1',
          },
        );
        expect(directOk.status, 200);
        expect(directOk.body['status'], 'ready');
        expect(directOk.headers.value(starryRequestIdHeader), 'req-direct-1');
        expect(health.calls, 1);
        expect(health.lastContext, 'grant-ctx-1');
        expect(currentInjectionAuthContext, isNull);

        // 3. Rust-proxied `/api/workspace/v1/gateway/inject` succeeds with empty plan.
        final gwInject = await send(
          server.boundPort,
          'POST',
          '/api/workspace/v1/gateway/inject',
          headers: const {
            sidecarGrantHeader: 'valid-grant',
            starryRequestIdHeader: 'req-gw-1',
          },
          jsonBody: const <String, Object?>{},
        );
        expect(gwInject.status, 200);
        expect(gwInject.body['card'], isNull);
        expect(gwInject.body['entries'], isEmpty);
        expect(gwInject.headers.value(starryRequestIdHeader), 'req-gw-1');

        // 4. Mid-flight revocation blocks disclosure after healthSource runs.
        revokedMidFlight = true;
        final midFlightRevoked = await send(
          server.boundPort,
          'GET',
          '/api/workspace/v1/gateway/v1/health',
          headers: const {
            sidecarGrantHeader: 'valid-grant',
            starryRequestIdHeader: 'req-mid-1',
          },
        );
        expect(midFlightRevoked.status, 403);
        expect(midFlightRevoked.body['error'], 'authorization_revoked');
        expect(midFlightRevoked.body.containsKey('account'), isFalse);
        expect(health.calls, 2);

        // 5. Pre-request revocation blocks before touching healthSource.
        revokedMidFlight = false;
        revokedPre = true;
        final preRevoked = await send(
          server.boundPort,
          'GET',
          '/v1/health',
          headers: const {
            'X-Starry-Api-Version': '1',
            sidecarGrantHeader: 'valid-grant',
          },
        );
        expect(preRevoked.status, 403);
        expect(preRevoked.body['error'], 'authorization_revoked');
        expect(health.calls, 2);
      },
    );

    test(
      'default legacy mode keeps /internal/abi and /api/workspace/v1/gateway/* as 404',
      () async {
        final server = StarryLocalInjectionServer(
          resolver: InjectionResolver(assetSource: _EmptyAssetSource()),
          apiKey: legacyKey,
          port: 0,
        );
        await server.start();
        addTearDown(server.stop);

        final abi = await send(server.boundPort, 'GET', sidecarInternalAbiPath);
        expect(abi.status, 404);
        final gw = await send(
          server.boundPort,
          'POST',
          '/api/workspace/v1/gateway/inject',
          jsonBody: const <String, Object?>{},
        );
        expect(gw.status, 404);
      },
    );

    test(
      'B3-07.a: requestAuthorizer cannot be bypassed by legacy static API key even when allowLegacyApiKey defaults to true',
      () async {
        final health = _CountingHealthSource();
        var authCalls = 0;
        final server = StarryLocalInjectionServer(
          resolver: InjectionResolver(assetSource: _EmptyAssetSource()),
          apiKey: legacyKey,
          port: 0,
          healthSource: health,
          requestAuthorizer: (req, path) async {
            authCalls++;
            return const InjectionAuthDecision.denied(
              statusCode: 401,
              errorCode: 'unauthorized',
              message: 'restricted sidecar grant required',
            );
          },
        );
        await server.start();
        addTearDown(server.stop);

        final bypassAttempt = await send(
          server.boundPort,
          'GET',
          '/v1/health',
          headers: const {
            'X-Starry-Api-Version': '1',
            'Authorization': 'Bearer $legacyKey',
          },
        );
        expect(bypassAttempt.status, 401);
        expect(authCalls, 1);
        expect(health.calls, 0);
      },
    );
  });
}
