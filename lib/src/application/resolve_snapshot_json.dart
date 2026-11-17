import 'dart:convert';

import '../../starry_injection_core.dart';

/// Stable JSON boundary shared by Dart VM verification and the JS worker.
Future<String> resolveSnapshotJson(String input) async {
  try {
    final raw = jsonDecode(input);
    if (raw is! Map || raw['snapshot'] is! Map || raw['request'] is! Map) {
      throw const InjectionProtocolException(
        'snapshot and request are required',
      );
    }
    final request = ResolveInjectionsRequest.fromJson(
      Map<String, dynamic>.from(raw['request'] as Map),
    );
    if (request.assetLocators.isEmpty) {
      throw const InjectionProtocolException(
        'snapshot request requires locators',
      );
    }
    final source = CatalogSnapshotAssetSource.fromJson(
      Map<String, dynamic>.from(raw['snapshot'] as Map),
    );
    final result = await InjectionResolver(
      assetSource: source,
    ).resolve(request);
    return jsonEncode({'ok': true, 'result': result.toJson()});
  } on Object catch (error) {
    return jsonEncode({
      'ok': false,
      'error': {
        'kind': error is InjectionProtocolException
            ? 'invalid_input'
            : 'invalid_snapshot',
        // Do not include input text or credentials in the worker error envelope.
        'message': 'Snapshot core rejected ${error.runtimeType}',
      },
    });
  }
}
