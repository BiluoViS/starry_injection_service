// End-to-end tests over the original SillyTavern fixtures.
//
// This is the regression that was missing before: the three SillyTavern
// worldbooks and an original character card go through the *whole* pipeline —
// codec dialect translation, canonical drafts, compiler matching, ordering,
// budget admission — with nothing stubbed but the clock.
//
// It matters because every earlier check was either codec-only (canonical
// fixtures) or mock-only (a JS matcher that ignored the dialect fields). Only a
// full pass proves `order` negation, `weight` tiers and object-map `entries`
// actually reach injection decisions.

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:starry_injection_service/starry_injection_service_dev.dart';
import 'package:test/test.dart';

void main() {
  final fixtures = p.join(Directory.current.path, 'test', 'fixtures');
  final bindingPath = p.join(fixtures, 'binding.json');

  const core = 'atlas-observatory';
  const factions = 'atlas-crews';
  const collapse = 'atlas-weather';
  const embedded = 'card:embedded';
  const allBooks = <String>[core, factions, collapse];

  /// The two always-on entries: worldview uid 0 and factions uid 3.
  const constants = <String>{'$core:0', '$factions:3'};

  late InjectionResolver resolver;

  setUp(() async {
    resolver = InjectionResolver(
      assetSource: await FileInjectionAssetSource.fromBindingFile(bindingPath),
    );
  });

  Future<ResolveInjectionsResult> resolve(
    String probe, {
    String card = 'atlas-watcher',
    List<String> books = allBooks,
    Set<String> alreadyInjected = const <String>{},
    ResolveInjectionsBudget? budget,
  }) {
    return resolver.resolve(
      ResolveInjectionsRequest(
        characterCardId: card,
        worldbookIds: books,
        probe: probe,
        alreadyInjected: alreadyInjected,
        budget: budget,
      ),
    );
  }

  Set<String> tokensOf(ResolveInjectionsResult result) => result.entries
      .map((entry) => injectionToken(entry.book, entry.uid))
      .toSet();

  group('original SillyTavern fixtures parse and resolve', () {
    test('the card renders from the v2 export', () async {
      final result = await resolve('你好');

      expect(result.card, isNotNull);
      expect(result.card!.name, '陆离');
      expect(result.card!.systemText, contains('陆离'));
      expect(
        result.card!.systemText,
        contains(CardSystemTextRenderer.descriptionLabel),
      );
    });

    test('a greeting triggers only the always-on entries', () async {
      final result = await resolve('你好，伙伴');

      expect(tokensOf(result), constants);
      expect(
        result.entries.every((entry) => entry.key == null),
        isTrue,
        reason: 'constant activations report no matched key',
      );
    });

    test('collapse keywords pull in exactly the matching entries', () async {
      // Exact set, not `contains`: these books cross-reference each other
      // heavily, so a lenient assertion would pass even if matching cascaded
      // into nearly every entry.
      final result = await resolve('蓝雾来了，要试光吗');

      expect(tokensOf(result), <String>{
        ...constants,
        '$collapse:0', // 蓝雾
        '$collapse:1', // 试光
      });
      final entry = result.entries.firstWhere(
        (item) => item.book == collapse && item.uid == '0',
      );
      expect(entry.key, '蓝雾');
    });

    test('the father storyline reaches both the book and the card', () async {
      // `陆亭` hits the shared collapse book AND the card's own embedded book
      // (its 爸爸/父亲/陆亭 entry) — proving `character_book` is actually loaded.
      final result = await resolve('陆亭今天还在避风棚吗');

      expect(tokensOf(result), <String>{
        ...constants,
        '$collapse:3',
        '$embedded:2',
      });
    });

    test(
      'a faction character name triggers exactly one faction entry',
      () async {
        final result = await resolve('叶漫今天心情怎么样');

        expect(tokensOf(result), <String>{...constants, '$factions:6'});
        final entry = result.entries.firstWhere(
          (item) => item.book == factions && item.uid == '6',
        );
        expect(entry.key, '叶漫');
      },
    );

    test('worldview keywords do not cascade into the whole book', () async {
      // 折光 and 雾灯 are two entries. Their content mentions further keywords,
      // so an unconditionally recursive matcher would keep pulling — but these
      // books declare `recursive_scanning: false`.
      //
      // uid 5 (逆折光) arrives too, via lexical recall rather than cascading: it
      // shares the 折光 bigram with an author-declared key. That is the opposite
      // failure from the one this test guards. Cascading snowballs through entry
      // *bodies* citing one another (a single 蓝雾 once dragged in 21 entries);
      // recall makes exactly one pass over *keys* and is capped at 3. A user asking
      // about 折光 plainly wants the entry about reversing it.
      final result = await resolve('跟我说说折光和雾灯');

      expect(tokensOf(result), <String>{
        ...constants,
        '$core:1',
        '$core:2',
        '$core:5',
      });
    });

    test('unrelated probes still return the constants only', () async {
      final result = await resolve('今天天气不错');
      expect(tokensOf(result), constants);
    });
  });

  group('ordering reflects the negated ST order', () {
    test('lower ST order (higher priority) injects first', () async {
      // Worldview uid 0 has ST order 1, factions uid 3 has ST order 5. After
      // negation those become insertionOrder -1 and -5, and the ascending
      // sorters put -5 first — i.e. ST's "higher order wins" is preserved.
      final result = await resolve('你好，伙伴');

      expect(
        result.entries.map((entry) => injectionToken(entry.book, entry.uid)),
        <String>['$factions:3', '$core:0'],
      );
      expect(result.entries.first.insertionOrder, -5);
      expect(result.entries.last.insertionOrder, -1);
    });

    test('order is deterministic across repeated resolves', () async {
      final first = await resolve('蓝雾与试光');
      final second = await resolve('蓝雾与试光');

      expect(first.toJson().toString(), second.toJson().toString());
    });

    test('requesting fewer books narrows the result', () async {
      final result = await resolve(
        '蓝雾来了，要试光吗',
        books: const <String>[collapse],
      );

      expect(result.entries.every((entry) => entry.book == collapse), isTrue);
      expect(tokensOf(result), isNot(contains('$core:0')));
    });

    test('book order changes tie-break order, not membership', () async {
      final forward = await resolve('你好，伙伴');
      final reversed = await resolve(
        '你好，伙伴',
        books: const <String>[collapse, factions, core],
      );

      expect(tokensOf(forward), tokensOf(reversed));
    });
  });

  group('dedupe and budget over imported fixtures', () {
    test('alreadyInjected suppresses the imported constants', () async {
      final result = await resolve(
        '你好，伙伴',
        alreadyInjected: <String>{'$core:0', '$factions:3'},
      );
      expect(result.entries, isEmpty);
      expect(result.card, isNotNull, reason: 'the card is not deduped');
    });

    test('a tight budget keeps the highest-priority entries', () async {
      final generous = await resolve('蓝雾 试光 叶漫 折光');
      final tight = await resolve(
        '蓝雾 试光 叶漫 折光',
        budget: const ResolveInjectionsBudget(
          contextWindow: 4000,
          currentEstimate: 0,
          injectRatio: 0.015,
        ),
      );

      expect(tight.entries.length, lessThan(generous.entries.length));
      expect(tight.entries, isNotEmpty);
      expect(
        tight.entries.first.insertionOrder,
        lessThanOrEqualTo(tight.entries.last.insertionOrder),
      );
    });

    test('an exhausted window still returns the card', () async {
      final result = await resolve(
        '蓝雾',
        budget: const ResolveInjectionsBudget(
          contextWindow: 1000,
          currentEstimate: 1000,
        ),
      );

      expect(result.card, isNotNull);
      expect(result.entries, isEmpty);
    });
  });

  group('asset source behavior', () {
    test('unknown ids raise not-found rather than substituting', () async {
      await expectLater(
        resolve('x', card: 'no-such-card', books: const <String>[]),
        throwsA(isA<InjectionAssetNotFoundException>()),
      );
      await expectLater(
        resolve('x', card: '', books: const <String>['no-such-book']),
        throwsA(isA<InjectionAssetNotFoundException>()),
      );
    });

    test('an empty book list yields the card with no entries', () async {
      final result = await resolve('蓝雾', books: const <String>[]);

      expect(result.card, isNotNull);
      expect(result.entries, isEmpty);
    });
  });
}
