// HTTP contract tests: routing, auth, version, body limits and status mapping.
//
// These drive a real loopback socket rather than calling `handleResolve`
// directly, because several rules under test (loopback-only binding, body size
// cutoff, method rejection) exist only at the carrier boundary.

import 'dart:convert';
import 'dart:io';

import 'package:starry_domain_entities/starry_domain_entities.dart';
import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:test/test.dart';

import 'support/fake_asset_source.dart';
import 'support/test_entries.dart';

void main() {
  const apiKey = 'sk-starry-testkey';
  final now = DateTime.utc(2026, 1, 1);
  late StarryLocalInjectionServer server;
  late HttpClient client;

  setUp(() async {
    server = StarryLocalInjectionServer(
      resolver: InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{
            'card-a': testCard(name: 'Aria', description: 'guide', now: now),
          },
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(uid: '1', keys: <String>['dragon']),
                testEntry(uid: '2', keys: <String>['unicorn']),
              ],
            ),
            'budget-book': testBook(
              id: 'budget-book',
              now: now,
              entries: [
                testEntry(
                  uid: 'first',
                  content: 'lore',
                  constant: true,
                  budgetPriority: 10,
                ),
                testEntry(uid: 'second', content: 'more', constant: true),
              ],
            ),
          },
        ),
      ),
      apiKey: apiKey,
      // Port 0: let the OS pick, so tests never collide with a running service.
      port: 0,
    );
    await server.start();
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await server.stop();
  });

  Future<({int status, Map<String, dynamic>? json, String raw})> send({
    String method = 'POST',
    String path = resolveInjectionsPath,
    String? version = starryApiVersion,
    String? authorization,
    Object? body = const <String, dynamic>{},
    bool rawBody = false,
    String? rawText,
    // `'json'` sends application/json; any other non-null string is sent
    // verbatim as the media type; `null` sends no Content-Type at all.
    String? contentType = 'json',
  }) async {
    final uri = Uri.parse('http://127.0.0.1:${server.boundPort}$path');
    final request = await client.openUrl(method, uri);
    if (version != null) request.headers.set('X-Starry-Api-Version', version);
    request.headers.set('Authorization', authorization ?? 'Bearer $apiKey');
    if (contentType == 'json') {
      request.headers.contentType = ContentType.json;
    } else if (contentType != null) {
      request.headers.set('Content-Type', contentType);
    }
    if (rawBody) {
      request.write(rawText ?? '');
    } else if (body != null) {
      request.write(jsonEncode(body));
    }
    final response = await request.close();
    final text = await response.transform(utf8.decoder).join();
    Map<String, dynamic>? decoded;
    try {
      final parsed = jsonDecode(text);
      if (parsed is Map) decoded = Map<String, dynamic>.from(parsed);
    } catch (_) {
      decoded = null;
    }
    return (status: response.statusCode, json: decoded, raw: text);
  }

  group('routing', () {
    test('valid request resolves with 200 and the plan shape', () async {
      final response = await send(
        body: <String, dynamic>{
          'characterCardId': 'card-a',
          'worldbookIds': <String>['book-a'],
          'probe': 'tell me about the dragon',
        },
      );

      expect(response.status, 200);
      expect(response.json, isNotNull);
      expect((response.json!['card'] as Map)['name'], 'Aria');
      final entries = response.json!['entries'] as List;
      expect(entries, hasLength(1));
      expect((entries.single as Map)['book'], 'book-a');
      expect((entries.single as Map)['key'], 'dragon');
    });

    test('empty binding returns a null card and no entries', () async {
      final response = await send(body: <String, dynamic>{'probe': 'hello'});

      expect(response.status, 200);
      expect(response.json!['card'], isNull);
      expect(response.json!['entries'], isEmpty);
    });

    test('unknown path is 404', () async {
      final response = await send(path: '/v1/nope');
      expect(response.status, 404);
    });

    test('the retired plan path is gone', () async {
      expect((await send(path: '/v1/plan')).status, 404);
      expect((await send(path: '/v1/rewrite')).status, 404);
    });

    test('non-POST is rejected', () async {
      expect((await send(method: 'GET', body: null)).status, 405);
      expect((await send(method: 'PUT')).status, 405);
    });
  });

  group('HTTP/worker field boundary', () {
    test('installed edition addresses remain worker-only', () async {
      final digest = 'd' * 64;
      final response = await send(
        body: {
          'assetLocators': [
            'edition:$digest#character/23c1621c-a8a7-4eda-bcd6-b5ac0e20c5c6',
          ],
          'installedEditionId': digest,
          'snapshot': {
            'editionId': digest,
            'schemaVersion': 1,
            'assets': <Object>[],
          },
          'probe': 'dragon',
        },
      );
      expect(response.status, 400);
    });
    test('private worker inputs do not change the flat HTTP plan', () async {
      const body = <String, dynamic>{
        'characterCardId': 'card-a',
        'worldbookIds': ['book-a'],
        'probe': 'dragon',
      };
      const privateFields = <String, Object>{
        'messages': [
          {'role': 'user', 'content': 'unicorn'},
        ],
        'history': ['unicorn'],
        'worldInfo': {
          'history': ['unicorn'],
          'personaDescription': '',
          'appendableDepth': 1,
        },
        'snapshot': {
          'schemaVersion': 1,
          'accountId': 'fixture',
          'assets': <Object>[],
        },
        'request': {'characterCardId': 'other-card', 'probe': 'unrelated'},
        'localPrompt': {},
        'localPreset': {},
      };
      final baseline = await send(body: body);
      expect(baseline.status, 200);
      final plan = baseline.json!;
      expect(plan.keys, unorderedEquals(['card', 'entries', 'outcome']));
      expect((plan['entries'] as List).single, {
        'book': 'book-a',
        'uid': '1',
        'key': 'dragon',
        'content': 'entry content',
        'insertionOrder': 0,
      });
      for (final field in privateFields.entries) {
        final response = await send(body: {...body, field.key: field.value});
        expect(response.status, 200, reason: field.key);
        expect(response.json, plan, reason: field.key);
      }
      // A private envelope alone cannot select resources or trigger matching.
      final envelopeOnly = await send(body: privateFields);
      expect(envelopeOnly.status, 200);
      expect(envelopeOnly.json, {
        'card': null,
        'entries': <Object>[],
        'outcome': 'noBinding',
      });
    });

    test(
      'body exclusions replace identity dedupe without reallocating budget',
      () async {
        const body = <String, dynamic>{
          'characterCardId': 'card-a',
          'worldbookIds': ['budget-book'],
          'budget': {
            'contextWindow': 5,
            'currentEstimate': 0,
            'injectRatio': 1,
          },
          'alreadyInjected': ['budget-book:first'],
        };
        final legacy = await send(body: body);
        expect(legacy.status, 200);
        expect(legacy.json!['entries'], isEmpty);
        final versioned = await send(
          body: {...body, 'alreadyInjectedContent': <String>[]},
        );
        expect(versioned.status, 200);
        final entries = versioned.json!['entries'] as List;
        final digest = promptDigest('lore');
        expect(entries.single, {
          'book': 'budget-book',
          'uid': 'first',
          'content': 'lore',
          'contentDigest': digest,
          'insertionOrder': 0,
        });
        for (final tokenDigest in [digest, null]) {
          final duplicate = await send(
            body: {
              ...body,
              'alreadyInjectedContent': [
                jsonEncode(['budget-book', 'first', tokenDigest]),
              ],
            },
          );
          expect(duplicate.status, 200);
          expect(
            duplicate.json!['entries'],
            isEmpty,
            reason: 'the budget does not refill after exclusions',
          );
          expect(duplicate.json!['card'], versioned.json!['card']);
          expect(duplicate.json!['outcome'], 'resolved');
        }
      },
    );
  });

  group('core bridge', () {
    test(
      'a missing native compiler maps to 503 native_unavailable without body leaks',
      () async {
        final logs = <String>[];
        final unavailable = StarryLocalInjectionServer(
          resolver: InjectionResolver(assetSource: FakeAssetSource()),
          apiKey: apiKey,
          port: 0,
          logger: logs.add,
          // resolveSnapshotJson catches the FFI exception and returns this
          // envelope instead of throwing across the HTTP boundary.
          coreSnapshotResolver: (input) async => jsonEncode({
            'ok': false,
            'error': {
              'kind': 'native_unavailable',
              'code': 'native_unavailable',
              'message': 'private absolute path C:/secret',
            },
          }),
        );
        await unavailable.start();
        addTearDown(unavailable.stop);
        final request = await client.postUrl(
          Uri.parse('http://127.0.0.1:${unavailable.boundPort}$corePath'),
        );
        request.headers.set('X-Starry-Api-Version', starryApiVersion);
        request.headers.set('Authorization', 'Bearer $apiKey');
        request.headers.contentType = ContentType.json;
        request.write(
          jsonEncode(<String, dynamic>{'snapshot': <String, dynamic>{}}),
        );
        final response = await request.close();
        final text = await utf8.decoder.bind(response).join();
        expect(response.statusCode, 503);
        expect(jsonDecode(text), {'error': 'native_unavailable'});
        expect(logs.single, contains('status=503'));
        expect(logs.single, contains('error=native_unavailable'));
        expect(logs.single, isNot(contains('secret')));
      },
    );
    test(
      'the real snapshot resolver reports an unavailable compiler',
      () async {
        final temp = Directory.systemTemp.createTempSync('starry-core-no-ffi-');
        addTearDown(() => temp.deleteSync(recursive: true));
        final result = await Process.run(
          Platform.resolvedExecutable,
          [
            '--packages=.dart_tool/package_config.json',
            'test/support/core_missing_native_probe.dart',
          ],
          environment: {
            'STARRY_PROMPT_COMPILER_LIB':
                '${temp.path}${Platform.pathSeparator}not-found-compiler',
          },
        );
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      },
    );

    for (final operation in ['localPreset', 'localPrompt']) {
      test('snapshot bridge rejects $operation', () async {
        final response = await send(
          path: corePath,
          body: {
            operation: {'texts': <String>[], 'blocks': <Object>[]},
          },
        );
        expect(response.status, 200);
        expect(response.json!['ok'], false);
        expect((response.json!['error'] as Map)['kind'], 'invalid_input');
      });
    }

    test('a rejected core payload stays a 200 error envelope', () async {
      final response = await send(
        path: corePath,
        body: <String, dynamic>{'notACoreRequest': true},
      );

      expect(response.status, 200);
      expect(response.json!['ok'], false);
      expect((response.json!['error'] as Map)['kind'], 'invalid_input');
    });

    test('core is POST-only', () async {
      final response = await send(method: 'GET', path: corePath, body: null);

      expect(response.status, 405);
      expect((response.json!['allow'] as String).trim(), 'POST');
    });
  });

  group('auth and version', () {
    test('missing version is 400', () async {
      final response = await send(version: null);
      expect(response.status, 400);
      expect(response.json!['error'], 'bad_request');
    });

    test('wrong version is 400', () async {
      expect((await send(version: '2')).status, 400);
    });

    test('missing or wrong bearer is 401', () async {
      expect((await send(authorization: '')).status, 401);
      expect((await send(authorization: 'Bearer nope')).status, 401);
      expect((await send(authorization: 'Basic $apiKey')).status, 401);
    });

    test('version is checked before the key', () async {
      // A caller speaking another protocol should be told so, not sent chasing
      // a key problem it does not have.
      final response = await send(version: '9', authorization: 'Bearer nope');
      expect(response.status, 400);
    });

    test('responses advertise the protocol version', () async {
      final uri = Uri.parse(
        'http://127.0.0.1:${server.boundPort}$resolveInjectionsPath',
      );
      final request = await client.postUrl(uri);
      request.headers.set('X-Starry-Api-Version', starryApiVersion);
      request.headers.set('Authorization', 'Bearer $apiKey');
      request.write('{}');
      final response = await request.close();
      expect(response.headers.value('X-Starry-Api-Version'), starryApiVersion);
      await response.drain<void>();
    });
  });

  group('body handling', () {
    test('invalid JSON is 400', () async {
      final response = await send(rawBody: true, rawText: '{not json');
      expect(response.status, 400);
      expect(response.json!['message'], contains('valid JSON'));
    });

    test('non-object JSON is 400', () async {
      final response = await send(rawBody: true, rawText: '[1,2,3]');
      expect(response.status, 400);
    });

    test('an absent body is a caller error, not an empty request', () async {
      // 200-with-empty-plan here would be indistinguishable from "nothing bound",
      // hiding a broken caller behind a plausible-looking success.
      final response = await send(rawBody: true, rawText: '');
      expect(response.status, 400);
      expect(response.json!['message'], contains('required'));
    });

    test('bad field types are 400, not 500', () async {
      expect(
        (await send(body: <String, dynamic>{'worldbookIds': 'book-a'})).status,
        400,
      );
      expect((await send(body: <String, dynamic>{'probe': 42})).status, 400);
      expect(
        (await send(body: <String, dynamic>{'budget': 'lots'})).status,
        400,
      );
    });

    test('oversized bodies are refused', () async {
      final response = await send(
        rawBody: true,
        rawText: jsonEncode(<String, dynamic>{
          'probe': 'x' * (maxRequestBodyBytes + 64),
        }),
      );
      expect(response.status, 413);
    });

    test(
      'the 32 MiB envelope limit covers Content-Length and chunked bodies',
      () async {
        Future<int> postSpaces({
          required int length,
          required bool contentLength,
        }) async {
          final uri = Uri.parse(
            'http://127.0.0.1:${server.boundPort}$corePath',
          );
          final request = await client.postUrl(uri);
          request.headers.set('X-Starry-Api-Version', starryApiVersion);
          request.headers.set('Authorization', 'Bearer $apiKey');
          request.headers.contentType = ContentType.json;
          request.contentLength = contentLength ? length : -1;
          const chunk = 1 << 20;
          var remaining = length;
          while (remaining > 0) {
            final size = remaining < chunk ? remaining : chunk;
            request.add(List<int>.filled(size, 0x20));
            remaining -= size;
          }
          final response = await request.close();
          await response.drain<void>();
          return response.statusCode;
        }

        expect(
          await postSpaces(length: maxRequestBodyBytes, contentLength: true),
          400,
        );
        expect(
          await postSpaces(
            length: maxRequestBodyBytes + 1,
            contentLength: true,
          ),
          413,
        );
        expect(
          await postSpaces(length: maxRequestBodyBytes, contentLength: false),
          400,
        );
        expect(
          await postSpaces(
            length: maxRequestBodyBytes + 1,
            contentLength: false,
          ),
          413,
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test('a missing Content-Type is 400', () async {
      // A caller that does not declare JSON is speaking a different protocol;
      // saying so beats a vaguer parse failure later.
      final response = await send(contentType: null);
      expect(response.status, 400);
      expect(response.json!['message'], contains('Content-Type'));
    });

    test('a non-JSON Content-Type is 400', () async {
      expect((await send(contentType: 'text/plain')).status, 400);
      expect(
        (await send(contentType: 'application/x-www-form-urlencoded')).status,
        400,
      );
    });

    test('a charset parameter is accepted', () async {
      // Well-behaved clients routinely append charset; only the media type
      // matters.
      final response = await send(
        contentType: 'application/json; charset=utf-8',
        body: <String, dynamic>{'probe': 'hello'},
      );
      expect(response.status, 200);
    });

    test('the media type match is case-insensitive', () async {
      final response = await send(contentType: 'Application/JSON');
      expect(response.status, 200);
    });
  });

  group('request logging', () {
    test('logs shapes and counts but never content', () async {
      final logs = <String>[];
      final logged = StarryLocalInjectionServer(
        resolver: InjectionResolver(
          assetSource: FakeAssetSource(
            cards: <String, Character>{
              'card-a': testCard(
                name: 'Aria',
                description: 'a secret backstory',
                now: now,
              ),
            },
            books: <String, Worldbook>{
              'book-a': testBook(
                id: 'book-a',
                now: now,
                entries: [
                  testEntry(
                    uid: '1',
                    keys: <String>['dragon'],
                    content: 'confidential lore text',
                  ),
                ],
              ),
            },
          ),
        ),
        apiKey: apiKey,
        port: 0,
        logger: logs.add,
      );
      await logged.start();
      addTearDown(logged.stop);

      final uri = Uri.parse(
        'http://127.0.0.1:${logged.boundPort}$resolveInjectionsPath',
      );
      final request = await client.postUrl(uri);
      request.headers.set('X-Starry-Api-Version', starryApiVersion);
      request.headers.set('Authorization', 'Bearer $apiKey');
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode(<String, dynamic>{
          'characterCardId': 'card-a',
          'worldbookIds': <String>['book-a'],
          'probe': 'tell me about the dragon',
        }),
      );
      await (await request.close()).drain<void>();

      expect(logs, hasLength(1));
      final line = logs.single;
      // Metadata an operator needs to answer "why did nothing inject".
      expect(line, contains('status=200'));
      expect(line, contains('entries=1'));
      expect(line, contains('card=true'));
      expect(line, contains('path=$resolveInjectionsPath'));
      // Nothing private: not the probe, not the card, not the entry body, not
      // the key. This log should be safe to paste into a bug report.
      expect(line, isNot(contains('dragon')));
      expect(line, isNot(contains('confidential')));
      expect(line, isNot(contains('secret backstory')));
      expect(line, isNot(contains(apiKey)));
    });

    test('failures are logged with their error code, not their body', () async {
      final logs = <String>[];
      final logged = StarryLocalInjectionServer(
        resolver: InjectionResolver(assetSource: FakeAssetSource()),
        apiKey: apiKey,
        port: 0,
        logger: logs.add,
      );
      await logged.start();
      addTearDown(logged.stop);

      final uri = Uri.parse(
        'http://127.0.0.1:${logged.boundPort}$resolveInjectionsPath',
      );
      final request = await client.postUrl(uri);
      request.headers.set('Authorization', 'Bearer $apiKey');
      request.headers.contentType = ContentType.json;
      request.write('{}');
      await (await request.close()).drain<void>();

      expect(logs.single, contains('status=400'));
      expect(logs.single, contains('error=bad_request'));
    });
  });

  group('asset errors', () {
    test('unknown card is 404, never a silent substitution', () async {
      final response = await send(
        body: <String, dynamic>{'characterCardId': 'ghost'},
      );
      expect(response.status, 404);
      expect(response.json!['error'], 'not_found');
    });

    test('unknown worldbook is 404', () async {
      final response = await send(
        body: <String, dynamic>{
          'worldbookIds': <String>['ghost'],
        },
      );
      expect(response.status, 404);
    });
  });

  group('binding', () {
    test('serves on loopback only', () async {
      expect(server.isRunning, isTrue);
      final addresses = await InternetAddress.lookup(
        Platform.localHostname,
        type: InternetAddressType.IPv4,
      ).catchError((_) => <InternetAddress>[]);
      for (final address in addresses) {
        if (address.isLoopback) continue;
        await expectLater(
          Socket.connect(address, server.boundPort, timeout: _connectTimeout),
          throwsA(isA<SocketException>()),
          reason: 'must not be reachable on ${address.address}',
        );
      }
    });

    test('stop releases the port', () async {
      final port = server.boundPort;
      await server.stop();
      expect(server.isRunning, isFalse);
      await expectLater(
        Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
          timeout: _connectTimeout,
        ),
        throwsA(isA<SocketException>()),
      );
    });

    test(
      'a second bind on the same port fails instead of taking over',
      () async {
        final rival = StarryLocalInjectionServer(
          resolver: InjectionResolver(assetSource: FakeAssetSource()),
          apiKey: apiKey,
          port: server.boundPort,
        );
        await expectLater(rival.start(), throwsA(isA<SocketException>()));
      },
    );
  });

  group('socket error diagnostics', () {
    test('an OSError keeps its type and numeric code, message sanitized', () {
      const os = OSError(
        'An operation was attempted on a non-socket object',
        10038,
      );

      expect(
        StarryLocalInjectionServer.describeSocketError(os),
        'OSError code=10038 '
        'message=An operation was attempted on a non-socket object',
      );
    });

    test('a SocketException surfaces its wrapped osError code', () {
      const os = OSError('Connection reset by peer', 10054);
      const wrapped = SocketException('read failed', osError: os);

      final line = StarryLocalInjectionServer.describeSocketError(wrapped);

      // The old behaviour collapsed this to the bare string 'socket error',
      // which is exactly the signal that vanished. Type and code are kept; the
      // generic (path-free) message survives sanitization.
      expect(line, contains('SocketException'));
      expect(line, contains('code=10054'));
      expect(line, contains('Connection reset by peer'));
      expect(line, isNot('socket error'));
    });

    test('an absolute path in an OSError message is redacted, code kept', () {
      const os = OSError('read failed at C:\\secret\\x code 5', 5);

      final line = StarryLocalInjectionServer.describeSocketError(os);

      // Numeric code and type survive; the path -- and anything inside it, like
      // the username -- must not appear on the diagnostics line.
      expect(line, contains('OSError'));
      expect(line, contains('code=5'));
      expect(line, contains('<path>'));
      expect(line, isNot(contains(r'C:\secret')));
      expect(line, isNot(contains('secret')));
    });

    test('a multiline message is collapsed to a single line', () {
      const os = OSError('first line\nsecond line', 2);

      final line = StarryLocalInjectionServer.describeSocketError(os);

      expect(line, contains('code=2'));
      expect(line, isNot(contains('\n')));
    });

    test(
      'an unknown error keeps its runtime type and never carries a path',
      () {
        final line = StarryLocalInjectionServer.describeSocketError(
          StateError('something at C:\\Users\\example\\secret went wrong'),
        );

        // Fallback is the type, never the message: a diagnostics line must not
        // grow an absolute filesystem path by accident.
        expect(line, 'StateError');
        expect(line, isNot(contains(r'C:\')));
      },
    );
  });
}

const Duration _connectTimeout = Duration(seconds: 2);
