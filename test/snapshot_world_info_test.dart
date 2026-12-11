import 'dart:convert';

import 'package:starry_injection_service/src/application/resolve_snapshot_json.dart';
import 'package:test/test.dart';

const card = 'account:fixture#character/card';
const book = 'account:fixture#worldbook/book';

Future<Map<String, dynamic>> resolve(
  List<Map<String, dynamic>> entries, {
  List<String>? history,
  int bookDepth = 2,
  int appendableDepth = 1,
  Map<String, dynamic>? budget,
}) async {
  final output =
      jsonDecode(
            await resolveSnapshotJson(
              jsonEncode({
                'snapshot': {
                  'schemaVersion': 1,
                  'accountId': '1001',
                  'assets': [
                    {
                      'locator': card,
                      'content': {
                        'id': 'card',
                        'name': 'Ada',
                        'description': 'card-key',
                      },
                    },
                    {
                      'locator': book,
                      'content': {
                        'id': 'book',
                        'scan_depth': bookDepth,
                        'entries': [
                          for (final entry in entries)
                            {
                              'worldbook_id': 'book',
                              'use_probability': false,
                              ...entry,
                            },
                        ],
                      },
                    },
                  ],
                },
                'request': {
                  'assetLocators': [card, book],
                  'probe': 'latest-key',
                  'recall': {'maxCandidates': 0},
                  if (budget != null) 'budget': budget,
                },
                if (history != null)
                  'worldInfo': {
                    'history': history,
                    'appendableDepth': appendableDepth,
                    'personaDescription': 'persona-key',
                  },
              }),
            ),
          )
          as Map<String, dynamic>;
  expect(output['ok'], isTrue, reason: '$output');
  return output['result'] as Map<String, dynamic>;
}

Map<String, dynamic> entry(String id, String keyword) => {
  'entry_uid': id,
  'content': id,
  'keys': [keyword],
};

void main() {
  test(
    'fixed historical positions translate at the immutable file boundary',
    () async {
      const edition =
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      const cardId = 'a1234567-0000-4000-8000-000000000001';
      const bookId = 'a1234567-0000-4000-8000-000000000002';
      const cardLocator = 'edition:$edition#character/$cardId';
      const bookLocator = 'edition:$edition#worldbook/$bookId';
      Future<Map<String, dynamic>> fixed(Object position) async =>
          jsonDecode(
                await resolveSnapshotJson(
                  jsonEncode({
                    'snapshot': {
                      'schemaVersion': 1,
                      'editionId': edition,
                      'assets': [
                        {
                          'locator': cardLocator,
                          'content': {'id': cardId, 'name': 'Ada'},
                        },
                        {
                          'locator': bookLocator,
                          'content': {
                            'id': bookId,
                            'entries': [
                              {
                                'uid': 'fixed',
                                'keys': ['harbor'],
                                'content': '  原文😀  ',
                                'use_probability': false,
                                'position': position,
                              },
                            ],
                          },
                        },
                      ],
                    },
                    'request': {
                      'assetLocators': [cardLocator, bookLocator],
                      'probe': 'harbor',
                    },
                  }),
                ),
              )
              as Map<String, dynamic>;
      for (final position in [0, 'before_char', ' BeforeCharDefs ']) {
        final output = await fixed(position);
        expect(output['ok'], isTrue, reason: '$output');
        final delivered = (output['result']['entries'] as List).single;
        expect(delivered['content'], '  原文😀  ');
        expect(delivered['uid'], 'fixed');
        expect(delivered['book'], bookLocator);
      }
      final invalid = await fixed(8);
      expect(invalid['ok'], isFalse);
    },
  );

  test(
    'snapshot uses real message boundaries, book depth and explicit sources',
    () async {
      final entries = [
        entry('base', 'previous-key'),
        entry('old', 'old-key'),
        {...entry('narrow', 'previous-key'), 'entry_scan_depth': 1},
        {...entry('wide', 'old-key'), 'entry_scan_depth': 3},
        {...entry('zero', 'latest-key'), 'entry_scan_depth': 0},
        entry('no-card-leak', 'card-key'),
        {
          ...entry('persona', 'persona-key'),
          'entry_scan_depth': 0,
          'extensions': {
            'targetingPolicy': {
              'scanSources': ['persona_description'],
            },
          },
        },
      ];
      final contextual = await resolve(
        entries,
        history: ['old-key', 'previous-key', 'latest-key'],
      );
      expect((contextual['entries'] as List).map((e) => e['uid']), [
        'base',
        'wide',
        'persona',
      ]);
      final flat = await resolve(entries);
      expect((flat['entries'] as List).map((e) => e['uid']), ['zero']);
      expect(
        (flat['entries'] as List).single.containsKey('placement'),
        isFalse,
      );
    },
  );

  test(
    'an unplaceable match is reported without consuming the injection budget',
    () async {
      final result = await resolve(
        [
          {
            ...entry('missing-anchor', 'latest-key'),
            'position': 'at_depth',
            'depth': 2,
            'role': 2,
            'insertion_order': -10,
          },
          {...entry('tail', 'latest-key'), 'position': 'at_depth', 'role': 2},
        ],
        history: ['previous-key', 'latest-key'],
        budget: {'contextWindow': 5, 'currentEstimate': 0, 'injectRatio': 1},
      );
      final delivered = (result['entries'] as List).single;
      expect(delivered['uid'], 'tail');
      expect(delivered['placement'], {
        'position': 'atDepth',
        'role': 'user',
        'depth': 0,
      });
      expect(result['unplaced'], [
        {
          'book': book,
          'uid': 'missing-anchor',
          'placement': {'position': 'atDepth', 'role': 'user', 'depth': 2},
        },
      ]);
    },
  );

  test(
    'depth zero needs a current user message as its placement anchor',
    () async {
      final result = await resolve(
        [
          {...entry('tail', 'latest-key'), 'position': 'at_depth', 'role': 2},
        ],
        history: ['latest-key'],
        appendableDepth: 0,
      );
      expect(result['entries'], isEmpty);
      expect(result['unplaced'], [
        {
          'book': book,
          'uid': 'tail',
          'placement': {'position': 'atDepth', 'role': 'user', 'depth': 0},
        },
      ]);
    },
  );
}
