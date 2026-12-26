import 'dart:convert';
import 'dart:io';

import 'package:starry_injection_service/starry_injection_service.dart';

import 'fake_asset_source.dart';

// A fresh process guarantees this test cannot reuse an already-loaded FFI DLL.
Future<void> main() async {
  const apiKey = 'sk-starry-missing-native-test';
  const card = 'account:fixture#character/card';
  const book = 'account:fixture#worldbook/book';
  final logs = <String>[];
  final server = StarryLocalInjectionServer(
    resolver: InjectionResolver(assetSource: FakeAssetSource()),
    apiKey: apiKey,
    port: 0,
    logger: logs.add,
  );
  final client = HttpClient();
  try {
    await server.start();
    final request = await client.postUrl(
      Uri.parse('http://127.0.0.1:${server.boundPort}$corePath'),
    );
    request.headers.set('X-Starry-Api-Version', starryApiVersion);
    request.headers.set('Authorization', 'Bearer $apiKey');
    request.headers.contentType = ContentType.json;
    request.write(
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
                'entries': [
                  {
                    'worldbook_id': 'book',
                    'entry_uid': 'entry',
                    'content': 'lore',
                    'keys': ['trigger'],
                    'use_probability': false,
                  },
                ],
              },
            },
          ],
        },
        'request': {
          'assetLocators': [card, book],
          'probe': 'trigger',
          'recall': {'maxCandidates': 0},
        },
      }),
    );
    final response = await request.close();
    final body = await utf8.decoder.bind(response).join();
    if (response.statusCode != 503 ||
        body != '{"error":"native_unavailable"}') {
      throw StateError('Unexpected HTTP ${response.statusCode}: $body');
    }
    if (logs.length != 1 ||
        !logs.single.contains('error=native_unavailable') ||
        logs.single.contains('not-found-compiler')) {
      throw StateError('Unexpected core request logging');
    }
  } finally {
    client.close(force: true);
    await server.stop();
  }
}
