import 'dart:convert';

import '../../starry_injection_core.dart';
import '../ffi/prompt_compiler_ffi.dart';
import 'local_prompt_json.dart';

/// Stable JSON boundary shared by Dart VM verification and the JS worker.
Future<String> resolveSnapshotJson(String input) async {
  try {
    final raw = jsonDecode(input);
    if (raw is Map<String, dynamic> &&
        raw['localPrompt'] is Map<String, dynamic>) {
      return localPromptJson(raw['localPrompt'] as Map<String, dynamic>);
    }
    if (raw is Map<String, dynamic> &&
        raw['localPreset'] is Map<String, dynamic>) {
      return localPresetJson(raw['localPreset'] as Map<String, dynamic>);
    }
    if (raw is! Map || raw['snapshot'] is! Map || raw['request'] is! Map) {
      throw const InjectionProtocolException(
        'snapshot and request are required',
      );
    }
    final source = CatalogSnapshotAssetSource.fromJson(
      Map<String, dynamic>.from(raw['snapshot'] as Map),
    );
    final request = ResolveInjectionsRequest.fromJson(
      Map<String, dynamic>.from(raw['request'] as Map),
      installedEditionId: source.editionId,
    );
    if (request.assetLocators.isEmpty) {
      throw const InjectionProtocolException(
        'snapshot request requires locators',
      );
    }
    final context = raw['worldInfo'];
    final List<String>? history;
    final int? appendableDepth;
    final String? personaDescription;
    if (context == null) {
      history = null;
      appendableDepth = null;
      personaDescription = null;
    } else if (context is Map &&
        context['history'] is List &&
        (context['history'] as List).every((value) => value is String) &&
        context['appendableDepth'] is int &&
        (context['appendableDepth'] as int) >= 0 &&
        (context['appendableDepth'] as int) <=
            (context['history'] as List).length &&
        context['personaDescription'] is String) {
      history = (context['history'] as List).cast<String>();
      appendableDepth = context['appendableDepth'] as int;
      personaDescription = context['personaDescription'] as String;
    } else {
      throw const InjectionProtocolException(
        'invalid local world info context',
      );
    }
    final result = await InjectionResolver(assetSource: source).resolve(
      request,
      snapshotContext: history == null
          ? null
          : (
              history: history,
              personaDescription: personaDescription!,
              accepts: (placement) => switch (placement) {
                (
                  role: 'system',
                  position: 'before' || 'after',
                  depth: null,
                  outlet: null,
                ) =>
                  true,
                (
                  role: 'user',
                  position: 'atDepth',
                  :final depth,
                  outlet: null,
                ) =>
                  appendableDepth! > 0 &&
                      depth != null &&
                      depth >= 0 &&
                      depth <= appendableDepth,
                _ => false,
              },
            ),
    );
    return jsonEncode({'ok': true, 'result': result.toJson()});
  } on PromptCompilerFfiException catch (error) {
    return jsonEncode({
      'ok': false,
      'error': {
        'kind': error.code,
        'code': error.code,
        'message': error.message,
      },
    });
  } on Object catch (error) {
    return jsonEncode({
      'ok': false,
      'error': {
        'kind': error is InjectionProtocolException || error is FormatException
            ? 'invalid_input'
            : 'invalid_snapshot',
        // Do not include input text or credentials in the worker error envelope.
        'message': 'Snapshot core rejected ${error.runtimeType}',
      },
    });
  }
}
