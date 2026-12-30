// Resolver unit tests over a synthetic in-memory asset source.
//
// These pin the rules the service layer owns: host-order flattening, dedupe
// timing, empty-binding short-circuit, not-found propagation and determinism.
// Matching semantics themselves belong to the compiler and are tested there;
// what is verified here is that the service *delegates* rather than reimplements
// (the old Node mock's plain-substring matcher is exactly the drift this guards).

import 'package:starry_domain_entities/starry_domain_entities.dart';
import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:test/test.dart';

import 'support/fake_asset_source.dart';
import 'support/test_entries.dart';

void main() {
  final now = DateTime.utc(2026, 1, 1);

  ResolveInjectionsRequest request({
    String card = '',
    List<String> books = const <String>['book-a'],
    String probe = '',
    Set<String> alreadyInjected = const <String>{},
    Set<String>? alreadyInjectedContent,
    ResolveInjectionsBudget? budget,
  }) {
    return ResolveInjectionsRequest(
      characterCardId: card,
      worldbookIds: books,
      probe: probe,
      alreadyInjected: alreadyInjected,
      alreadyInjectedContent: alreadyInjectedContent,
      budget: budget,
    );
  }

  group('binding handling', () {
    test('empty binding short-circuits without touching storage', () async {
      final source = FakeAssetSource();
      final resolver = InjectionResolver(assetSource: source);

      final result = await resolver.resolve(
        request(card: '', books: const <String>[]),
      );

      expect(result.card, isNull);
      expect(result.entries, isEmpty);
      expect(source.loadCount, 0, reason: 'no assets should be read');
    });

    test('unknown card propagates as not-found', () async {
      final resolver = InjectionResolver(assetSource: FakeAssetSource());
      await expectLater(
        resolver.resolve(request(card: 'ghost', books: const <String>[])),
        throwsA(isA<InjectionAssetNotFoundException>()),
      );
    });

    test('unknown worldbook propagates as not-found', () async {
      final resolver = InjectionResolver(assetSource: FakeAssetSource());
      await expectLater(
        resolver.resolve(request(books: const <String>['ghost-book'])),
        throwsA(isA<InjectionAssetNotFoundException>()),
      );
    });

    test(
      'blank or duplicate entry identities report an undecodable book',
      () async {
        for (final entries in [
          [testEntry(uid: '', constant: true)],
          [
            testEntry(uid: 'same', constant: true),
            testEntry(uid: 'same', constant: true),
          ],
        ]) {
          final resolver = InjectionResolver(
            assetSource: FakeAssetSource(
              books: {
                'book-a': testBook(id: 'book-a', now: now, entries: entries),
              },
            ),
          );
          final response = await handleResolve({
            'worldbookIds': ['book-a'],
          }, resolver);
          expect(response.statusCode, 422);
          expect(response.body['error'], 'asset_undecodable');
          expect(response.body['entries'], isNull);
        }
      },
    );

    test('card renders even when no entry matches', () async {
      final source = FakeAssetSource(
        cards: <String, Character>{
          'card-a': testCard(name: 'Aria', description: 'a guide', now: now),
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
      );
      final resolver = InjectionResolver(assetSource: source);

      final result = await resolver.resolve(
        request(card: 'card-a', probe: 'hello there'),
      );

      expect(result.card?.name, 'Aria');
      expect(result.entries, isEmpty);
    });
  });

  group('matching delegation', () {
    for (final constant in [false, true]) {
      test('equal stored entry IDs in different books remain independent: '
          'constant=$constant', () async {
        final resolver = InjectionResolver(
          assetSource: FakeAssetSource(
            books: {
              for (final id in ['book-a', 'book-b'])
                id: testBook(
                  id: id,
                  now: now,
                  entries: [
                    testEntry(
                      uid: 'same',
                      bookId: 'same-stored-book',
                      keys: ['alpha'],
                      content: id,
                      constant: constant,
                    ),
                  ],
                ),
            },
          ),
        );
        final result = await resolver.resolve(
          request(books: ['book-a', 'book-b'], probe: 'alpha'),
        );
        expect(result.entries.map((entry) => entry.content), [
          'book-a',
          'book-b',
        ]);
        expect(result.entries.map((entry) => entry.book), ['book-a', 'book-b']);
        final next = await resolver.resolve(
          request(
            books: ['book-a', 'book-b'],
            probe: 'alpha',
            alreadyInjected: {'book-a:same'},
          ),
        );
        expect(next.entries.single.content, 'book-b');
      });
    }

    test('flat resolve honors the book allow_entry_cascade switch', () async {
      List<WorldbookEntry> entries() => [
        testEntry(
          uid: 'direct',
          keys: const ['alpha'],
          content: 'cascade-beta',
        ),
        testEntry(uid: 'cascade', keys: const ['beta'], content: 'second'),
      ];
      FakeAssetSource source({required bool allow}) => FakeAssetSource(
        books: {
          'book-a': testBook(
            id: 'book-a',
            now: now,
            recursiveScanning: true,
            maxRecursionDepth: 2,
            allowEntryCascade: allow,
            entries: entries(),
          ),
        },
      );
      final enabled = await InjectionResolver(
        assetSource: source(allow: true),
      ).resolve(request(probe: 'alpha'));
      expect(enabled.entries.map((entry) => entry.uid), ['direct', 'cascade']);
      final disabled = await InjectionResolver(
        assetSource: source(allow: false),
      ).resolve(request(probe: 'alpha'));
      expect(disabled.entries.map((entry) => entry.uid), ['direct']);
    });

    test(
      'library-qualified runtime identity gives deterministic recall tie-break',
      () async {
        final resolver = InjectionResolver(
          assetSource: FakeAssetSource(
            books: {
              'first': testBook(
                id: 'first',
                now: now,
                entries: [
                  testEntry(uid: 'z', keys: ['陆离的父亲'], content: '父亲失踪'),
                ],
              ),
              'second': testBook(
                id: 'second',
                now: now,
                entries: [
                  testEntry(uid: 'a', keys: ['陆离的父亲'], content: '父亲失踪'),
                ],
              ),
            },
          ),
        );
        final result = await resolver.resolve(
          const ResolveInjectionsRequest(
            characterCardId: '',
            worldbookIds: ['first', 'second'],
            probe: '你父亲怎么了',
            recall: ResolveInjectionsRecall(minScore: 0.01, maxCandidates: 1),
          ),
        );
        final firstWins =
            promptDigest([
              'first',
              'z',
            ]).compareTo(promptDigest(['second', 'a'])) <
            0;
        expect(result.entries.single.uid, firstWins ? 'z' : 'a');
        expect(result.entries.single.book, firstWins ? 'first' : 'second');
        final repeated = await resolver.resolve(
          const ResolveInjectionsRequest(
            characterCardId: '',
            worldbookIds: ['second', 'first'],
            probe: '你父亲怎么了',
            recall: ResolveInjectionsRecall(minScore: 0.01, maxCandidates: 1),
          ),
        );
        expect(repeated.entries.single.uid, result.entries.single.uid);
        expect(repeated.entries.single.book, result.entries.single.book);
      },
    );

    test('constant entries inject with no matched key', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(uid: '1', keys: const <String>[], constant: true),
              ],
            ),
          },
        ),
      );

      final result = await resolver.resolve(request(probe: 'anything'));

      expect(result.entries, hasLength(1));
      expect(result.entries.single.uid, '1');
      expect(result.entries.single.key, isNull);
    });

    test('keyword hits report the key verbatim from the entry', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(uid: '7', keys: <String>['Dragon']),
              ],
            ),
          },
        ),
      );

      final result = await resolver.resolve(request(probe: 'about a DRAGON'));

      expect(result.entries.single.key, 'Dragon');
    });

    test('matchWholeWords is honored, proving compiler rules apply', () async {
      // A plain-substring implementation would match "dragonfly"; the compiler's
      // whole-word rule must not.
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(
                  uid: '1',
                  keys: <String>['dragon'],
                  matchWholeWords: true,
                ),
              ],
            ),
          },
        ),
      );

      expect(
        (await resolver.resolve(request(probe: 'a dragonfly'))).entries,
        isEmpty,
      );
      expect(
        (await resolver.resolve(request(probe: 'a dragon here'))).entries,
        hasLength(1),
      );
    });

    test('all four selectiveLogic branches survive the service path', () async {
      // The truth tables themselves belong to the compiler and are exercised
      // there. What is checked here is thinner but not redundant: that the
      // resolver's asset conversion carries `selectiveLogic` and the secondary
      // keys through at all. A silent drop would degrade every branch to
      // AND_ANY — entries would still inject, so nothing would look broken, and
      // a veto the author relied on would quietly stop applying.
      Future<int> hits({required int logic, required String probe}) async {
        final resolver = InjectionResolver(
          assetSource: FakeAssetSource(
            books: <String, Worldbook>{
              'book-a': testBook(
                id: 'book-a',
                now: now,
                entries: [
                  testEntry(
                    uid: '1',
                    keys: <String>['dragon'],
                    secondaryKeys: <String>['friendly', 'ancient'],
                    selective: true,
                    selectiveLogic: logic,
                  ),
                ],
              ),
            },
          ),
        );
        return (await resolver.resolve(request(probe: probe))).entries.length;
      }

      // AND_ANY(0): primary plus at least one secondary.
      expect(await hits(logic: 0, probe: 'a friendly dragon'), 1);
      expect(await hits(logic: 0, probe: 'an angry dragon'), 0);

      // NOT_ALL(1): primary, but not every secondary present.
      expect(await hits(logic: 1, probe: 'a friendly dragon'), 1);
      expect(await hits(logic: 1, probe: 'a friendly ancient dragon'), 0);

      // NOT_ANY(2): primary with no secondary at all.
      expect(await hits(logic: 2, probe: 'an angry dragon'), 1);
      expect(await hits(logic: 2, probe: 'a friendly dragon'), 0);

      // AND_ALL(3): primary plus every secondary.
      expect(await hits(logic: 3, probe: 'a friendly ancient dragon'), 1);
      expect(await hits(logic: 3, probe: 'a friendly dragon'), 0);

      // No primary key means no match, whatever the logic.
      for (final logic in <int>[0, 1, 2, 3]) {
        expect(await hits(logic: logic, probe: 'a friendly cat'), 0);
      }
    });

    test('disabled entries never inject', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(uid: '1', keys: <String>['dragon'], enabled: false),
              ],
            ),
          },
        ),
      );

      expect(
        (await resolver.resolve(request(probe: 'dragon'))).entries,
        isEmpty,
      );
    });
  });

  group('ordering and dedupe', () {
    FakeAssetSource twoBooks() {
      return FakeAssetSource(
        books: <String, Worldbook>{
          'book-a': testBook(
            id: 'book-a',
            now: now,
            entries: [
              testEntry(uid: '1', keys: <String>['alpha'], insertionOrder: 10),
            ],
          ),
          'book-b': testBook(
            id: 'book-b',
            now: now,
            entries: [
              testEntry(uid: '2', keys: <String>['alpha'], insertionOrder: -20),
            ],
          ),
        },
      );
    }

    test('injection order follows insertionOrder ascending', () async {
      final resolver = InjectionResolver(assetSource: twoBooks());
      final result = await resolver.resolve(
        request(books: const <String>['book-a', 'book-b'], probe: 'alpha'),
      );

      expect(
        result.entries.map((entry) => entry.book).toList(),
        <String>['book-b', 'book-a'],
        reason: 'lower insertionOrder wins regardless of request order',
      );
      expect(result.entries.first.insertionOrder, -20);
    });

    test(
      'equally placed response entries keep host-requested book order',
      () async {
        final source = FakeAssetSource(
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(uid: '1', keys: <String>['alpha']),
              ],
            ),
            'book-b': testBook(
              id: 'book-b',
              now: now,
              entries: [
                testEntry(uid: '2', keys: <String>['alpha']),
              ],
            ),
          },
        );
        final resolver = InjectionResolver(assetSource: source);

        final forward = await resolver.resolve(
          request(books: const <String>['book-a', 'book-b'], probe: 'alpha'),
        );
        final reversed = await resolver.resolve(
          request(books: const <String>['book-b', 'book-a'], probe: 'alpha'),
        );

        expect(forward.entries.map((entry) => entry.book).toList(), <String>[
          'book-a',
          'book-b',
        ]);
        expect(reversed.entries.map((entry) => entry.book).toList(), <String>[
          'book-b',
          'book-a',
        ]);
      },
    );

    test('alreadyInjected suppresses a keyword entry', () async {
      final resolver = InjectionResolver(assetSource: twoBooks());
      final result = await resolver.resolve(
        request(
          books: const <String>['book-a', 'book-b'],
          probe: 'alpha',
          alreadyInjected: <String>{'book-b:2'},
        ),
      );

      expect(result.entries, hasLength(1));
      expect(result.entries.single.book, 'book-a');
    });

    test('unknown old bodies suppress only their own book and UID', () async {
      final resolver = InjectionResolver(assetSource: twoBooks());
      final result = await resolver.resolve(
        request(
          books: ['book-a', 'book-b'],
          probe: 'alpha',
          alreadyInjectedContent: {
            canonicalPromptJson(['book-a', '1', null]),
            canonicalPromptJson(['book-b', '2', promptDigest('old body')]),
          },
        ),
      );
      expect(result.entries.single.book, 'book-b');
      expect(result.entries.single.contentDigest, isNotNull);
    });

    test('alreadyInjected also suppresses constant entries', () async {
      // Durable hosts keep injected content in their own log, so "always on"
      // must not mean "appended again every single turn".
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(uid: '9', keys: const <String>[], constant: true),
              ],
            ),
          },
        ),
      );

      final result = await resolver.resolve(
        request(probe: 'x', alreadyInjected: <String>{'book-a:9'}),
      );

      expect(result.entries, isEmpty);
    });

    test('dedupe does not change which entries the core selects', () async {
      // Budget is deliberately tight enough to admit only one entry. Whether the
      // survivor is later suppressed must not promote the other entry.
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(
                  uid: '1',
                  keys: <String>['alpha'],
                  insertionOrder: -5,
                  content: 'A' * 200,
                ),
                testEntry(
                  uid: '2',
                  keys: <String>['alpha'],
                  insertionOrder: 5,
                  content: 'B' * 200,
                ),
              ],
            ),
          },
        ),
      );
      const budget = ResolveInjectionsBudget(
        contextWindow: 200,
        currentEstimate: 0,
        injectRatio: 0.4,
      );

      final plain = await resolver.resolve(
        request(probe: 'alpha', budget: budget),
      );
      expect(plain.entries.map((entry) => entry.uid).toList(), <String>['1']);

      final deduped = await resolver.resolve(
        request(
          probe: 'alpha',
          budget: budget,
          alreadyInjected: <String>{'book-a:1'},
        ),
      );
      expect(
        deduped.entries,
        isEmpty,
        reason: 'entry 2 was already dropped by budget, not promoted by dedupe',
      );
    });

    test('repeated resolves are byte-identical', () async {
      final resolver = InjectionResolver(assetSource: twoBooks());
      final first = await resolver.resolve(
        request(books: const <String>['book-a', 'book-b'], probe: 'alpha'),
      );
      final second = await resolver.resolve(
        request(books: const <String>['book-a', 'book-b'], probe: 'alpha'),
      );

      expect(first.toJson().toString(), second.toJson().toString());
    });

    // Budget selection uses priority and stable identity. After admission,
    // response placement ties use the flattened book position, not discovery.
    group('budget priority and response placement are independent', () {
      test(
        'probe wording does not reorder equally placed response entries',
        () async {
          final source = FakeAssetSource(
            books: <String, Worldbook>{
              'book-a': testBook(
                id: 'book-a',
                now: now,
                entries: [
                  testEntry(uid: 'first', keys: <String>['aaa']),
                  testEntry(uid: 'second', keys: <String>['bbb']),
                ],
              ),
            },
          );
          final resolver = InjectionResolver(assetSource: source);

          // Mention the second entry's keyword first, so discovery order and
          // positional order disagree.
          final result = await resolver.resolve(request(probe: 'bbb then aaa'));

          expect(
            result.entries.map((entry) => entry.uid).toList(),
            <String>['first', 'second'],
            reason: 'book position decides, not which keyword appeared first',
          );
        },
      );

      test('two scan passes hand off in positional order', () async {
        // An opt-in entry is matched in the second pass, so a discovery-order
        // tie-break would always sink it below probe-only entries.
        final source = FakeAssetSource(
          cards: <String, Character>{
            'card-a': testCard(name: 'Aria', description: 'zeta', now: now),
          },
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(
                  uid: 'opt-in',
                  keys: <String>['zeta'],
                  extensions: const <String, dynamic>{
                    'targetingPolicy': <String, dynamic>{
                      'scanSources': <String>['character_description'],
                    },
                  },
                ),
                testEntry(uid: 'probe-only', keys: <String>['alpha']),
              ],
            ),
          },
        );
        final resolver = InjectionResolver(assetSource: source);

        final result = await resolver.resolve(
          request(card: 'card-a', probe: 'alpha'),
        );

        expect(
          result.entries.map((entry) => entry.uid).toList(),
          <String>['opt-in', 'probe-only'],
          reason: 'the opt-in entry is listed first in the book',
        );
      });

      test(
        'stable identity wins budget ties against source and placement',
        () async {
          // Both entries cost 54. The smaller runtime ID belongs to early even
          // when late is first in the source, presentation and probe text.
          expect(
            promptDigest([
              'book-a',
              'early',
            ]).compareTo(promptDigest(['book-a', 'late'])),
            lessThan(0),
          );
          for (final reverseSource in [false, true]) {
            for (final lateOrder in [-10, 0, 10]) {
              final entries = [
                testEntry(
                  uid: 'late',
                  keys: <String>['aaa'],
                  content: 'B' * 200,
                  insertionOrder: lateOrder,
                ),
                testEntry(
                  uid: 'early',
                  keys: <String>['bbb'],
                  content: 'A' * 200,
                ),
              ];
              final resolver = InjectionResolver(
                assetSource: FakeAssetSource(
                  books: {
                    'book-a': testBook(
                      id: 'book-a',
                      now: now,
                      entries: reverseSource
                          ? entries.reversed.toList()
                          : entries,
                    ),
                  },
                ),
              );
              for (final probe in ['aaa bbb', 'bbb aaa']) {
                final tight = await resolver.resolve(
                  request(
                    probe: probe,
                    budget: const ResolveInjectionsBudget(
                      contextWindow: 80,
                      currentEstimate: 0,
                      injectRatio: 1,
                    ),
                  ),
                );
                expect(tight.entries.map((entry) => entry.uid), ['early']);

                final ample = await resolver.resolve(
                  request(
                    probe: probe,
                    budget: const ResolveInjectionsBudget(
                      contextWindow: 108,
                      currentEstimate: 0,
                      injectRatio: 1,
                    ),
                  ),
                );
                final lateFirst =
                    lateOrder < 0 || (lateOrder == 0 && !reverseSource);
                expect(
                  ample.entries.map((entry) => entry.uid),
                  lateFirst ? ['late', 'early'] : ['early', 'late'],
                );
              }
            }
          }
        },
      );

      test(
        'numeric budget priority wins against identity and placement',
        () async {
          final resolver = InjectionResolver(
            assetSource: FakeAssetSource(
              books: {
                'book-a': testBook(
                  id: 'book-a',
                  now: now,
                  entries: [
                    testEntry(
                      uid: 'early',
                      constant: true,
                      content: 'A' * 200,
                      insertionOrder: -10,
                      budgetPriority: 10,
                    ),
                    testEntry(
                      uid: 'late',
                      constant: true,
                      content: 'B' * 200,
                      insertionOrder: 10,
                      budgetPriority: 80,
                    ),
                  ],
                ),
              },
            ),
          );
          for (final allowance in [54, 108]) {
            final result = await resolver.resolve(
              request(
                budget: ResolveInjectionsBudget(
                  contextWindow: allowance,
                  currentEstimate: 0,
                  injectRatio: 1,
                ),
              ),
            );
            expect(
              result.entries.map((entry) => entry.uid),
              allowance == 54 ? ['late'] : ['early', 'late'],
            );
          }
        },
      );

      test('response insertionOrder outranks source position', () async {
        // With both entries admitted, source position only breaks placement
        // ties: a later source entry with lower insertionOrder is returned first.
        final source = FakeAssetSource(
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(
                  uid: 'positioned-first',
                  keys: <String>['alpha'],
                  insertionOrder: 10,
                ),
                testEntry(
                  uid: 'higher-priority',
                  keys: <String>['alpha'],
                  insertionOrder: -10,
                ),
              ],
            ),
          },
        );
        final resolver = InjectionResolver(assetSource: source);

        final result = await resolver.resolve(request(probe: 'alpha'));

        expect(result.entries.map((entry) => entry.uid).toList(), <String>[
          'higher-priority',
          'positioned-first',
        ]);
      });
    });
  });

  group('scan scope', () {
    // Regression: the matcher treats an empty scanSources list as "scan every
    // source", so passing a context pre-filled with card text made every card
    // keyword fire on every turn. With the real fixture card a bare "你好"
    // pulled in 20 entries, because the card's own description mentions most of
    // the worldbook's keywords.
    FakeAssetSource cardKeywordSource({
      Map<String, dynamic> extensions = const <String, dynamic>{},
    }) {
      return FakeAssetSource(
        cards: <String, Character>{
          'card-a': testCard(
            name: 'Aria',
            description: 'A guide who studies dragons.',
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
                keys: <String>['dragons'],
                extensions: extensions,
              ),
            ],
          ),
        },
      );
    }

    test('card text does not trigger entries by default', () async {
      final resolver = InjectionResolver(assetSource: cardKeywordSource());

      final result = await resolver.resolve(
        request(card: 'card-a', probe: 'hello there'),
      );

      expect(
        result.entries,
        isEmpty,
        reason: 'the keyword appears only in the card, and no entry opted in',
      );
    });

    test('the probe still triggers entries normally', () async {
      final resolver = InjectionResolver(assetSource: cardKeywordSource());

      final result = await resolver.resolve(
        request(card: 'card-a', probe: 'tell me about dragons'),
      );

      expect(result.entries, hasLength(1));
    });

    test('an entry opting into character_description does scan it', () async {
      // This is what the codec produces from SillyTavern's
      // `matchCharacterDescription: true`.
      final resolver = InjectionResolver(
        assetSource: cardKeywordSource(
          extensions: const <String, dynamic>{
            'targetingPolicy': <String, dynamic>{
              'scanSources': <String>['history', 'character_description'],
            },
          },
        ),
      );

      final result = await resolver.resolve(
        request(card: 'card-a', probe: 'hello there'),
      );

      expect(result.entries, hasLength(1));
    });

    test('opt-in and default entries coexist in one pass', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{
            'card-a': testCard(
              name: 'Aria',
              scenario: 'Inside the tower.',
              now: now,
            ),
          },
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(uid: '1', keys: <String>['tower']),
                testEntry(
                  uid: '2',
                  keys: <String>['tower'],
                  extensions: const <String, dynamic>{
                    'targetingPolicy': <String, dynamic>{
                      'scanSources': <String>['scenario'],
                    },
                  },
                ),
              ],
            ),
          },
        ),
      );

      final result = await resolver.resolve(
        request(card: 'card-a', probe: 'nothing relevant'),
      );

      expect(
        result.entries.map((entry) => entry.uid).toList(),
        <String>['2'],
        reason: 'only the opt-in entry may see the scenario',
      );
    });
  });

  group('recursion', () {
    // Regression: the matcher cascades unconditionally — after each pass it
    // appends matched entries' CONTENT to the scan text and matches again. On the
    // real fixture books (which cross-reference each other heavily) that turned
    // "你好" into an almost total pull-in. SillyTavern gates this behind a
    // per-book `recursive_scanning` flag that defaults to OFF.
    FakeAssetSource chainSource({required bool recursive}) {
      return FakeAssetSource(
        books: <String, Worldbook>{
          'book-a': testBook(
            id: 'book-a',
            now: now,
            recursiveScanning: recursive,
            entries: [
              testEntry(
                uid: '1',
                keys: <String>['alpha'],
                content: 'mentions beta',
              ),
              testEntry(
                uid: '2',
                keys: <String>['beta'],
                content: 'mentions gamma',
              ),
              testEntry(uid: '3', keys: <String>['gamma'], content: 'end'),
            ],
          ),
        },
      );
    }

    test('a non-recursive book matches the probe only', () async {
      final resolver = InjectionResolver(
        assetSource: chainSource(recursive: false),
      );

      final result = await resolver.resolve(request(probe: 'alpha'));

      expect(
        result.entries.map((entry) => entry.uid).toList(),
        <String>['1'],
        reason: 'entry 1 mentions beta, but cascading is off',
      );
    });

    test('a recursive book follows the chain', () async {
      final resolver = InjectionResolver(
        assetSource: chainSource(recursive: true),
      );

      final result = await resolver.resolve(request(probe: 'alpha'));

      expect(result.entries.map((entry) => entry.uid).toSet(), <String>{
        '1',
        '2',
        '3',
      });
    });

    test('the most permissive bound book decides the depth', () async {
      // An entry that must never be reached by cascading has `excludeRecursion`
      // for that; a book that asked for recursion should still get it.
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{
            'plain': testBook(
              id: 'plain',
              now: now,
              entries: [
                testEntry(
                  uid: '1',
                  keys: <String>['alpha'],
                  content: 'says beta',
                ),
              ],
            ),
            'deep': testBook(
              id: 'deep',
              now: now,
              recursiveScanning: true,
              entries: [
                testEntry(uid: '2', keys: <String>['beta']),
              ],
            ),
          },
        ),
      );

      final result = await resolver.resolve(
        request(books: const <String>['plain', 'deep'], probe: 'alpha'),
      );

      expect(result.entries.map((entry) => entry.uid).toSet(), <String>{
        '1',
        '2',
      });
    });

    test('maxRecursionDepth caps how far the chain is followed', () async {
      // The cap has real teeth, which is why the codec dropping
      // `max_recursion_depth` mattered: every book was pinned to the default 3
      // regardless of what the file asked for. A depth-1 book must stop after one
      // cascade pass even though the chain continues.
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              recursiveScanning: true,
              maxRecursionDepth: 1,
              entries: [
                testEntry(
                  uid: '1',
                  keys: <String>['alpha'],
                  content: 'mentions beta',
                ),
                testEntry(
                  uid: '2',
                  keys: <String>['beta'],
                  content: 'mentions gamma',
                ),
                testEntry(uid: '3', keys: <String>['gamma'], content: 'end'),
              ],
            ),
          },
        ),
      );

      final result = await resolver.resolve(request(probe: 'alpha'));

      expect(
        result.entries.map((entry) => entry.uid).toSet(),
        <String>{'1', '2'},
        reason: 'one cascade pass reaches beta; gamma is a pass too far',
      );
    });
  });

  group('card embedded worldbook', () {
    // The card's `character_book` is bound implicitly by binding the card — the
    // host never names it — so forgetting to load it silently drops a character's
    // personal lore.
    FakeAssetSource withEmbedded() {
      return FakeAssetSource(
        cards: <String, Character>{'card-a': testCard(name: 'Aria', now: now)},
        embeddedBooks: <String, Worldbook>{
          'card-a': testBook(
            id: 'embedded',
            now: now,
            entries: [
              testEntry(uid: '5', keys: <String>['father']),
            ],
          ),
        },
        books: <String, Worldbook>{
          'book-a': testBook(
            id: 'book-a',
            now: now,
            entries: [
              testEntry(uid: '9', keys: <String>['father']),
            ],
          ),
        },
      );
    }

    test('embedded entries inject under the card:embedded book id', () async {
      final resolver = InjectionResolver(assetSource: withEmbedded());

      final result = await resolver.resolve(
        request(card: 'card-a', books: const <String>[], probe: 'my father'),
      );

      expect(result.entries, hasLength(1));
      expect(result.entries.single.book, 'card:embedded');
      expect(result.entries.single.uid, '5');
    });

    test(
      'admitted embedded entries lead shared entries at equal placement',
      () async {
        final resolver = InjectionResolver(assetSource: withEmbedded());

        final result = await resolver.resolve(
          request(card: 'card-a', probe: 'my father'),
        );

        expect(result.entries.map((entry) => entry.book).toList(), <String>[
          'card:embedded',
          'book-a',
        ]);
      },
    );

    test('embedded entries dedupe on their own token', () async {
      final resolver = InjectionResolver(assetSource: withEmbedded());

      final result = await resolver.resolve(
        request(
          card: 'card-a',
          probe: 'my father',
          alreadyInjected: <String>{'card:embedded:5'},
        ),
      );

      expect(result.entries.map((entry) => entry.book).toList(), <String>[
        'book-a',
      ]);
    });

    test('a card without an embedded book behaves as before', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          cards: <String, Character>{
            'card-a': testCard(name: 'Aria', now: now),
          },
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(uid: '9', keys: <String>['father']),
              ],
            ),
          },
        ),
      );

      final result = await resolver.resolve(
        request(card: 'card-a', probe: 'my father'),
      );

      expect(result.entries.map((entry) => entry.book).toList(), <String>[
        'book-a',
      ]);
    });
  });

  group('budget', () {
    test(
      'allowance floors the share, subtracts estimate and clamps to zero',
      () {
        for (final (window, estimate, ratio, expected) in [
          (1, 0, 0.7, 0),
          (3, 0, 0.5, 1),
          (3, 1, 0.5, 0),
          (3, 2, 0.5, 0),
          (101, 2, 0.5, 48),
          (1000, 0, 0.9, 900),
          (1000, 0, 1.0, 1000),
        ]) {
          final budget = ResolveInjectionsBudget.fromJson({
            'contextWindow': window,
            'currentEstimate': estimate,
            'injectRatio': ratio,
          });
          expect(budget.availableTokens, expected);
        }
        expect(
          const ResolveInjectionsBudget(
            contextWindow: 1000,
            currentEstimate: 100,
          ).availableTokens,
          600,
        );
      },
    );

    test(
      'external share admits exact fit without another cap or reserve',
      () async {
        for (final cost in [900, 901]) {
          final resolver = InjectionResolver(
            assetSource: FakeAssetSource(
              books: {
                'book-a': testBook(
                  id: 'book-a',
                  now: now,
                  entries: [
                    testEntry(
                      uid: 'exact',
                      constant: true,
                      content: 'A' * ((cost - 4) * 4),
                    ),
                  ],
                ),
              },
            ),
          );
          final result = await resolver.resolve(
            request(
              budget: const ResolveInjectionsBudget(
                contextWindow: 1000,
                currentEstimate: 0,
                injectRatio: 0.9,
              ),
            ),
          );
          expect(result.entries, hasLength(cost == 900 ? 1 : 0));
        }
      },
    );

    test('accepted estimation fields do not alter fixed entry cost', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: {
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(uid: 'fixed', constant: true, content: 'ABCD'),
              ],
            ),
          },
        ),
      );
      final result = await resolver.resolve(
        request(
          budget: ResolveInjectionsBudget.fromJson({
            'contextWindow': 5,
            'currentEstimate': 0,
            'injectRatio': 1,
            'charsPerToken': 1,
            'blockOverhead': 100,
            'messageOverhead': 100,
          }),
        ),
      );
      expect(result.entries.single.uid, 'fixed');
    });

    test('literal text and raw-text cost survive flat planning', () async {
      const text = '  {{char}} / {{setvar::x::1}} / 中文  \n';
      final cost = (text.trim().length / 4).ceil() + 4;
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: {
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(
                  uid: 'literal',
                  constant: true,
                  content: text,
                  comment: 'A very long title that must not count toward cost',
                  position: 'outlet',
                  extensions: const {
                    'activationPolicy': {
                      'generationTriggers': ['quiet'],
                    },
                    'outputPolicy': {'outlet': 'no-host-anchor'},
                  },
                ),
              ],
            ),
          },
        ),
      );
      for (final allowance in [cost - 1, cost]) {
        final result = await resolver.resolve(
          request(
            budget: ResolveInjectionsBudget(
              contextWindow: allowance,
              currentEstimate: 0,
              injectRatio: 1,
            ),
          ),
        );
        if (allowance < cost) {
          expect(result.entries, isEmpty);
        } else {
          expect(result.entries.single.content, text);
        }
      }
    });

    test('equal ranks use unit ID for admission, not response order', () async {
      // Both optional entries cost five under the service allowance. The
      // authored order is deliberately opposite to wi:book:a < wi:book:z.
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: {
            'book': testBook(
              id: 'book',
              now: now,
              entries: [
                testEntry(
                  uid: 'z',
                  constant: true,
                  comment: 'World Info',
                  content: 'AAAA',
                ),
                testEntry(
                  uid: 'a',
                  constant: true,
                  comment: 'World Info',
                  content: 'BBBB',
                ),
              ],
            ),
          },
        ),
      );

      Future<ResolveInjectionsResult> resolve(int allowance) =>
          resolver.resolve(
            request(
              books: ['book'],
              budget: ResolveInjectionsBudget(
                contextWindow: allowance,
                currentEstimate: 0,
                injectRatio: 1,
              ),
            ),
          );

      expect((await resolve(4)).entries, isEmpty);
      final tight = await resolve(5);
      expect(tight.entries.map((e) => [e.book, e.uid, e.content]), [
        ['book', 'a', 'BBBB'],
      ]);
      final wide = await resolve(10);
      expect(wide.entries.map((e) => [e.book, e.uid, e.content]), [
        ['book', 'z', 'AAAA'],
        ['book', 'a', 'BBBB'],
      ]);
    });

    test('equal entry UIDs in different books retain both sources', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: {
            for (final id in ['book-a', 'book-b'])
              id: testBook(
                id: id,
                now: now,
                entries: [testEntry(uid: 'same', constant: true, content: id)],
              ),
          },
        ),
      );
      final result = await resolver.resolve(
        request(books: ['book-a', 'book-b']),
      );
      expect(result.entries.map((e) => [e.book, e.uid, e.content]), [
        ['book-a', 'same', 'book-a'],
        ['book-b', 'same', 'book-b'],
      ]);
      final deduped = await resolver.resolve(
        request(
          books: ['book-a', 'book-b'],
          alreadyInjected: {injectionToken('book-a', 'same')},
        ),
      );
      expect(deduped.entries.single.book, 'book-b');
    });

    test(
      'mandatory allocation tier is a priority in an external sublimit',
      () async {
        final resolver = InjectionResolver(
          assetSource: FakeAssetSource(
            books: {
              'book-a': testBook(
                id: 'book-a',
                now: now,
                entries: [
                  testEntry(
                    uid: 'priority',
                    constant: true,
                    content: 'A' * 400,
                    extensions: const {
                      'budgetPolicy': {'tier': 'mandatory'},
                    },
                  ),
                ],
              ),
            },
          ),
        );
        final result = await resolver.resolve(
          request(
            budget: const ResolveInjectionsBudget(
              contextWindow: 1,
              currentEstimate: 0,
              injectRatio: 1,
            ),
          ),
        );
        expect(result.entries, isEmpty);
      },
    );

    Worldbook bigBook() {
      return testBook(
        id: 'book-a',
        now: now,
        entries: [
          testEntry(uid: '1', keys: <String>['alpha'], content: 'A' * 400),
          testEntry(uid: '2', keys: <String>['alpha'], content: 'B' * 400),
        ],
      );
    }

    test('absent budget admits everything', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{'book-a': bigBook()},
        ),
      );

      final result = await resolver.resolve(request(probe: 'alpha'));

      expect(result.entries, hasLength(2));
    });

    test('tight budget drops entries beyond the allowance', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{'book-a': bigBook()},
        ),
      );

      final result = await resolver.resolve(
        request(
          probe: 'alpha',
          budget: const ResolveInjectionsBudget(
            contextWindow: 300,
            currentEstimate: 0,
            injectRatio: 0.4,
          ),
        ),
      );

      expect(result.entries, hasLength(1));
    });

    test('exhausted window admits nothing budgeted', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{'book-a': bigBook()},
        ),
      );

      final result = await resolver.resolve(
        request(
          probe: 'alpha',
          budget: const ResolveInjectionsBudget(
            contextWindow: 1000,
            currentEstimate: 1000,
          ),
        ),
      );

      expect(result.entries, isEmpty);
    });

    test('ignoreBudget entries survive an exhausted window', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(
                  uid: '1',
                  keys: <String>['alpha'],
                  content: 'A' * 400,
                  extensions: const <String, dynamic>{'ignoreBudget': true},
                ),
                testEntry(
                  uid: '2',
                  keys: <String>['alpha'],
                  content: 'B' * 400,
                ),
              ],
            ),
          },
        ),
      );

      final result = await resolver.resolve(
        request(
          probe: 'alpha',
          budget: const ResolveInjectionsBudget(
            contextWindow: 1000,
            currentEstimate: 1000,
          ),
        ),
      );

      expect(result.entries.map((entry) => entry.uid).toList(), <String>['1']);
    });

    test('low tier yields to normal tier under pressure', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(
                  uid: '1',
                  keys: <String>['alpha'],
                  content: 'A' * 300,
                  extensions: const <String, dynamic>{
                    'budgetPolicy': <String, dynamic>{'tier': 'low'},
                  },
                ),
                testEntry(
                  uid: '2',
                  keys: <String>['alpha'],
                  content: 'B' * 300,
                  extensions: const <String, dynamic>{
                    'budgetPolicy': <String, dynamic>{'tier': 'normal'},
                  },
                ),
              ],
            ),
          },
        ),
      );

      final result = await resolver.resolve(
        request(
          probe: 'alpha',
          budget: const ResolveInjectionsBudget(
            contextWindow: 250,
            currentEstimate: 0,
            injectRatio: 0.5,
          ),
        ),
      );

      expect(
        result.entries.map((entry) => entry.uid).toList(),
        <String>['2'],
        reason: 'normal outranks low regardless of entry order',
      );
    });

    test(
      'admitted entries are returned byte-for-byte, never shortened',
      () async {
        // Budget admission is all-or-nothing. Whatever survives must equal the
        // authored content exactly; the service has no trimming path and must not
        // grow one silently.
        final book = bigBook();
        final resolver = InjectionResolver(
          assetSource: FakeAssetSource(
            books: <String, Worldbook>{'book-a': book},
          ),
        );

        final result = await resolver.resolve(request(probe: 'alpha'));

        expect(result.entries, isNotEmpty);
        final authored = <String, String>{
          for (final entry in book.entries) entry.entryUid: entry.content,
        };
        for (final entry in result.entries) {
          expect(entry.content, authored[entry.uid]);
        }
      },
    );

    test('over-budget entries are dropped whole, not truncated', () async {
      final resolver = InjectionResolver(
        assetSource: FakeAssetSource(
          books: <String, Worldbook>{
            'book-a': testBook(
              id: 'book-a',
              now: now,
              entries: [
                testEntry(
                  uid: '1',
                  keys: <String>['alpha'],
                  content: 'A' * 2000,
                ),
              ],
            ),
          },
        ),
      );

      final result = await resolver.resolve(
        request(
          probe: 'alpha',
          budget: const ResolveInjectionsBudget(
            contextWindow: 40,
            currentEstimate: 0,
            injectRatio: 0.5,
          ),
        ),
      );

      // The entry does not come back as a shortened fragment: it is absent.
      // This is why the response carries no `trimmed` flag.
      expect(result.entries, isEmpty);
    });
  });
}
