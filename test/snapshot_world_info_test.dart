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
  Map<String, dynamic> bookFields = const <String, dynamic>{},
  List<Map<String, dynamic>> extraBooks = const <Map<String, dynamic>>[],
}) async {
  final extraIds = [for (final extra in extraBooks) extra['id'] as String];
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
                        'tags': ['tag-alpha'],
                      },
                    },
                    {
                      'locator': book,
                      'content': {
                        'id': 'book',
                        'scan_depth': bookDepth,
                        ...bookFields,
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
                    for (final extra in extraBooks)
                      {
                        'locator': 'account:fixture#worldbook/${extra['id']}',
                        'content': {
                          'use_probability': false,
                          ...extra,
                          'entries': [
                            for (final entry
                                in extra['entries'] as List<dynamic>)
                              {
                                'worldbook_id': extra['id'],
                                'use_probability': false,
                                ...Map<String, dynamic>.from(entry as Map),
                              },
                          ],
                        },
                      },
                  ],
                },
                'request': {
                  'assetLocators': [
                    card,
                    book,
                    for (final id in extraIds) 'account:fixture#worldbook/$id',
                  ],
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

  test('book cascade switch keeps direct hits and defaults to true', () async {
    final entries = [
      {...entry('direct', 'alpha'), 'content': 'cascade-beta'},
      {...entry('cascade', 'beta'), 'content': 'second'},
    ];
    final cascadeOn = {'recursive_scanning': true, 'max_recursion_depth': 2};
    final enabled = await resolve(
      entries,
      history: ['alpha'],
      bookFields: cascadeOn,
    );
    expect((enabled['entries'] as List).map((e) => e['uid']), [
      'direct',
      'cascade',
    ]);
    final disabled = await resolve(
      entries,
      history: ['alpha'],
      bookFields: {...cascadeOn, 'allow_entry_cascade': false},
    );
    expect((disabled['entries'] as List).map((e) => e['uid']), ['direct']);
  });

  test(
    'entry prevent_recursion blocks cascade without dropping direct hit',
    () async {
      final entries = [
        {
          ...entry('direct', 'alpha'),
          'content': 'cascade-beta',
          'prevent_recursion': true,
        },
        {...entry('cascade', 'beta'), 'content': 'second'},
      ];
      final result = await resolve(
        entries,
        history: ['alpha'],
        bookFields: {'recursive_scanning': true, 'max_recursion_depth': 2},
      );
      expect((result['entries'] as List).map((e) => e['uid']), ['direct']);
    },
  );

  test('cascade follows book depth and cross-book boundaries', () async {
    final chain = [
      {...entry('a', 'alpha'), 'content': 'cascade-beta'},
      {...entry('b', 'cascade-beta'), 'content': 'cascade-gamma'},
      {...entry('c', 'cascade-gamma'), 'content': 'leaf'},
    ];
    final oneLevel = await resolve(
      chain,
      history: ['alpha'],
      bookFields: {'recursive_scanning': true, 'max_recursion_depth': 1},
    );
    expect((oneLevel['entries'] as List).map((e) => e['uid']), ['a', 'b']);
    final twoLevels = await resolve(
      chain,
      history: ['alpha'],
      bookFields: {'recursive_scanning': true, 'max_recursion_depth': 2},
    );
    expect((twoLevels['entries'] as List).map((e) => e['uid']), [
      'a',
      'b',
      'c',
    ]);
    final crossBook = await resolve(
      [
        {...entry('a', 'alpha'), 'content': 'cross-key'},
      ],
      history: ['alpha'],
      bookFields: {'recursive_scanning': true, 'max_recursion_depth': 2},
      extraBooks: [
        {
          'id': 'other',
          'scan_depth': 2,
          'recursive_scanning': true,
          'max_recursion_depth': 2,
          'entries': [
            {...entry('other', 'cross-key'), 'content': 'other-body'},
          ],
        },
      ],
    );
    expect(
      (crossBook['entries'] as List).map((e) => '${e['book']}/${e['uid']}'),
      ['$book/a', 'account:fixture#worldbook/other/other'],
    );
    final noCascade = await resolve(
      [
        {...entry('a', 'alpha'), 'content': 'cross-key'},
      ],
      history: ['alpha'],
      bookFields: {
        'recursive_scanning': true,
        'max_recursion_depth': 2,
        'allow_entry_cascade': false,
      },
      extraBooks: [
        {
          'id': 'other',
          'scan_depth': 2,
          'recursive_scanning': true,
          'max_recursion_depth': 2,
          'entries': [
            {...entry('other', 'cross-key'), 'content': 'other-body'},
          ],
        },
      ],
    );
    expect(
      (noCascade['entries'] as List).map((e) => '${e['book']}/${e['uid']}'),
      ['$book/a'],
    );
  });

  test('history hits feed cascade and character filters still apply', () async {
    final entries = [
      {...entry('hist', 'old-key'), 'content': 'cascade-key'},
      {
        ...entry('filtered', 'cascade-key'),
        'content': 'hidden',
        'character_filter': {
          'type': 'exclude',
          'tags': ['tag-alpha'],
        },
      },
      {
        ...entry('allowed', 'cascade-key'),
        'content': 'visible',
        'character_filter': {
          'type': 'include',
          'tags': ['tag-alpha'],
        },
      },
    ];
    final result = await resolve(
      entries,
      history: ['old-key'],
      bookFields: {'recursive_scanning': true, 'max_recursion_depth': 2},
    );
    expect((result['entries'] as List).map((e) => e['uid']), [
      'hist',
      'allowed',
    ]);
  });
}
