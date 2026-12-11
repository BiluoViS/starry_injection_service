import 'dart:convert';

import 'package:starry_prompt_compiler/starry_prompt_compiler.dart';
import 'package:starry_domain_entities/starry_domain_entities.dart';

import 'local_prompt_variables.dart';

/// Keep role, order and position before deciding what the host can deliver.
String localPresetJson(Map<String, dynamic> input) {
  final blocks = (input['blocks'] as List).cast<Map<String, dynamic>>();
  final character = input['character'] as String;
  final user = input['user'] as String;
  final depthPrompt = CharacterDepthPrompt.fromJson(
    input['depthPrompt'] as Map<String, dynamic>? ?? const {},
  );
  final messages = <Map<String, dynamic>>[];
  final unparsed = <int>[];
  for (final (index, block) in blocks.indexed) {
    final text = block['text'] as String;
    if (text.trim().isEmpty) continue;
    void add(String role, String position, String body, {int? depth}) {
      messages.add({
        'blockIndex': index,
        'role': role,
        'position': position,
        'text': body,
        if (depth != null) 'depth': depth,
      });
    }

    switch (block['kind']) {
      case 'examples':
        final turns = _exampleTurns(text, character: character, user: user);
        if (turns.isEmpty) {
          unparsed.add(index);
        } else {
          for (final turn in turns) {
            add(turn.role, 'beforeHistory', turn.text);
          }
        }
      case 'depth':
        if (depthPrompt.depth < 0 ||
            !['system', 'user', 'assistant'].contains(depthPrompt.role)) {
          unparsed.add(index);
        } else {
          add(depthPrompt.role, 'atDepth', text, depth: depthPrompt.depth);
        }
      case 'history':
        add('system', 'afterHistory', text);
      default:
        add(block['role'] as String? ?? 'system', 'beforeHistory', text);
    }
  }
  return jsonEncode({
    'ok': true,
    'result': {'messages': messages, 'unparsed': unparsed},
  });
}

// A card may use speaker macros (already expanded), literal character/user
// names, or explicit roles. Preserve continuation lines, and reject ambiguous
// or unlabelled preambles rather than guessing a speaker.
List<({String role, String text})> _exampleTurns(
  String text, {
  required String character,
  required String user,
}) {
  final speakers = <String, Set<String>>{};
  void label(String name, String role) {
    if (name.trim().isNotEmpty) {
      (speakers[name.trim().toLowerCase()] ??= {}).add(role);
    }
  }

  label('user', 'user');
  label('assistant', 'assistant');
  label(character, 'assistant');
  label(user, 'user');
  final turns = <({String role, String text})>[];
  final body = <String>[];
  String? role;
  bool flush() {
    if (role == null) return true;
    final content = body.join('\n').trim();
    if (content.isEmpty) return false;
    turns.add((role: role!, text: content));
    body.clear();
    role = null;
    return true;
  }

  final lineWithSpeaker = RegExp(r'^\s*([^:：]+)[:：]\s*(.*)$');
  for (final line in const LineSplitter().convert(text)) {
    final trimmed = line.trim();
    if (trimmed.toUpperCase() == '<START>') {
      if (!flush()) return const [];
      continue;
    }
    if (role == null && (trimmed.isEmpty || trimmed == '【对话示例】')) continue;
    final match = lineWithSpeaker.firstMatch(line);
    final roles = speakers[match?[1]?.trim().toLowerCase()];
    if (roles != null) {
      if (roles.length != 1 || !flush()) return const [];
      role = roles.single;
      body.add(match![2]!);
    } else if (role != null) {
      body.add(line);
    } else {
      return const [];
    }
  }
  return flush() ? turns : const [];
}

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
  final variables = LocalPromptVariables(input);
  return _result(
    texts.map(variables.expand),
    variables.warnings,
    input['catalogue'] == true ? variables.catalogue : null,
  );
}

String _result(
  Iterable<String> texts,
  Iterable<String> warnings, [
  List<Map<String, dynamic>> Function()? buildCatalogue,
]) {
  final output = <String>[];
  var length = 0;
  for (final text in texts) {
    length += text.length;
    if (text.length > maxPromptTextLength || length > 96000) {
      throw const FormatException('prompt output exceeds limit');
    }
    output.add(text);
  }
  final catalogue = buildCatalogue?.call();
  return jsonEncode({
    'ok': true,
    'result': {
      'texts': output,
      'warnings': warnings.toList(),
      if (catalogue != null) 'variables': catalogue,
    },
  });
}
