// Card rendering tests.
//
// The host receives finished text, so these pin two things: every canonical
// field reaches the output, and an empty field never leaves a bare heading
// behind (a stray "【场景】" with nothing under it reads to the model as an
// instruction to invent one).

import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:test/test.dart';
import 'package:starry_prompt_compiler/starry_prompt_compiler.dart';

import 'support/test_entries.dart';

void main() {
  const renderer = CardSystemTextRenderer();
  final now = DateTime.utc(2026, 1, 1);

  test('renders every populated field in reading order', () {
    final text = renderer.render(
      testCard(
        now: now,
        name: 'Michele',
        nickname: 'Mich',
        systemPrompt: 'Stay in character.',
        description: 'A cheerful investigator.',
        personality: 'Bright and stubborn.',
        scenario: 'Late shift at the office.',
        exampleMessages: '<START>\nUser: hi\nMichele: hey!',
        historyInstructions: 'Never break character.',
        depthPrompt: const CharacterDepthPrompt(text: 'Keep it playful.'),
      ),
    );

    expect(text, contains('Stay in character.'));
    expect(text, contains('你将扮演「Michele」（Mich）。'));
    expect(text, contains('【${CardSystemTextRenderer.descriptionLabel}】'));
    expect(text, contains('A cheerful investigator.'));
    expect(text, contains('【${CardSystemTextRenderer.personalityLabel}】'));
    expect(text, contains('【${CardSystemTextRenderer.scenarioLabel}】'));
    expect(text, contains('【${CardSystemTextRenderer.exampleLabel}】'));
    expect(text, contains('【${CardSystemTextRenderer.depthPromptLabel}】'));
    expect(text, contains('【${CardSystemTextRenderer.postHistoryLabel}】'));

    // The system prompt leads and post-history instructions trail: the latter
    // exist to be the last thing before the model answers.
    expect(text.indexOf('Stay in character.'), 0);
    expect(
      text.indexOf(CardSystemTextRenderer.postHistoryLabel),
      greaterThan(text.indexOf(CardSystemTextRenderer.exampleLabel)),
    );
  });

  test('omits sections whose body is empty or whitespace', () {
    final text = renderer.render(
      testCard(
        now: now,
        name: 'Aria',
        description: 'Only this.',
        personality: '   ',
        scenario: '',
      ),
    );

    expect(text, contains('【${CardSystemTextRenderer.descriptionLabel}】'));
    expect(
      text,
      isNot(contains(CardSystemTextRenderer.personalityLabel)),
      reason: 'a heading with no body would invite the model to invent one',
    );
    expect(text, isNot(contains(CardSystemTextRenderer.scenarioLabel)));
    expect(text, isNot(contains(CardSystemTextRenderer.postHistoryLabel)));
  });

  test('collapses a nickname that merely repeats the name', () {
    final text = renderer.render(
      testCard(now: now, name: 'Aria', nickname: 'Aria'),
    );
    expect(text, contains('你将扮演「Aria」。'));
    expect(text, isNot(contains('（Aria）')));
  });

  test('a name-only card still produces usable text', () {
    final text = renderer.render(testCard(now: now, name: 'Aria'));
    expect(text.trim(), '你将扮演「Aria」。');
  });

  test('macro placeholders pass through untouched', () {
    // Sanitizing `{{char}}` / `{{user}}` is the host adapter's documented job
    // (the DSH plugin rewrites them so the host's variable grammar cannot choke).
    // Rewriting them here would double-process and could corrupt card text.
    final text = renderer.render(
      testCard(
        now: now,
        name: 'Aria',
        description: '{{char}} greets {{user}}.',
      ),
    );
    expect(text, contains('{{char}} greets {{user}}.'));
  });

  test('sections are separated by a blank line', () {
    final text = renderer.render(
      testCard(now: now, name: 'Aria', description: 'D', personality: 'P'),
    );
    expect(text, contains('\n\n'));
    expect(text.contains('\n\n\n'), isFalse);
  });
}
