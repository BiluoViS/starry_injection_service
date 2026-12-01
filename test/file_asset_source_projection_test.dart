// Guards the one piece of genuinely new logic in the draft -> runtime move:
// `FileInjectionAssetSource`'s projection.
//
// Why this file has to exist, even though 113 other tests pass: the resolver
// tests now *construct* runtime models directly, so they no longer exercise the
// projection at all. And the real fixtures leave most advanced fields at their
// defaults, so an end-to-end run would happily agree with a projection that
// dropped `selectiveLogic`, `matchWholeWords` or the policy sub-maps — every
// entry would still be injected, just with the wrong matching semantics. That is
// exactly the failure mode the earlier Node mock had.
//
// So the fixtures below set every field to a *non-default* value: any field the
// projection forgets to carry shows up as a concrete mismatch instead of an
// accidental agreement.

import 'dart:convert';
import 'dart:io';

import 'package:starry_character_card_codec/starry_character_card_codec.dart';
import 'package:starry_injection_service/starry_injection_service_dev.dart';
import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:starry_prompt_compiler/starry_prompt_compiler.dart';
import 'package:test/test.dart';

void main() {
  group('file asset source projection', () {
    late Directory temp;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('starry-projection-');
    });

    tearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    /// Writes a canonical worldbook whose every entry field is off-default.
    Future<FileInjectionAssetSource> sourceWith(
      Map<String, dynamic> bookJson, {
      Map<String, dynamic>? cardJson,
    }) async {
      File('${temp.path}/book.json').writeAsStringSync(jsonEncode(bookJson));
      final binding = <String, dynamic>{
        'worldbooks': <dynamic>[
          <String, dynamic>{'id': 'book-a', 'file': 'book.json'},
        ],
        if (cardJson != null)
          'cards': <dynamic>[
            <String, dynamic>{'id': 'card-a', 'file': 'card.json'},
          ],
      };
      if (cardJson != null) {
        File('${temp.path}/card.json').writeAsStringSync(jsonEncode(cardJson));
      }
      File('${temp.path}/binding.json').writeAsStringSync(jsonEncode(binding));
      return FileInjectionAssetSource.fromBindingFile(
        '${temp.path}/binding.json',
        parser: CardParseService(),
      );
    }

    test(
      'stable file role identity admits scoped shared and embedded lore',
      () async {
        Map<String, dynamic> book(String uid) => {
          'name': 'Scoped',
          'entries': [
            {
              'uid': uid,
              'content': '$uid body',
              'enabled': true,
              'constant': true,
              'use_probability': false,
              'eligibility': {
                'speaker_scope': ['card-a'],
              },
            },
          ],
        };
        final source = await sourceWith(
          book('shared'),
          cardJson: {'name': 'Ada', 'character_book': book('embedded')},
        );
        final result = await InjectionResolver(assetSource: source).resolve(
          const ResolveInjectionsRequest(
            characterCardId: 'card-a',
            worldbookIds: ['book-a'],
            probe: '',
          ),
        );
        expect(result.entries.map((entry) => entry.uid), [
          'embedded',
          'shared',
        ]);
        expect(
          (await source.load(
            characterCardId: 'card-a',
            worldbookIds: [],
          )).card!.id,
          'card-a',
        );
      },
    );

    test('every entry field survives the projection', () async {
      // Deliberately all non-default: 0/false/'' would pass even if the
      // projection dropped the field.
      final source = await sourceWith(<String, dynamic>{
        'name': 'Projection Book',
        'description': 'book description',
        'scan_depth': 7,
        'token_budget': 4096,
        'recursive_scanning': true,
        'max_recursion_depth': 5,
        'allow_entry_cascade': false,
        'tags': <String>['t1', 't2'],
        'creator_notes': 'notes',
        'extensions': <String, dynamic>{'bookExt': 'kept'},
        'entries': <dynamic>[
          <String, dynamic>{
            'uid': 'e-1',
            'comment': 'the comment',
            'content': 'the content',
            'keys': <String>['k1', 'k2'],
            'secondary_keys': <String>['s1'],
            'enabled': true,
            'position': 'after_char',
            'role': 2,
            'order': 11,
            'depth': 9,
            'probability': 55,
            'use_probability': true,
            'sticky': 3,
            'cooldown': 4,
            'delay': 6,
            'selective_logic': 3,
            'case_sensitive': true,
            'match_whole_words': true,
            'constant': true,
            'selective': true,
            'group': 'grp',
            'group_weight': 77,
            'group_override': 1,
            'use_group': true,
            'use_group_scoring': true,
            'prevent_recursion': true,
            'exclude_recursion': true,
            'delay_until_recursion': true,
            'automation_id': 'auto-1',
            'add_memo': true,
            'character_filter': <String, dynamic>{'type': 'include'},
            'scan_depth': 8,
            'insertion_order': -100,
            'budget_priority': 80,
            'eligibility': {
              'required_conditions': ['visited'],
              'speaker_scope': ['card-a'],
            },
            'unit_projections': [
              {
                'asset_id': 'shared-book',
                'revision': 'a',
                'unit_id': 'entry',
                'scope': 'default',
              },
            ],
            'display_index': 12,
            'is_favorite': true,
            'extensions': <String, dynamic>{
              'budgetPolicy': <String, dynamic>{'tier': 'low'},
              'targetingPolicy': <String, dynamic>{
                'scanSources': <String>['history', 'scenario'],
              },
            },
          },
        ],
      });

      final binding = await source.load(
        characterCardId: '',
        worldbookIds: <String>['book-a'],
      );
      final book = binding.worldbooks.single.book;
      final entry = book.entries.single;

      // Book level.
      expect(book.id, 'book-a', reason: 'host-facing id, not the parsed id');
      expect(book.name, 'Projection Book');
      expect(book.description, 'book description');
      expect(book.scanDepth, 7);
      expect(book.tokenBudget, 4096);
      expect(book.recursiveScanning, isTrue);
      expect(book.extensions['bookExt'], 'kept');

      // Book-level scan/cascade settings and authoring metadata. These were once
      // dropped by the codec (`_worldBookFromJson` and `_normalizeWorldBookJson`
      // never read them), so every file silently ran at the draft defaults; the
      // fixture above asks for non-default values on all four so a regression
      // fails here loudly instead of quietly agreeing with the defaults.
      //
      // `maxRecursionDepth` is the one with runtime effect: it caps keyword
      // cascading once `recursiveScanning` is on.
      expect(book.maxRecursionDepth, 5);
      expect(book.allowEntryCascade, isFalse);
      expect(book.tags, <String>['t1', 't2']);
      expect(book.creatorNotes, 'notes');

      // Entry identity and text.
      expect(entry.entryUid, 'e-1');
      expect(entry.worldbookId, 'book-a');
      expect(entry.comment, 'the comment');
      expect(entry.content, 'the content');
      expect(entry.keys, <String>['k1', 'k2']);
      expect(entry.secondaryKeys, <String>['s1']);
      expect(entry.budgetPriority, 80);
      expect(entry.eligibility!.requiredConditions, ['visited']);
      expect(entry.eligibility!.speakerScope, ['card-a']);
      expect(entry.unitProjections.single.assetId, 'shared-book');

      // Matching semantics — the fields whose loss is invisible at runtime.
      expect(
        entry.selectiveLogic,
        3,
        reason: 'AND_ALL, not the AND_ANY default',
      );
      expect(entry.caseSensitive, isTrue);
      expect(entry.matchWholeWords, isTrue);
      expect(entry.constant, isTrue);
      expect(entry.selective, isTrue);
      expect(entry.enabled, isTrue);

      // Ordering and placement.
      expect(entry.insertionOrder, -100);
      expect(entry.entryOrder, 11, reason: 'draft `order` is display order');
      expect(entry.position, 'after_char');
      expect(entry.role, 2);
      expect(entry.depth, 9);

      // Gating.
      expect(entry.probability, 55);
      expect(entry.useProbability, isTrue);
      expect(entry.sticky, 3);
      expect(entry.cooldown, 4);
      expect(entry.delay, 6);

      // Grouping and recursion.
      expect(entry.groupName, 'grp');
      expect(entry.groupWeight, 77);
      expect(entry.groupOverride, 1);
      expect(entry.useGroup, isTrue);
      expect(entry.useGroupScoring, isTrue);
      expect(entry.preventRecursion, isTrue);
      expect(entry.excludeRecursion, isTrue);
      expect(entry.delayUntilRecursion, isTrue);

      // Misc.
      expect(entry.automationId, 'auto-1');
      expect(entry.addMemo, isTrue);
      expect(entry.characterFilter['type'], 'include');
      expect(entry.entryScanDepth, 8);
      expect(entry.displayIndex, 12);
      expect(entry.isFavorite, isTrue);
    });

    test('runtime policy sub-maps reach the compiler', () async {
      // The projection carries `extensions` wholesale; this asserts the policy
      // actually parses out the other side, because that is what the resolver
      // reads for budget tier and scan scoping.
      final source = await sourceWith(<String, dynamic>{
        'name': 'Policy Book',
        'entries': <dynamic>[
          <String, dynamic>{
            'uid': 'p-1',
            'content': 'policy content',
            'keys': <String>['alpha'],
            'extensions': <String, dynamic>{
              'budgetPolicy': <String, dynamic>{'tier': 'low'},
              'targetingPolicy': <String, dynamic>{
                'scanSources': <String>['history', 'scenario'],
              },
            },
          },
        ],
      });

      final binding = await source.load(
        characterCardId: '',
        worldbookIds: <String>['book-a'],
      );
      final compiled = WorldInfoEntry.fromCanonicalEntry(
        binding.worldbooks.single.book.entries.single,
      );

      expect(compiled.runtimePolicy.budget.tier, 'low');
      expect(
        compiled.runtimePolicy.targeting.scanSources,
        <WorldInfoScanSource>[
          WorldInfoScanSource.history,
          WorldInfoScanSource.scenario,
        ],
      );
    });

    test('placeholder fields are deterministic across loads', () async {
      // `resolve` promises byte-identical output for a repeated request, so the
      // fields a file cannot supply must not come from the clock.
      final source = await sourceWith(<String, dynamic>{
        'name': 'Stable Book',
        'entries': <dynamic>[
          <String, dynamic>{
            'uid': 's-1',
            'content': 'c',
            'keys': <String>['a'],
          },
        ],
      });

      final first = await source.load(
        characterCardId: '',
        worldbookIds: <String>['book-a'],
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final second = await source.load(
        characterCardId: '',
        worldbookIds: <String>['book-a'],
      );

      final a = first.worldbooks.single.book;
      final b = second.worldbooks.single.book;
      expect(a.ownerUserId, b.ownerUserId);
      expect(a.visibilityScope, b.visibilityScope);
      expect(a.syncState, b.syncState);
      expect(a.createdAt, b.createdAt);
      expect(a.updatedAt, b.updatedAt);
      expect(a.entries.single.createdAt, b.entries.single.createdAt);
      expect(a.entries.single.updatedAt, b.entries.single.updatedAt);
    });

    test('embedded book keeps the fixed card:embedded id', () async {
      final source = await sourceWith(
        <String, dynamic>{
          'name': 'Shared',
          'entries': <dynamic>[
            <String, dynamic>{
              'uid': 'w-1',
              'content': 'shared',
              'keys': <String>['shared'],
            },
          ],
        },
        cardJson: <String, dynamic>{
          'spec': 'chara_card_v2',
          'spec_version': '2.0',
          'data': <String, dynamic>{
            'name': 'Embedded Owner',
            'description': 'desc',
            'character_book': <String, dynamic>{
              'name': 'Inner',
              'entries': <dynamic>[
                <String, dynamic>{
                  'uid': 'i-1',
                  'content': 'inner lore',
                  'keys': <String>['inner'],
                  'selectiveLogic': 2,
                  'matchWholeWords': true,
                },
              ],
            },
          },
        },
      );

      final binding = await source.load(
        characterCardId: 'card-a',
        worldbookIds: <String>['book-a'],
      );

      final embedded = binding.embeddedWorldbook;
      expect(embedded, isNotNull);
      expect(embedded!.id, 'card:embedded');
      expect(embedded.book.id, 'card:embedded');
      final inner = embedded.book.entries.single;
      expect(inner.worldbookId, 'card:embedded');
      // The embedded path shares the projection, so dialect fields must land too.
      expect(inner.selectiveLogic, 2);
      expect(inner.matchWholeWords, isTrue);
    });

    test('card fields survive the projection', () async {
      final source = await sourceWith(
        <String, dynamic>{'name': 'Unused', 'entries': <dynamic>[]},
        cardJson: <String, dynamic>{
          'spec': 'chara_card_v2',
          'spec_version': '2.0',
          'data': <String, dynamic>{
            'name': 'Projected Card',
            'nickname': 'PC',
            'description': 'card description',
            'personality': 'card personality',
            'scenario': 'card scenario',
            'first_mes': 'hello there',
            'alternate_greetings': <String>['alt one'],
            'group_only_greetings': <String>['group greeting'],
            'lore_conditions': {
              'visited': {'label': 'Visit the harbor'},
            },
            'mes_example': 'example dialogue',
            'system_prompt': 'system prompt text',
            'post_history_instructions': 'trailing instructions',
            'creator_notes': 'creator notes',
            'character_version': '1.2.3',
            'tags': <String>['tag-a'],
            'extensions': <String, dynamic>{
              'depth_prompt': <String, dynamic>{'prompt': 'depth text'},
            },
          },
        },
      );

      final binding = await source.load(
        characterCardId: 'card-a',
        worldbookIds: const <String>[],
      );
      final card = binding.card;

      expect(card, isNotNull);
      expect(card!.name, 'Projected Card');
      expect(card.nickname, 'PC');
      expect(card.description, 'card description');
      expect(card.personality, 'card personality');
      expect(card.scenario, 'card scenario');
      expect(card.firstMessage, 'hello there');
      expect(card.alternateGreetings, <String>['alt one']);
      expect(card.groupOnlyGreetings, ['group greeting']);
      expect(card.loreConditions['visited']?.label, 'Visit the harbor');
      expect(card.exampleMessages, 'example dialogue');
      expect(card.systemPrompt, 'system prompt text');
      // The draft calls this `historyInstructions`; same value, longer name here.
      expect(card.postHistoryInstructions, 'trailing instructions');
      expect(card.creatorNotes, 'creator notes');
      expect(card.characterVersion, '1.2.3');
      expect(card.tags, <String>['tag-a']);
      expect(card.depthPrompt?.text, 'depth text');
    });
  });
}
