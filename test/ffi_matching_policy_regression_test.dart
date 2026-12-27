import 'dart:convert';
import 'dart:io';

import 'package:starry_character_card_codec/starry_character_card_codec.dart';
import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:starry_injection_service/starry_injection_service_dev.dart';
import 'package:test/test.dart';

import 'support/fake_asset_source.dart';
import 'support/test_entries.dart';

const _apiKey = 'sk-starry-regression-fixture';

Future<({int status, Map<String, dynamic> body})> _resolveHttp(
  InjectionResolver resolver,
  Map<String, dynamic> body,
) async {
  final server = StarryLocalInjectionServer(
    resolver: resolver,
    apiKey: _apiKey,
    port: 0,
  );
  final client = HttpClient();
  await server.start();
  try {
    final request = await client.postUrl(
      Uri.parse('http://127.0.0.1:${server.boundPort}$resolveInjectionsPath'),
    );
    request.headers.set('X-Starry-Api-Version', starryApiVersion);
    request.headers.set('Authorization', 'Bearer $_apiKey');
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(body));
    final response = await request.close();
    return (
      status: response.statusCode,
      body:
          jsonDecode(await response.transform(utf8.decoder).join())
              as Map<String, dynamic>,
    );
  } finally {
    client.close(force: true);
    await server.stop();
  }
}

List<Map<String, dynamic>> _entries(Map<String, dynamic> result) =>
    (result['entries'] as List).cast<Map<String, dynamic>>();

Future<FileInjectionAssetSource> _fileSource(
  List<Map<String, dynamic>> entries,
) async {
  final temp = Directory.systemTemp.createTempSync('starry-ffi-policy-');
  addTearDown(() => temp.deleteSync(recursive: true));
  File('${temp.path}/book.json').writeAsStringSync(
    jsonEncode({'name': 'Policy fixture', 'entries': entries}),
  );
  File('${temp.path}/binding.json').writeAsStringSync(
    jsonEncode({
      'worldbooks': [
        {'id': 'book', 'file': 'book.json'},
      ],
    }),
  );
  return FileInjectionAssetSource.fromBindingFile(
    '${temp.path}/binding.json',
    parser: CardParseService(),
  );
}

Map<String, dynamic> _bookRequest(String probe) => {
  'worldbookIds': ['book'],
  'probe': probe,
};

Map<String, dynamic> _probabilityEntry(String uid, int probability) => {
  'uid': uid,
  'content': '$uid content',
  'keys': ['anchor'],
  'enabled': true,
  'probability': probability,
  'use_probability': true,
};

void main() {
  test(
    'flat HTTP shares recursion without broadening declared scan sources',
    () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: {'card-a': testCard(now: testEpoch, description: 'zebra')},
          books: {
            'book': testBook(
              id: 'book',
              now: testEpoch,
              recursiveScanning: true,
              maxRecursionDepth: 3,
              entries: [
                testEntry(uid: 'a', keys: ['alpha'], content: 'beta'),
                testEntry(
                  uid: 'b',
                  keys: ['beta'],
                  content: 'leaf',
                  extensions: {
                    'targetingPolicy': {
                      'scanSources': ['history'],
                    },
                  },
                ),
                testEntry(uid: 'default-card-negative', keys: ['zebra']),
                testEntry(
                  uid: 'card-positive',
                  keys: ['zebra'],
                  content: 'card match',
                  extensions: {
                    'targetingPolicy': {
                      'scanSources': ['character_description'],
                    },
                  },
                ),
                testEntry(
                  uid: 'card-scope-negative',
                  keys: ['beta'],
                  extensions: {
                    'targetingPolicy': {
                      'scanSources': ['character_description'],
                    },
                  },
                ),
              ],
            ),
          },
        ),
      );
      final response = await _resolveHttp(resolver, {
        ..._bookRequest('alpha'),
        'characterCardId': 'card-a',
      });
      expect(response.status, 200, reason: '${response.body}');
      expect(_entries(response.body).map((entry) => entry['uid']), [
        'a',
        'b',
        'card-positive',
      ]);
    },
  );

  test(
    'ordinary probability requests use real entropy and never fail matching',
    () async {
      final resolver = InjectionResolver(
        assetSource: await _fileSource([_probabilityEntry('middle', 50)]),
      );
      for (var turn = 0; turn < 3; turn++) {
        final response = await _resolveHttp(resolver, _bookRequest('anchor'));
        expect(response.status, 200, reason: '${response.body}');
        final uids = _entries(
          response.body,
        ).map((entry) => entry['uid']).toList();
        expect(uids, anyOf(isEmpty, equals(['middle'])));
      }
    },
  );

  test(
    'seeded probability preserves both outcomes and 0/100 boundaries',
    () async {
      final source = await _fileSource([
        _probabilityEntry('never', 0),
        _probabilityEntry('middle', 50),
        _probabilityEntry('always', 100),
      ]);
      // Existing native SplitMix64 draws for seeds 0 and 1 are 35 and 65.
      // Inject only the source of entropy, not a fake matcher or probability.
      for (final (seed, expected) in [
        (0, ['middle', 'always']),
        (1, ['always']),
      ]) {
        var seedCalls = 0;
        final resolver = InjectionResolver(
          assetSource: source,
          matchRandomSeed: () {
            seedCalls++;
            return seed;
          },
        );
        final response = await _resolveHttp(resolver, _bookRequest('anchor'));
        expect(response.status, 200, reason: '${response.body}');
        expect(_entries(response.body).map((entry) => entry['uid']), expected);
        expect(seedCalls, 1);
      }
    },
  );

  test(
    'snapshot resolve preserves original book/UID pairs and response order',
    () async {
      const card = 'account:fixture#character/card';
      const first = 'account:fixture#worldbook/a';
      const second = 'account:fixture#worldbook/a:b';
      Future<List<Map<String, dynamic>>> resolve(String probe) async {
        final input = {
          'snapshot': {
            'schemaVersion': 1,
            'accountId': '1001',
            'assets': [
              {
                'locator': card,
                'content': {'id': 'card', 'name': 'Ada'},
              },
              for (final (locator, id, uid, key, body) in [
                (first, 'a', 'b:c', 'alpha', 'first lore'),
                (second, 'a:b', 'c', 'beta', 'second lore'),
              ])
                {
                  'locator': locator,
                  'content': {
                    'id': id,
                    'name': 'Lore',
                    'entries': [
                      {
                        'worldbook_id': id,
                        'entry_uid': uid,
                        'keys': [key],
                        'content': body,
                        'enabled': true,
                        'use_probability': false,
                      },
                    ],
                  },
                },
            ],
          },
          'request': {
            'assetLocators': [card, first, second],
            'probe': probe,
          },
        };
        final envelope =
            jsonDecode(await resolveSnapshotJson(jsonEncode(input)))
                as Map<String, dynamic>;
        expect(envelope['ok'], isTrue, reason: '$envelope');
        return _entries(envelope['result'] as Map<String, dynamic>);
      }

      expect(
        (await resolve('beta')).map((e) => (e['book'], e['uid'], e['content'])),
        [(second, 'c', 'second lore')],
      );
      expect(
        (await resolve(
          'alpha beta',
        )).map((e) => (e['book'], e['uid'], e['content'])),
        [(first, 'b:c', 'first lore'), (second, 'c', 'second lore')],
      );
    },
  );

  test(
    'snapshot probability is accepted without an exhausted random tape',
    () async {
      final input = {
        'snapshot': {
          'schemaVersion': 1,
          'accountId': '1001',
          'assets': [
            {
              'locator': 'account:fixture#character/card',
              'content': {'id': 'card', 'name': 'Ada'},
            },
            {
              'locator': 'account:fixture#worldbook/book',
              'content': {
                'id': 'book',
                'name': 'Lore',
                'entries': [
                  {
                    'worldbook_id': 'book',
                    'entry_uid': 'middle',
                    'keys': ['anchor'],
                    'content': 'middle content',
                    'enabled': true,
                    'probability': 50,
                    'use_probability': true,
                  },
                ],
              },
            },
          ],
        },
        'request': {
          'assetLocators': [
            'account:fixture#character/card',
            'account:fixture#worldbook/book',
          ],
          'probe': 'anchor',
        },
        'worldInfo': {
          'history': ['anchor'],
          'appendableDepth': 1,
          'personaDescription': '',
        },
      };
      final envelope =
          jsonDecode(await resolveSnapshotJson(jsonEncode(input)))
              as Map<String, dynamic>;
      expect(envelope['ok'], isTrue, reason: '$envelope');
      final uids = _entries(
        envelope['result'] as Map<String, dynamic>,
      ).map((entry) => entry['uid']).toList();
      expect(uids, anyOf(isEmpty, equals(['middle'])));
    },
  );

  test('file targeting groups must all occur in one sentence', () async {
    final source = await _fileSource([
      {
        'uid': 'group',
        'keys': ['alpha'],
        'content': 'group lore',
        'enabled': true,
        'use_probability': false,
        'extensions': {
          'targetingPolicy': {
            'requiredTermGroups': [
              ['alpha'],
              ['castle', 'fortress'],
            ],
          },
        },
      },
    ]);
    // Verify the actual file adapter carried the authored policy into the
    // same resolver this test drives over real loopback HTTP.
    final binding = await source.load(
      characterCardId: '',
      worldbookIds: ['book'],
    );
    expect(
      binding
          .worldbooks
          .single
          .book
          .entries
          .single
          .extensions['targetingPolicy'],
      {
        'requiredTermGroups': [
          ['alpha'],
          ['castle', 'fortress'],
        ],
      },
    );
    final resolver = InjectionResolver(assetSource: source);
    for (final (probe, expected) in [
      ('alpha', <String>[]),
      ('alpha castle', ['group']),
      ('alpha fortress', ['group']),
      ('alpha. castle', <String>[]),
    ]) {
      final response = await _resolveHttp(resolver, _bookRequest(probe));
      expect(response.status, 200, reason: '${response.body}');
      expect(
        _entries(response.body).map((entry) => entry['uid']),
        expected,
        reason: probe,
      );
    }
  });
}
