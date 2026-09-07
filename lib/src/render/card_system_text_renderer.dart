// Renders a canonical character card into the text the host puts in its system
// prompt.
//
// The host receives finished text, not fields: assembling it here keeps a single
// source of truth for card wording across every host, and the DSH plugin's
// documented job is only to place (and macro-sanitize) what it gets.
//
// Section order follows the card's own reading order — who the character is,
// then how they behave, then the situation, then examples, then the trailing
// instructions that must survive closest to the response.

import 'package:starry_prompt_compiler/starry_prompt_compiler.dart';

/// Builds `systemText` for a [Character].
class CardSystemTextRenderer {
  const CardSystemTextRenderer();

  /// Section labels, kept as constants so tests assert against one definition.
  static const String descriptionLabel = '角色描述';
  static const String personalityLabel = '性格';
  static const String scenarioLabel = '场景';
  static const String exampleLabel = '对话示例';
  static const String depthPromptLabel = '角色提示';
  static const String postHistoryLabel = '重要指令';

  String render(Character card) {
    final sections = <String>[];

    // A bare system prompt comes first and unlabeled: card authors write it as
    // the top-level instruction, so wrapping it in a heading would demote it.
    _addRaw(sections, card.systemPrompt);

    final name = card.name.trim();
    if (name.isNotEmpty) {
      final nickname = card.nickname.trim();
      sections.add(
        nickname.isEmpty || nickname == name
            ? '你将扮演「$name」。'
            : '你将扮演「$name」（$nickname）。',
      );
    }

    _addSection(sections, descriptionLabel, card.description);
    _addSection(sections, personalityLabel, card.personality);
    _addSection(sections, scenarioLabel, card.scenario);
    _addSection(sections, exampleLabel, card.exampleMessages);
    _addSection(sections, depthPromptLabel, card.depthPrompt?.text ?? '');

    // Post-history instructions stay last: their whole purpose is to be the
    // final thing before the model answers.
    //
    // `CharacterDraft` spells this field `historyInstructions`; it is the same
    // thing under a shorter name (`character_draft.dart` reads it from
    // `projection.advanced.postHistoryInstructions` and writes it back out under
    // the long name).
    _addSection(sections, postHistoryLabel, card.postHistoryInstructions);

    return sections.join('\n\n');
  }

  /// Appends `【label】\nbody`, skipping empty bodies so no bare heading ships.
  void _addSection(List<String> sections, String label, String value) {
    final body = value.trim();
    if (body.isEmpty) return;
    sections.add('【$label】\n$body');
  }

  void _addRaw(List<String> sections, String value) {
    final body = value.trim();
    if (body.isEmpty) return;
    sections.add(body);
  }
}
