import 'dart:convert';

import 'package:starry_injection_service/src/application/resolve_snapshot_json.dart';
import 'package:test/test.dart';

Future<Map<String, dynamic>> run(
  List<String> texts, {
  Map<String, dynamic>? card,
  Map<String, dynamic>? variables,
}) async {
  final envelope =
      jsonDecode(
            await resolveSnapshotJson(
              jsonEncode({
                'localPrompt': {
                  'texts': texts,
                  'card': card,
                  'user': '旅人',
                  'description': '{{user}}的描述',
                  'now': '2030-01-02T03:04:05',
                  'chat': {
                    'chat_id': 'session',
                    'message_count': 0,
                    'input': '已经提交',
                  },
                  'variables': variables ?? {},
                  'catalogue': true,
                },
              }),
            ),
          )
          as Map<String, dynamic>;
  expect(envelope['ok'], isTrue, reason: envelope.toString());
  return envelope['result'] as Map<String, dynamic>;
}

void main() {
  test('角色字段、子字段与别名读取同一快照，自定义值为零或空也不丢失', () async {
    final result = await run(
      [
        '{{char}}/{{char.name}}/{{description}}/{{char.description}}',
        '{{char.alternate_greetings.1}}/{{depth_prompt.text}}/{{char.depth_prompt.depth}}',
        '{{char.talkativeness}}/{{char.is_system}}/{{char.tags}}/{{getvar::Empty}}',
        '{{char.group_only_greetings.0}}/{{group_only_greetings}}',
      ],
      card: {
        'name': 'Ada',
        'description': '{{user}}认识的{{char}}',
        'alternate_greetings': ['你好', '再见'],
        'group_only_greetings': ['大家好'],
        'depth_prompt': {'text': '保持{{char}}的口吻', 'depth': 0, 'role': 'system'},
        'talkativeness': 0,
        'is_system': false,
        'tags': ['旅途', '冒险'],
      },
      variables: {'Empty': ''},
    );
    expect(result['texts'], [
      'Ada/Ada/旅人认识的Ada/旅人认识的Ada',
      '再见/保持Ada的口吻/0',
      '0/false/["旅途","冒险"]/',
      '大家好/["大家好"]',
    ]);
    final catalogue = (result['variables'] as List)
        .cast<Map<String, dynamic>>();
    expect(
      catalogue.firstWhere((row) => row['name'] == 'char.description')['value'],
      '旅人认识的Ada',
    );
    expect(
      catalogue.firstWhere((row) => row['name'] == 'Empty')['status'],
      'empty',
    );
  });

  test('时间、历史、本轮输入和工具宏能展开，未知宏保留并提示', () async {
    final result = await run(
      [
        '{{time}}/{{date}}/{{datetime}}/{{chatId}}/{{messageCount}}/{{input}}',
        '{{if::false::成立::不成立}}/{{random::7::7}}/{{roll::1d1}}/{{pick::唯一}}/{{nl}}',
        '{{lastCharMessage}}/{{original}}/{{setvar::x::y}}',
      ],
      card: {'name': 'Ada'},
    );
    expect(result['texts'], [
      '03:04/2030-01-02/2030-01-02 03:04:05/session/0/已经提交',
      '不成立/7/1/唯一/\n',
      '{{lastCharMessage}}/{{original}}/{{setvar::x::y}}',
    ]);
    expect(
      result['warnings'],
      containsAll(['{{lastCharMessage}}', '{{original}}', '{{setvar::x::y}}']),
    );
  });

  test('条件支持角色字段、跨行正文及嵌套宏，只展开选中的分支', () async {
    final result = await run(
      [
        '{{char.name}}{{if::char.nickname::（昵称：{{char.nickname}}）::}}',
        '{{if::char.scenario::场景：\n{{char.scenario}}::{{missing}}}}',
        '{{if::persona_description::{{persona_description}}::无描述}}',
        '{{if::char.talkativeness == 0::{{if::!char.nickname::安静}}::热闹}}',
        '{{if::{{getvar::mode}} != Normal::特殊::普通}}',
        '{{if::char.talkativeness::有值::零}}',
        '{{if::char.unknown::不应输出::也不应输出}}',
      ],
      card: {'name': 'Ada', 'scenario': '和{{user}}见面', 'talkativeness': 0},
      variables: {'mode': 'Normal'},
    );
    expect(result['texts'], [
      'Ada',
      '场景：\n和旅人见面',
      '旅人的描述',
      '安静',
      '普通',
      '零',
      '{{if::char.unknown::不应输出::也不应输出}}',
    ]);
    expect(result['warnings'], ['{{char.unknown}}']);
  });

  test('角色不可读取时不编造名称；空字段、未知变量和循环引用可区分', () async {
    final unavailable = await run(['{{char}}/{{user}}']);
    expect(unavailable['texts'], ['{{char}}/旅人']);
    final result = await run(
      ['{{getvar::loop}}/{{char.nickname}}/{{getvar::missing}}'],
      card: {'name': 'Ada'},
      variables: {'loop': '{{getvar::loop}}'},
    );
    expect(result['texts'], ['{{getvar::loop}}//{{getvar::missing}}']);
    expect(
      (result['warnings'] as List).any(
        (value) => value.toString().contains('循环引用'),
      ),
      isTrue,
    );
    final rows = (result['variables'] as List).cast<Map<String, dynamic>>();
    expect(
      rows.firstWhere((row) => row['name'] == 'loop')['status'],
      'unavailable',
    );
    expect(
      rows.firstWhere((row) => row['name'] == 'char.nickname')['status'],
      'empty',
    );
  });

  test(
    'repeated nested expansion is bounded even when it produces no text',
    () async {
      final variables = {
        'V0': '',
        for (var layer = 1; layer <= 8; layer++)
          'V$layer': '{{getvar::V${layer - 1}}}' * 10,
      };
      final envelope =
          jsonDecode(
                await resolveSnapshotJson(
                  jsonEncode({
                    'localPrompt': {
                      'texts': ['{{getvar::V8}}'],
                      'variables': variables,
                    },
                  }),
                ),
              )
              as Map<String, dynamic>;
      expect(envelope['ok'], isFalse);
      expect(envelope['error'], containsPair('kind', 'invalid_input'));
    },
  );
}
