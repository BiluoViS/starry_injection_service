// Service-layer wiring for lexical recall: book-level thresholds, the host
// override, and the decision log.
//
// The channel's algorithm is the compiler's and is tested there. What matters here
// is that the service reads the right thresholds, merges several books the way the
// contract promises, lets a host tune reach, and never changes the wire shape.
//
// There is deliberately no on/off test, because there is no switch: recall repairs
// Chinese keyword matching, so the tests below assert it runs *unconditionally* and
// that a stale `enabled` is rejected rather than honored.

import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:starry_prompt_compiler/starry_prompt_compiler.dart';
import 'package:test/test.dart';

import 'support/fake_asset_source.dart';
import 'support/test_entries.dart';

/// A book whose entry the keyword path cannot reach: the author wrote the long
/// form 「米雪儿的父亲」 while the probe says 「你父亲怎么了」.
Worldbook _bookWithLongKey({
  required DateTime now,
  String id = 'book',
  Map<String, dynamic> extensions = const <String, dynamic>{},
}) {
  return testBook(
    id: id,
    now: now,
    extensions: extensions,
    entries: <WorldbookEntry>[
      testEntry(
        uid: '1',
        bookId: id,
        keys: const <String>['米雪儿的父亲'],
        content: '关于父亲的记载。',
      ),
    ],
  );
}

ResolveInjectionsRequest _request({
  String probe = '你父亲怎么了',
  List<String> books = const <String>['book'],
  ResolveInjectionsRecall? recall,
}) {
  return ResolveInjectionsRequest(
    characterCardId: 'card-a',
    worldbookIds: books,
    probe: probe,
    recall: recall,
  );
}

void main() {
  final now = testEpoch;

  group('recall always runs', () {
    test('a book that configures nothing still gets recall', () async {
      // The reason there is no switch: a user cannot perceive that an entry failed
      // to fire — there is no error, just a character that seems not to know its
      // own backstory — so nobody would ever go turn this on.
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{'card-a': testCard(now: now)},
          books: <String, Worldbook>{'book': _bookWithLongKey(now: now)},
        ),
      );
      final result = await resolver.resolve(_request());
      expect(result.entries, hasLength(1));
      expect(result.entries.single.key, '米雪儿的父亲');
    });

    test('a book cannot opt out with the removed field', () async {
      // `semanticRecall` used to disable the channel. It is now ignored: an author
      // following SillyTavern habits does not know the field exists, and honoring a
      // stray copy of it would silently break their book's Chinese matching.
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{'card-a': testCard(now: now)},
          books: <String, Worldbook>{
            'book': _bookWithLongKey(
              now: now,
              extensions: const <String, dynamic>{
                'recallPolicy': <String, dynamic>{'semanticRecall': false},
              },
            ),
          },
        ),
      );
      final result = await resolver.resolve(_request());
      expect(
        result.entries,
        hasLength(1),
        reason: 'a leftover semanticRecall must not disable matching',
      );
    });

    test('a malformed policy falls back to the defaults rather than failing', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{'card-a': testCard(now: now)},
          books: <String, Worldbook>{
            'book': _bookWithLongKey(
              now: now,
              extensions: const <String, dynamic>{'recallPolicy': 'yes please'},
            ),
          },
        ),
      );
      expect((await resolver.resolve(_request())).entries, hasLength(1));
    });
  });

  group('book-level thresholds', () {
    test('an unreachable minScore suppresses recall', () async {
      // Thresholds remain tunable — this is *how wide*, not *whether*, which is the
      // same kind of creative choice as recursion depth.
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{'card-a': testCard(now: now)},
          books: <String, Worldbook>{
            'book': _bookWithLongKey(
              now: now,
              extensions: const <String, dynamic>{
                'recallPolicy': <String, dynamic>{'minScore': 999},
              },
            ),
          },
        ),
      );
      expect((await resolver.resolve(_request())).entries, isEmpty);
    });

    test('maxCandidates caps recall-only entries', () async {
      final book = testBook(
        id: 'book',
        now: now,
        extensions: const <String, dynamic>{
          'recallPolicy': <String, dynamic>{
            'minScore': 0.05,
            'maxCandidates': 1,
          },
        },
        entries: <WorldbookEntry>[
          for (var i = 0; i < 4; i++)
            testEntry(
              uid: '$i',
              keys: <String>['米雪儿的父亲$i'],
              content: '父亲$i',
            ),
        ],
      );
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{'card-a': testCard(now: now)},
          books: <String, Worldbook>{'book': book},
        ),
      );
      expect((await resolver.resolve(_request())).entries, hasLength(1));
    });
  });

  group('merging across books', () {
    test('the lowest floor and highest cap win', () async {
      // Most-permissive-wins, mirroring how recursion depth already merges: one
      // narrowly-tuned book must not constrain the others it is bound with.
      final strict = <String, dynamic>{
        'recallPolicy': <String, dynamic>{
          'minScore': 999,
          'maxCandidates': 1,
        },
      };
      final loose = <String, dynamic>{
        'recallPolicy': <String, dynamic>{
          'minScore': 0.05,
          'maxCandidates': 5,
        },
      };
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{'card-a': testCard(now: now)},
          books: <String, Worldbook>{
            'a': _bookWithLongKey(now: now, id: 'a', extensions: strict),
            'b': _bookWithLongKey(now: now, id: 'b', extensions: loose),
          },
        ),
      );
      final result = await resolver.resolve(
        _request(books: const <String>['a', 'b']),
      );
      expect(
        result.entries.map((entry) => entry.book),
        <String>['a', 'b'],
        reason: 'the loose book lowers the floor for both',
      );
    });

    test('a silent book does not narrow a tuned one', () async {
      // A book that says nothing expresses no opinion, so it must not drag the
      // merged thresholds anywhere — least of all off.
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{'card-a': testCard(now: now)},
          books: <String, Worldbook>{
            'quiet': _bookWithLongKey(now: now, id: 'quiet'),
            'tuned': _bookWithLongKey(
              now: now,
              id: 'tuned',
              extensions: const <String, dynamic>{
                'recallPolicy': <String, dynamic>{'minScore': 0.05},
              },
            ),
          },
        ),
      );
      final result = await resolver.resolve(
        _request(books: const <String>['quiet', 'tuned']),
      );
      expect(result.entries.map((entry) => entry.book), <String>[
        'quiet',
        'tuned',
      ]);
    });
  });

  group('host override', () {
    test('an override threshold beats the book value', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{'card-a': testCard(now: now)},
          books: <String, Worldbook>{
            'book': _bookWithLongKey(
              now: now,
              extensions: const <String, dynamic>{
                'recallPolicy': <String, dynamic>{'minScore': 0.05},
              },
            ),
          },
        ),
      );
      final result = await resolver.resolve(
        _request(recall: const ResolveInjectionsRecall(minScore: 999)),
      );
      expect(result.entries, isEmpty);
    });

    test('omitted override fields fall back to the book', () async {
      // Sending only `maxCandidates` must not silently reset a floor an author tuned.
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{'card-a': testCard(now: now)},
          books: <String, Worldbook>{
            'book': _bookWithLongKey(
              now: now,
              extensions: const <String, dynamic>{
                'recallPolicy': <String, dynamic>{'minScore': 999},
              },
            ),
          },
        ),
      );
      final result = await resolver.resolve(
        _request(recall: const ResolveInjectionsRecall(maxCandidates: 5)),
      );
      expect(result.entries, isEmpty, reason: 'book minScore still applies');
    });
  });

  group('request parsing', () {
    test('recall is optional', () {
      final request = ResolveInjectionsRequest.fromJson(<String, dynamic>{
        'probe': 'hi',
        'worldbookIds': <String>['book'],
      });
      expect(request.recall, isNull);
    });

    test('fields round-trip from JSON', () {
      final request = ResolveInjectionsRequest.fromJson(<String, dynamic>{
        'probe': 'hi',
        'worldbookIds': <String>['book'],
        'recall': <String, dynamic>{'minScore': 0.5, 'maxCandidates': 2},
      });
      expect(request.recall!.minScore, 0.5);
      expect(request.recall!.maxCandidates, 2);
    });

    test('a stale `enabled` is rejected, not ignored', () {
      // Accepting it silently would be the worst outcome: the host would believe it
      // had disabled recall while entries kept being injected, and would read that
      // as the service ignoring the contract.
      expect(
        () => ResolveInjectionsRequest.fromJson(<String, dynamic>{
          'probe': 'hi',
          'recall': <String, dynamic>{'enabled': false},
        }),
        throwsA(isA<InjectionProtocolException>()),
      );
    });

    test('malformed recall is rejected as a client error', () {
      for (final bad in <Object>[
        'yes',
        <String, dynamic>{'minScore': 'high'},
        <String, dynamic>{'minScore': -1},
        <String, dynamic>{'maxCandidates': 'many'},
      ]) {
        expect(
          () => ResolveInjectionsRequest.fromJson(<String, dynamic>{
            'probe': 'hi',
            'recall': bad,
          }),
          throwsA(isA<InjectionProtocolException>()),
          reason: 'rejected: $bad',
        );
      }
    });
  });

  group('decision log', () {
    test('records the reason and score without leaking text', () async {
      final lines = <String>[];
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{'card-a': testCard(now: now)},
          books: <String, Worldbook>{'book': _bookWithLongKey(now: now)},
        ),
        logger: lines.add,
      );
      await resolver.resolve(_request());

      final line = lines.singleWhere((item) => item.contains('reason='));
      expect(line, contains('reason=semantic'));
      expect(line, contains('key=米雪儿的父亲'));
      expect(line, contains('score='));
      expect(
        line,
        isNot(contains('关于父亲的记载')),
        reason: 'entry content must never reach the log',
      );
      expect(
        line,
        isNot(contains('你父亲怎么了')),
        reason: 'the probe must never reach the log',
      );
    });

    test('keyword hits log as keyword with no score', () async {
      final lines = <String>[];
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{'card-a': testCard(now: now)},
          books: <String, Worldbook>{'book': _bookWithLongKey(now: now)},
        ),
        logger: lines.add,
      );
      await resolver.resolve(_request(probe: '说说米雪儿的父亲'));

      final line = lines.singleWhere((item) => item.contains('reason='));
      expect(line, contains('reason=keyword'));
      expect(line, isNot(contains('score=')));
    });

    test('no logger means no logging work', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{'card-a': testCard(now: now)},
          books: <String, Worldbook>{'book': _bookWithLongKey(now: now)},
        ),
      );
      expect((await resolver.resolve(_request())).entries, hasLength(1));
    });
  });

  test('recall does not change the wire shape', () async {
    // The response gains no field: `score` is a diagnostic, so it belongs in the
    // log rather than the contract. Hosts must not start branching on it.
    final resolver = InjectionResolver(
      assetSource: FakeAssetSource(
        cards: <String, Character>{'card-a': testCard(now: now)},
        books: <String, Worldbook>{'book': _bookWithLongKey(now: now)},
      ),
    );
    final json = (await resolver.resolve(_request())).toJson();
    final entry = (json['entries'] as List).single as Map<String, dynamic>;
    expect(entry.keys.toSet(), <String>{
      'book',
      'uid',
      'key',
      'content',
      'insertionOrder',
    });
  });
}
