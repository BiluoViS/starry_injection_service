import 'dart:convert';
import 'dart:math';

import 'package:starry_injection_service/src/ffi/prompt_compiler_ffi.dart';

const maxPromptTextLength = 24000;
const _maxMacroExpansions = 32768;

/// The DSH variable catalogue and resolver share this definition.
class LocalPromptVariables {
  LocalPromptVariables(this.input) {
    _clock = input['now'] is String
        ? DateTime.parse(input['now'] as String).toLocal()
        : DateTime.now();
    final card = input['card'] as Map<String, dynamic>?;
    for (final field in _fields) {
      final value = card?[field.$1];
      add(
        'char.${field.$1}',
        field.$2,
        '角色字段',
        value,
        aliases: field.$3,
        missing: card == null ? '角色版本不可读取' : null,
        description: _fieldDescription(field.$1),
      );
    }
    if (card != null) {
      for (final entry in card.entries) {
        if (!_fields.any((field) => field.$1 == entry.key)) {
          add('char.${entry.key}', entry.key, '角色其他字段', entry.value);
        }
        children('char.${entry.key}', entry.value);
      }
    }
    for (final field in ['text', 'depth', 'role']) {
      final name = 'char.depth_prompt.$field';
      if (!values.containsKey(name)) {
        add(
          name,
          '深度提示 $field',
          '角色子字段',
          null,
          missing: card == null ? '角色版本不可读取' : null,
        );
      }
      alias('depth_prompt.$field', name);
    }
    add('user', '用户人设名称', '用户人设', input['user']);
    alias('persona', 'user');
    add(
      'persona_description',
      '用户人设描述',
      '用户人设',
      input['description'],
      aliases: ['user_description'],
    );
    final chat = input['chat'] as Map<String, dynamic>? ?? {};
    for (final field in _chat) {
      add(
        field.$1,
        field.$2,
        '会话',
        chat[field.$1],
        aliases: field.$3,
        missing: chat.containsKey(field.$1) ? null : '当前上下文未提供',
      );
    }
    for (final name in _time) {
      add(name.$1, name.$2, '日期与时间', _ffiExpand('{{${name.$1}}}'));
    }
    add('newline', '插入换行', '工具', '\n', aliases: ['nl']);
    add('trim', '移除本宏标记', '工具', '');
    add('noop', '空操作，展开为空文本', '工具', '');
    for (final field in _functions) {
      entries.add({
        'name': field.$1,
        'macro': '{{${field.$1}}}',
        'label': field.$2,
        'group': '工具',
        'description': field.$3,
        'value': '发送或预览时生成',
        'status': 'dynamic',
        'aliases': <String>[],
      });
    }
    final custom = input['variables'] as Map<String, dynamic>? ?? {};
    for (final entry in custom.entries) {
      entries.add({
        'name': entry.key,
        'macro': '{{getvar::${entry.key}}}',
        'label': entry.key,
        'group': '自定义变量',
        'description': '读取自定义变量；本会话同名覆盖优先，空值也会覆盖默认值。',
        'value': entry.value,
        'status': entry.value == '' ? 'empty' : 'available',
        'aliases': <String>[],
      });
    }
  }

  final Map<String, dynamic> input;
  late final DateTime _clock;
  final entries = <Map<String, dynamic>>[];
  final values = <String, String>{};
  final aliases = <String, String>{};
  final unavailable = <String>{};
  final warnings = <String>{};
  var _remainingExpansions = _maxMacroExpansions;

  void alias(String name, String target) =>
      aliases[name.toLowerCase()] = target.toLowerCase();

  void add(
    String name,
    String label,
    String group,
    dynamic value, {
    List<String> aliases = const [],
    String? missing,
    String? description,
  }) {
    final rendered = value == null
        ? ''
        : value is String
        ? value
        : jsonEncode(value);
    values[name.toLowerCase()] = rendered;
    for (final nameAlias in aliases) {
      alias(nameAlias, name);
    }
    if (missing != null) unavailable.add(name.toLowerCase());
    entries.add({
      'name': name,
      'macro': '{{$name}}',
      'label': label,
      'group': group,
      'description': missing ?? description ?? '读取$label；列表和对象以 JSON 文本呈现。',
      'value': rendered,
      'status': missing != null
          ? 'unavailable'
          : value == null || rendered.isEmpty || value is List && value.isEmpty
          ? 'empty'
          : 'available',
      'aliases': aliases.map((name) => '{{$name}}').toList(),
    });
  }

  void children(String path, dynamic value, [int depth = 0]) {
    if (depth >= 8 || entries.length >= 512) return;
    final nested = value is Map<String, dynamic>
        ? value.entries
        : value is List
        ? value.asMap().entries.map((e) => MapEntry(e.key.toString(), e.value))
        : const <MapEntry<String, dynamic>>[];
    for (final child in nested) {
      if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(child.key)) continue;
      final name = '$path.${child.key}';
      add(name, name, '角色子字段', child.value);
      children(name, child.value, depth + 1);
      if (entries.length >= 512) break;
    }
  }

  static final _braces = RegExp(r'\{\{|\}\}');
  static final _argumentTokens = RegExp(r'\{\{|\}\}|::');
  static final _conditionTokens = RegExp(r'\{\{|\}\}|==|!=');

  String expand(String text, [Set<String> stack = const {}, int depth = 0]) {
    if (depth >= 32) {
      warn('宏嵌套层级过深');
      return text;
    }
    final output = StringBuffer();
    final outputLimit = text.length > maxPromptTextLength
        ? text.length
        : maxPromptTextLength;
    void write(String part) {
      if (output.length + part.length > outputLimit) {
        throw const FormatException('prompt output exceeds limit');
      }
      output.write(part);
    }

    var level = 0, start = 0, cursor = 0;
    for (final token in _braces.allMatches(text)) {
      if (token[0] == '{{') {
        if (level++ == 0) start = token.start;
      } else if (level > 0 && --level == 0) {
        if (--_remainingExpansions < 0) {
          throw const FormatException('prompt macro expansion exceeds limit');
        }
        write(text.substring(cursor, start));
        write(_expandMacro(text.substring(start, token.end), stack, depth));
        cursor = token.end;
      }
    }
    write(text.substring(cursor));
    return output.toString();
  }

  String _expandMacro(String macro, Set<String> stack, int depth) {
    final raw = macro.substring(2, macro.length - 2);
    final body = raw.trim();
    if (body.toLowerCase().startsWith('if::')) {
      final args = _splitOuter(raw.trimLeft().substring(4), _argumentTokens, 2);
      if (args.length >= 2) {
        final truth = _condition(args[0], stack, depth + 1);
        if (truth != null) {
          return expand(
            truth
                ? args[1]
                : args.length == 3
                ? args[2]
                : '',
            stack,
            depth + 1,
          );
        }
        return macro;
      }
    }
    final key = aliases[body.toLowerCase()] ?? body.toLowerCase();
    if (values.containsKey(key) && !unavailable.contains(key)) {
      if (stack.contains(key) || stack.length >= 16) {
        warn('$macro：循环引用或引用层级过深');
        return macro;
      }
      return expand(values[key]!, {...stack, key}, depth + 1);
    }
    final read = RegExp(r'^getvar::([a-zA-Z][a-zA-Z0-9_-]*)$').firstMatch(body);
    final custom = input['variables'] as Map<String, dynamic>? ?? {};
    if (read != null && custom.containsKey(read[1])) {
      final name = 'getvar::${read[1]}';
      if (stack.contains(name) || stack.length >= 16) {
        warn('$macro：循环引用或引用层级过深');
        return macro;
      }
      return expand(custom[read[1]] as String, {...stack, name}, depth + 1);
    }
    if (_function(body)) {
      return _ffiExpand(
        '{{${body.toLowerCase().split('::').first}${body.contains('::') ? body.substring(body.indexOf('::')) : ''}}}',
      );
    }
    warn(macro);
    return macro;
  }

  static List<String> _splitOuter(String text, RegExp tokens, int limit) {
    final parts = <String>[];
    var level = 0, cursor = 0, separators = 0;
    for (final token in tokens.allMatches(text)) {
      final value = token[0]!;
      if (value == '{{') {
        level++;
      } else if (value == '}}') {
        level--;
      } else if (level == 0) {
        parts.add(text.substring(cursor, token.start));
        if (value != '::') parts.add(value);
        cursor = token.end;
        if (++separators == limit) break;
      }
    }
    return [...parts, text.substring(cursor)];
  }

  bool? _condition(String raw, Set<String> stack, int depth) {
    var text = raw.trim();
    var negate = false;
    while (text.startsWith('!')) {
      negate = !negate;
      text = text.substring(1).trimLeft();
    }
    String? operand(String raw) {
      final value = raw.trim();
      final key = aliases[value.toLowerCase()] ?? value.toLowerCase();
      final resolved = expand(
        values.containsKey(key) || key.startsWith('char.')
            ? '{{$value}}'
            : value,
        stack,
        depth,
      ).trim();
      return resolved.contains('{{') ? null : resolved;
    }

    final parts = _splitOuter(text, _conditionTokens, 1);
    final left = operand(parts.first);
    if (left == null) return null;
    final bool truth;
    if (parts.length == 3) {
      final right = operand(parts[2]);
      if (right == null) return null;
      truth = parts[1] == '==' ? left == right : left != right;
    } else {
      truth = left.isNotEmpty && left != '0' && left.toLowerCase() != 'false';
    }
    return negate ? !truth : truth;
  }

  String _ffiExpand(String macro) {
    final result = PromptCompilerFfi.instance().call(
      'starry_prompt_compiler_expand_macros',
      <String, dynamic>{
        'texts': <String>[macro],
        'environment': _environment(),
        'context': <String, dynamic>{},
      },
    );
    final texts = result['texts'];
    if (texts is! List || texts.isEmpty) {
      throw const FormatException('macro expansion returned no text');
    }
    return '${texts.first}';
  }

  Map<String, dynamic> _environment() {
    final clock = _clock;
    String two(int value) => value.toString().padLeft(2, '0');
    final hour = clock.hour % 12 == 0 ? 12 : clock.hour % 12;
    return <String, dynamic>{
      'time': <String, String>{
        'time': '${two(clock.hour)}:${two(clock.minute)}',
        'time_12h':
            '${two(hour)}:${two(clock.minute)} ${clock.hour < 12 ? 'AM' : 'PM'}',
        'date': '${clock.year}-${two(clock.month)}-${two(clock.day)}',
        'date_local': '${clock.month}/${clock.day}/${clock.year}',
        'weekday': const [
          'Monday',
          'Tuesday',
          'Wednesday',
          'Thursday',
          'Friday',
          'Saturday',
          'Sunday',
        ][clock.weekday - 1],
        'day': '${clock.day}',
        'month': const [
          'January',
          'February',
          'March',
          'April',
          'May',
          'June',
          'July',
          'August',
          'September',
          'October',
          'November',
          'December',
        ][clock.month - 1],
        'year': '${clock.year}',
        'datetime':
            '${clock.year}-${two(clock.month)}-${two(clock.day)} '
            '${two(clock.hour)}:${two(clock.minute)}:${two(clock.second)}',
        'iso_date': clock.toIso8601String(),
      },
      'random_seed': Random().nextInt(1 << 32),
    };
  }

  bool _function(String body) {
    if (RegExp(r'^(random|uuid)$', caseSensitive: false).hasMatch(body)) {
      return true;
    }
    if (RegExp(
      r'^random::\d{1,9}::\d{1,9}$',
      caseSensitive: false,
    ).hasMatch(body)) {
      return true;
    }
    final roll = RegExp(
      r'^roll::(\d{0,3})d(\d{1,6})$',
      caseSensitive: false,
    ).firstMatch(body);
    if (roll != null) {
      return (int.tryParse(roll[1]!) ?? 1) <= 100 && int.parse(roll[2]!) > 0;
    }
    return RegExp(r'^pick::[^{}]+$', caseSensitive: false).hasMatch(body);
  }

  void warn(String warning) {
    if (warnings.length < 64) warnings.add(warning);
  }

  List<Map<String, dynamic>> catalogue() {
    return entries.map((entry) {
      if (entry['status'] == 'unavailable' || entry['status'] == 'dynamic') {
        return entry;
      }
      final value = expand(
        entry['group'] == '自定义变量'
            ? entry['macro'] as String
            : values[(entry['name'] as String).toLowerCase()]!,
      );
      return {
        ...entry,
        'value': value,
        if (RegExp(r'\{\{[^{}]+\}\}').hasMatch(value)) ...{
          'status': 'unavailable',
          'description': '${entry['description']} 当前值含未能展开的变量，请检查引用。',
        },
      };
    }).toList();
  }
}

const _fields = <(String, String, List<String>)>[
  ('name', '角色名称', ['char', 'charname']),
  ('nickname', '角色昵称', []),
  ('description', '角色描述', ['description']),
  ('personality', '角色性格', ['personality']),
  ('scenario', '情境', ['scenario']),
  ('first_message', '开场白', ['first_mes', 'greeting']),
  ('alternate_greetings', '备用开场白', ['alternate_greetings']),
  ('group_only_greetings', '群聊专用开场白', ['group_only_greetings']),
  ('example_messages', '示例对话', ['mes_example', 'examples']),
  ('system_prompt', '角色系统提示', ['system_prompt', 'char_system_prompt']),
  (
    'post_history_instructions',
    '历史后指令',
    ['post_history_instructions', 'jailbreak'],
  ),
  ('depth_prompt', '深度提示', ['depth_prompt']),
  ('talkativeness', '话多程度', ['talkativeness']),
  ('creator_notes', '作者备注', ['creator_notes']),
  ('character_version', '角色卡内版本文本', ['char_version', 'version']),
  ('tags', '标签', ['tags']),
  ('id', '角色卡 ID', []),
  ('owner_user_id', '角色所有者 ID', []),
  ('is_system', '是否系统角色', []),
  ('visibility_scope', '可见范围', []),
  ('created_at', '角色创建时间', []),
  ('updated_at', '角色更新时间', []),
];

String _fieldDescription(String field) => switch (field) {
  'name' => '角色的正式名称，{{char}} 与 {{charname}} 指向同一值。',
  'nickname' => '角色昵称；不自动替代正式名称。',
  'description' => '角色背景、外貌与身份等设定正文。',
  'personality' => '角色性格与行为习惯。',
  'scenario' => '对话发生的情境与初始关系。',
  'first_message' => '角色的默认开场白。',
  'alternate_greetings' => '备用开场白列表；整体为 JSON，用 .0、.1 等读取单条。',
  'group_only_greetings' => '群聊专用开场白列表；整体为 JSON，用 .0、.1 等读取单条。',
  'example_messages' => '用于展示角色说话方式的示例对话。',
  'system_prompt' => '角色卡附带的系统提示正文。',
  'post_history_instructions' => '角色卡指定的历史后指令正文。',
  'depth_prompt' => '深度提示对象；用 .text、.depth、.role 分别读取正文、深度与消息角色。',
  'talkativeness' => '角色卡设置的话多程度，数字原样转换为文本。',
  'creator_notes' => '作者留给使用者的说明与备注。',
  'character_version' => '卡内作者填写的版本文本；与服务器角色保存版无关。',
  'tags' => '角色标签列表；整体为 JSON，用 .0、.1 等读取单个标签。',
  'id' => '当前角色卡的资源标识，不是会话 ID。',
  'owner_user_id' => '快照提供的角色所有者标识；没有提供时为空。',
  'is_system' => '快照提供的系统角色标志，true/false 原样显示。',
  'visibility_scope' => '快照提供的资源可见范围；仅供读取，不赋予访问权限。',
  'created_at' => '快照内角色卡的创建时间，不是本次会话创建时间。',
  'updated_at' => '快照内该版角色卡的更新时间，不读取云端最新值。',
  _ => '读取角色卡字段。',
};
const _chat = <(String, String, List<String>)>[
  ('chat_id', '会话 ID', ['chatId']),
  ('message_count', '用户与助手消息数（排除注入与工具消息）', ['messageCount']),
  ('last_message', '最近一条用户或助手消息', ['lastMessage']),
  ('last_user_message', '最近一条用户消息', ['lastUserMessage']),
  ('last_char_message', '最近一条助手消息', ['lastCharMessage']),
  ('input', '本轮已提交的用户输入', []),
  ('idle_duration', '距最近消息的分钟数', []),
  ('original', '被覆盖的原始提示', []),
  ('snapshot_version', '当前角色保存版（区别于卡内版本文本）', []),
];
const _time = <(String, String)>[
  ('time', '时间 HH:mm'),
  ('time_12h', '十二小时制时间'),
  ('date', '日期 yyyy-MM-dd'),
  ('date_local', '日期（默认英文格式）'),
  ('weekday', '星期（英文）'),
  ('day', '日'),
  ('month', '月份（英文）'),
  ('year', '年'),
  ('datetime', '日期与时间'),
  ('iso_date', 'ISO 日期与时间'),
];
const _functions = <(String, String, String)>[
  ('random', '随机数', '每次展开生成 0–100 的整数。'),
  ('random::1::100', '指定范围随机数', '上下限均为非负整数，包含两个端点。'),
  ('roll::2d6', '掷骰', '最多 100 个骰子，返回点数总和。'),
  ('pick::选项一::选项二', '随机选项', '用 :: 分隔候选文本。'),
  ('uuid', '随机 UUID', '每次展开生成新的 UUID。'),
  ('if::条件::成立::不成立', '条件文本', '支持字段、嵌套宏、文本真值、==、!= 与 !；只展开命中的分支。'),
];

// Retained only to replay the original variable catalogue fixtures.
Future<String> replayVariableFixture(String payload) async {
  try {
    final input =
        (jsonDecode(payload) as Map)['localPrompt'] as Map<String, dynamic>;
    final texts = (input['texts'] as List).cast<String>();
    return expandVariableFixture(input, texts);
  } on FormatException {
    return jsonEncode({
      'ok': false,
      'error': {'kind': 'invalid_input'},
    });
  }
}

String expandVariableFixture(Map<String, dynamic> input, List<String> texts) {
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
