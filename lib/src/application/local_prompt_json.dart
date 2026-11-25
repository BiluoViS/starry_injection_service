import 'dart:convert';

import 'package:starry_prompt_compiler/starry_prompt_compiler.dart';

/// Private DSH worker operation. The external flat-injection contract is unchanged.
String localPromptJson(Map<String, dynamic> input) {
  final texts = (input['texts'] as List).cast<String>();
  final rule = input['rule'] as Map<String, dynamic>?;
  if (rule != null) {
    final service = RegexService();
    final pattern = '/${rule['pattern']}/${rule['flags']}';
    if (service.getRegex(pattern) == null) {
      throw const FormatException('invalid regex');
    }
    final epoch = DateTime.utc(1970);
    final script = RegexScript(
      id: 'dsh',
      scriptName: 'dsh',
      findRegex: pattern,
      replaceString: rule['replacement'] as String,
      placement: const [],
      createdAt: epoch,
      updatedAt: epoch,
    );
    final result = texts.map((text) => service.runRegexScript(script, text));
    return _result(result, const []);
  }
  final context = MacroContext(
    characterName: input['character'] as String,
    userName: input['user'] as String,
    userDescription: input['description'] as String,
  );
  final values = input['variables'] as Map<String, dynamic>;
  final transformer = PromptContentTransformer(
    macroService: MacroService(context),
    chatId: 'dsh',
    localOverrides: values,
  );
  final warnings = <String>{};
  final token = RegExp(r'\{\{([^{}]+)\}\}');
  final read = RegExp(r'^getvar::([a-zA-Z][a-zA-Z0-9_-]*)$');
  final results = texts.map(
    (text) => text.replaceAllMapped(token, (match) {
      final body = match[1]!.trim();
      final alias = body.toLowerCase();
      final name = read.firstMatch(body)?[1];
      if (alias == 'char' ||
          alias == 'user' ||
          alias == 'persona_description') {
        return transformer.expand('{{$alias}}');
      }
      if (name != null && values.containsKey(name)) {
        return transformer.expand('{{getvar::$name}}');
      }
      if (warnings.length < 64) warnings.add(match[0]!);
      return match[0]!;
    }),
  );
  return _result(results, warnings);
}

String _result(Iterable<String> texts, Iterable<String> warnings) {
  final output = <String>[];
  var length = 0;
  for (final text in texts) {
    length += text.length;
    if (text.length > 24000 || length > 96000) {
      throw const FormatException('prompt output exceeds limit');
    }
    output.add(text);
  }
  return jsonEncode({
    'ok': true,
    'result': {'texts': output, 'warnings': warnings.toList()},
  });
}
