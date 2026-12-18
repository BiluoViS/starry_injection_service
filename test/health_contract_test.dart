// Health endpoint contract.
//
// The rule under test throughout: a reachable service answers 200 even when it
// cannot serve resolve. "Signed out" is a business state in the body, not a
// transport failure — see the reasoning in `protocol/health.dart`.

import 'dart:convert';
import 'dart:io';

import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:starry_domain_entities/starry_domain_entities.dart';
import 'package:test/test.dart';

import 'support/fake_asset_source.dart';
import 'support/test_entries.dart';

void main() {
  const apiKey = 'sk-starry-healthkey';
  final now = DateTime.utc(2026, 1, 1);
  late HttpClient client;

  setUp(() => client = HttpClient());
  tearDown(() => client.close(force: true));

  Future<StarryLocalInjectionServer> startServer({
    InjectionHealthSource? healthSource,
    bool signedIn = true,
  }) async {
    final server = StarryLocalInjectionServer(
      resolver: InjectionResolver(
        assetSource: FakeAssetSource(
          signedIn: signedIn,
          cards: <String, Character>{
            'card-a': testCard(name: 'Aria', description: 'guide', now: now),
          },
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(uid: '1', keys: <String>['dragon']),
              ],
            ),
          },
        ),
      ),
      apiKey: apiKey,
      port: 0,
      healthSource: healthSource,
    );
    await server.start();
    return server;
  }

  Future<({int status, Map<String, dynamic>? json})> get(
    StarryLocalInjectionServer server, {
    String path = healthPath,
    String method = 'GET',
    String? version = starryApiVersion,
    String? authorization,
  }) async {
    final uri = Uri.parse('http://127.0.0.1:${server.boundPort}$path');
    final request = await client.openUrl(method, uri);
    if (version != null) request.headers.set('X-Starry-Api-Version', version);
    request.headers.set('Authorization', authorization ?? 'Bearer $apiKey');
    final response = await request.close();
    final raw = await response.transform(utf8.decoder).join();
    Map<String, dynamic>? json;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) json = Map<String, dynamic>.from(decoded);
    } on FormatException {
      json = null;
    }
    return (status: response.statusCode, json: json);
  }

  group('health', () {
    test('reports ready with account and asset counts', () async {
      final server = await startServer(
        healthSource: FakeHealthSource(
          const InjectionHealth.ready(
            account: InjectionHealthAccount(
              displayName: '宋俊锋',
              accountRef: 'a1b2c3d4',
            ),
            assets: InjectionHealthAssets(characterCards: 12, worldbooks: 4),
          ),
        ),
      );
      addTearDown(server.stop);

      final response = await get(server);

      expect(response.status, 200);
      expect(response.json!['status'], 'ready');
      expect(response.json!['account'], <String, dynamic>{
        'displayName': '宋俊锋',
        'accountRef': 'a1b2c3d4',
      });
      expect(response.json!['assets'], <String, dynamic>{
        'characterCards': 12,
        'worldbooks': 4,
      });
    });

    test(
      'serving from the device library reports ready with no account',
      () async {
        // Readiness is about assets, not identity. A card imported while signed
        // out lives in the device library and can be injected, so reporting
        // `not-signed-in` here would tell the user to log in to fix something
        // that already works. `account` is absent rather than blank: there is no
        // account to name, and a placeholder name would claim otherwise.
        final server = await startServer(
          healthSource: FakeHealthSource(
            const InjectionHealth.ready(
              assets: InjectionHealthAssets(characterCards: 3, worldbooks: 1),
            ),
          ),
        );
        addTearDown(server.stop);

        final response = await get(server);

        expect(response.status, 200);
        expect(response.json!['status'], 'ready');
        expect(response.json!.containsKey('account'), isFalse);
        expect(response.json!['assets'], <String, dynamic>{
          'characterCards': 3,
          'worldbooks': 1,
        });
      },
    );

    test('signed out answers 200, not 401', () async {
      // The whole reason the service outlives the session: a 401 here would be
      // classified by the host as "key revoked", sending the user to
      // re-authorize when they simply need to log in.
      final server = await startServer(
        healthSource: FakeHealthSource(const InjectionHealth.notSignedIn()),
      );
      addTearDown(server.stop);

      final response = await get(server);

      expect(response.status, 200);
      expect(response.json!['status'], 'not-signed-in');
      expect(response.json!.containsKey('account'), isFalse);
      expect(response.json!.containsKey('assets'), isFalse);
    });

    test('an empty library still reports ready, with zero counts', () async {
      // "Connected but nothing imported" must be distinguishable from "not
      // connected"; both would otherwise look like an absent injection.
      final server = await startServer(
        healthSource: FakeHealthSource(
          const InjectionHealth.ready(
            account: InjectionHealthAccount(
              displayName: 'new user',
              accountRef: 'ffffffff',
            ),
            assets: InjectionHealthAssets(characterCards: 0, worldbooks: 0),
          ),
        ),
      );
      addTearDown(server.stop);

      final response = await get(server);

      expect(response.json!['status'], 'ready');
      expect(response.json!['assets'], <String, dynamic>{
        'characterCards': 0,
        'worldbooks': 0,
      });
    });

    test('rejects a missing or wrong bearer key', () async {
      final server = await startServer(
        healthSource: FakeHealthSource(const InjectionHealth.notSignedIn()),
      );
      addTearDown(server.stop);

      final wrong = await get(server, authorization: 'Bearer nope');
      expect(wrong.status, 401);
      expect(wrong.json!['error'], 'unauthorized');

      final missing = await get(server, authorization: '');
      expect(missing.status, 401);
    });

    test('requires the protocol version header', () async {
      final server = await startServer();
      addTearDown(server.stop);

      final response = await get(server, version: null);

      expect(response.status, 400);
      expect(response.json!['error'], 'bad_request');
    });

    test('rejects non-GET methods', () async {
      final server = await startServer();
      addTearDown(server.stop);

      final response = await get(server, method: 'POST');

      expect(response.status, 405);
    });

    test('is not consulted for unknown paths', () async {
      final health = FakeHealthSource(const InjectionHealth.notSignedIn());
      final server = await startServer(healthSource: health);
      addTearDown(server.stop);

      final response = await get(server, path: '/v1/healthz');

      expect(response.status, 404);
      expect(health.calls, 0);
    });

    test('defaults to ready when no source is supplied', () async {
      // `bin/serve.dart` and the tests read assets off disk: there is no session
      // to lose, so the default must not claim to be signed out.
      final server = await startServer();
      addTearDown(server.stop);

      final response = await get(server);

      expect(response.status, 200);
      expect(response.json!['status'], 'ready');
    });

    test('native readiness failure prevents the server from binding', () async {
      final server = StarryLocalInjectionServer(
        resolver: InjectionResolver(assetSource: FakeAssetSource()),
        apiKey: apiKey,
        port: 0,
        nativeReadiness: () => throw const PromptCompilerFfiException(
          'native_unavailable',
          'missing compiler',
        ),
      );
      await expectLater(
        server.start(),
        throwsA(
          isA<PromptCompilerFfiException>().having(
            (error) => error.code,
            'code',
            'native_unavailable',
          ),
        ),
      );
      expect(server.isRunning, isFalse);
    });
  });

  group('resolve while signed out', () {
    test('answers 401 not_signed_in rather than 404', () async {
      // 404 would say "that card is gone" about a card that may well exist,
      // sending the user to hunt for a deleted asset instead of signing in.
      final server = await startServer(signedIn: false);
      addTearDown(server.stop);

      final uri = Uri.parse(
        'http://127.0.0.1:${server.boundPort}$resolveInjectionsPath',
      );
      final request = await client.postUrl(uri);
      request.headers.set('X-Starry-Api-Version', starryApiVersion);
      request.headers.set('Authorization', 'Bearer $apiKey');
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode(<String, dynamic>{
          'characterCardId': 'card-a',
          'worldbookIds': <String>['book-a'],
          'probe': 'dragon',
        }),
      );
      final response = await request.close();
      final raw = await response.transform(utf8.decoder).join();
      final json = Map<String, dynamic>.from(jsonDecode(raw) as Map);

      expect(response.statusCode, 401);
      expect(json['error'], 'not_signed_in');
    });
  });
}
