import 'dart:convert';

import 'package:starry_injection_service/src/application/resolve_snapshot_json.dart';
import 'package:starry_injection_service/src/assets/catalog_snapshot_asset_source.dart';
import 'package:test/test.dart';

void main() {
  test('catalog card retains authored condition definitions', () async {
    const locator = 'account:fixture#character/card';
    final source = CatalogSnapshotAssetSource.fromJson({
      'schemaVersion': 1,
      'accountId': '1001',
      'assets': [
        {
          'locator': locator,
          'content': {
            'id': 'card',
            'name': 'Ada',
            'lore_conditions': {
              'visited': {'label': 'Visit the harbor'},
            },
          },
        },
      ],
    });
    final binding = await source.loadLocators([locator]);
    expect(binding.card!.loreConditions['visited']?.label, 'Visit the harbor');
  });
  test(
    'snapshot recall checks both character identity and locked conditions',
    () async {
      const card = 'account:fixture#character/card';
      const book = 'account:fixture#worldbook/book';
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
                          'content': {'id': 'card', 'name': 'Ada'},
                        },
                        {
                          'locator': book,
                          'content': {
                            'id': 'book',
                            'name': 'Lore',
                            'entries': [
                              {
                                'worldbook_id': 'book',
                                'entry_uid': 'locked',
                                'keys': ['orbit'],
                                'content': 'Locked orbit lore',
                                'enabled': true,
                                'use_probability': false,
                                'eligibility': {
                                  'required_conditions': ['visited'],
                                },
                              },
                              for (final type in ['include', 'exclude'])
                                {
                                  'worldbook_id': 'book',
                                  'entry_uid': type,
                                  'keys': ['orbit'],
                                  'content': '$type lore',
                                  'use_probability': false,
                                  'character_filter': {
                                    'type': type,
                                    'character_ids': ['card'],
                                  },
                                },
                            ],
                          },
                        },
                      ],
                    },
                    'request': {
                      'assetLocators': [card, book],
                      'probe': 'orbit',
                    },
                  }),
                ),
              )
              as Map<String, dynamic>;
      expect(output['ok'], isTrue, reason: '$output');
      final result = output['result'] as Map<String, dynamic>;
      final entries = result['entries'] as List<dynamic>;
      expect(entries.map((entry) => (entry as Map)['uid']), ['include']);
    },
  );
}
