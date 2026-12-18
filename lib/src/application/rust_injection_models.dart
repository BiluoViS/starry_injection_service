import 'package:starry_domain_entities/starry_domain_entities.dart';

import '../protocol/resolve_injections.dart' show WorldInfoPlacement;

/// Local copy of the recall reach knobs. The matching implementation itself is
/// in Rust; these are request values, not a second matcher.
class WorldInfoRecallOptions {
  const WorldInfoRecallOptions({
    this.minScore = defaultMinScore,
    this.maxCandidates = defaultMaxCandidates,
  });

  static const double defaultMinScore = 0.3;
  static const int defaultMaxCandidates = 3;

  final double minScore;
  final int maxCandidates;
}

/// Flat entry produced by the injection service before Rust matching.
class FlatInjectionEntry {
  FlatInjectionEntry({
    required this.bookId,
    required this.uid,
    required this.sourceOrder,
    required this.compiled,
  });

  final String bookId;
  final String uid;
  final int sourceOrder;
  final WorldbookEntry compiled;
  String? matchedKey;

  String get unitId => 'wi:$bookId:$uid';

  int get injectionOrder => compiled.insertionOrder;
}

/// One matched entry returned from Rust.
class RustInjectionMatch {
  const RustInjectionMatch({
    required this.book,
    required this.entry,
    required this.matchedKey,
    required this.reason,
    required this.score,
  });

  final FlatInjectionEntry book;
  final String entry;
  final String? matchedKey;
  final String reason;
  final double? score;
}

Map<String, dynamic> knowledgeEntryJson(
  FlatInjectionEntry item, {
  bool flat = false,
}) {
  final entry = item.compiled;
  final policy = _runtimePolicy(entry);
  return <String, dynamic>{
    'id': item.unitId,
    'keys': entry.keys,
    'secondary_keys': entry.secondaryKeys,
    'text': entry.content,
    'comment': entry.comment,
    'enabled': entry.enabled,
    'constant': entry.constant,
    'selective': entry.selective ? _selectiveLogic(entry.selectiveLogic) : null,
    'insertion_order': entry.insertionOrder,
    'case_sensitive': entry.caseSensitive,
    'match_whole_words': entry.matchWholeWords,
    'probability': entry.useProbability ? entry.probability : null,
    'prevent_recursion': entry.preventRecursion,
    'exclude_recursion': entry.excludeRecursion,
    'delay_until_recursion': entry.delayUntilRecursion
        ? (policy['delayLevel'] as int? ?? 1)
        : null,
    'scan_depth': flat && entry.entryScanDepth == 0 ? 1 : entry.entryScanDepth,
    'scan_sources': _scanSources(entry, policy),
    'required_term_groups': const <List<String>>[],
    'generation_triggers': entry.constant
        ? const <String>[]
        : _generationTriggers(entry, policy),
    'character_filter': _characterFilter(entry),
    if (entry.eligibility != null) 'eligibility': entry.eligibility!.toJson(),
    'projections': [
      for (final projection in entry.unitProjections) projection.toJson(),
    ],
    'output': <String, dynamic>{
      'role': _roleName(entry.role),
      'placement': <String, dynamic>{'kind': 'profile'},
      'tier': _knowledgeTier(entry, policy),
      'priority': entry.budgetPriority,
      'exempt': _ignoreBudget(entry, policy),
    },
  };
}

Map<String, dynamic> knowledgeBookJson(
  Worldbook book,
  List<FlatInjectionEntry> entries, {
  String? id,
  bool flat = false,
}) {
  return <String, dynamic>{
    'id': id ?? book.id,
    'revision': promptDigest(book.toJson()),
    'scan_depth': book.scanDepth,
    'recursive_scanning': book.recursiveScanning,
    'max_recursion_depth': book.maxRecursionDepth,
    // The injection endpoint matches every bound book in one cross-book view.
    // Whether an entry may feed cascade text is the book's own setting: an
    // explicit false keeps direct hits and blocks their text from acting as a
    // recursion clue. Per-entry `prevent_recursion` remains authoritative.
    'allow_entry_cascade': book.allowEntryCascade,
    'entries': [
      for (final entry in entries) knowledgeEntryJson(entry, flat: flat),
    ],
  };
}

Map<String, dynamic> matchRequestJson({
  required List<FlatInjectionEntry> entries,
  required Map<String, Worldbook> books,
  required String? currentInput,
  required String characterId,
  required List<String> characterTags,
  required String characterDescription,
  required String characterPersonality,
  required String characterDepthPrompt,
  required String scenario,
  required String creatorNotes,
  required String personaDescription,
  required double minScore,
  required int maxCandidates,
  bool? probeOnly,
  List<String> history = const <String>[],
  List<String> defaultScanSources = const <String>[],
  bool includeSourceText = true,
  bool flat = false,
}) {
  final selected = switch (probeOnly) {
    null => entries,
    true => entries.where(
      (entry) =>
          _scanSources(entry.compiled, _runtimePolicy(entry.compiled)).isEmpty,
    ),
    false => entries.where(
      (entry) => _scanSources(
        entry.compiled,
        _runtimePolicy(entry.compiled),
      ).isNotEmpty,
    ),
  };
  final byBook = <String, List<FlatInjectionEntry>>{};
  for (final entry in selected) {
    byBook.putIfAbsent(entry.bookId, () => <FlatInjectionEntry>[]).add(entry);
  }
  return <String, dynamic>{
    'input': <String, dynamic>{
      'books': [
        for (final book in books.entries)
          if (byBook[book.key] case final bookEntries?)
            knowledgeBookJson(
              book.value,
              bookEntries,
              id: book.key,
              flat: flat,
            ),
      ],
      'context': <String, dynamic>{
        'history': history,
        'current_input': currentInput,
        'default_scan_sources': defaultScanSources,
        'source_text': includeSourceText
            ? <String, dynamic>{
                'character_description': characterDescription,
                'character_personality': characterPersonality,
                'character_depth_prompt': characterDepthPrompt,
                'scenario': scenario,
                'creator_notes': creatorNotes,
                'persona_description': personaDescription,
              }
            : <String, dynamic>{},
        'speaker_id': characterId,
        'speaker_tags': characterTags,
        'generation_trigger': 'normal',
      },
      'access': <String, dynamic>{
        'unlocked_conditions': <String>[],
        'reached_stages': <String>['default'],
      },
      'recall': <String, dynamic>{
        'min_score': minScore,
        'max_candidates': maxCandidates,
        'require_key_overlap': true,
      },
      'injected_units': <String>[],
    },
    'environment': <String, dynamic>{},
  };
}

Map<String, dynamic> admissionRequestJson({
  required List<FlatInjectionEntry> entries,
  required int? availableTokens,
}) {
  final units = <Map<String, dynamic>>[];
  for (final item in entries) {
    final entry = item.compiled;
    final policy = _runtimePolicy(entry);
    final ignore = _ignoreBudget(entry, policy);
    units.add(<String, dynamic>{
      'unit_id': item.unitId,
      'source_resource_id': item.bookId,
      'retention': 'optional',
      'budget_tier': _admissionTier(entry, policy, ignore: ignore),
      'worldbook_id': item.bookId,
      'ignore_worldbook_budget': ignore,
      'budget_priority': entry.budgetPriority,
      'unit_projections': [
        for (final projection in entry.unitProjections) projection.toJson(),
      ],
      'cost': (entry.content.trim().length / 4).ceil() + 4,
    });
  }
  return <String, dynamic>{
    'units': units,
    'available_tokens': availableTokens,
    'input_limit': 1 << 30,
    'worldbook_available_tokens': 1 << 30,
    'policy': <String, dynamic>{
      'enabled': availableTokens != null,
      'percent': 1.0,
      'cap_tokens': availableTokens,
      'min_tokens': 0,
    },
    'worldbook_token_budgets': <String, dynamic>{},
    'mode': 'injection_allowance',
  };
}

WorldInfoPlacement placementFor(WorldbookEntry entry) {
  final outlet = _outlet(entry);
  final position = _positionName(entry.position);
  return (
    position: position,
    role: _roleName(entry.role),
    depth: position == 'atDepth' ? entry.depth : null,
    outlet: position == 'outlet' ? outlet : null,
  );
}

Map<String, dynamic> _characterFilter(WorldbookEntry entry) {
  final raw = entry.characterFilter;
  final type = raw['type'] ?? raw['mode'];
  if (type != 'include' && type != 'exclude') {
    return <String, dynamic>{'mode': 'any'};
  }
  List<String> strings(Object? value) => value is List
      ? value.whereType<String>().toList(growable: false)
      : const <String>[];
  return <String, dynamic>{
    'mode': type,
    'ids': strings(raw['character_ids'] ?? raw['ids']),
    'tags': strings(raw['tags']),
  };
}

String _positionName(String position) => switch (position) {
  'before_char' || 'beforeChar' || 'before' => 'before',
  'after_char' || 'afterChar' || 'after' => 'after',
  'at_depth' || 'atDepth' => 'atDepth',
  _ => position,
};

Map<String, dynamic> _runtimePolicy(WorldbookEntry entry) {
  final extensions = entry.extensions;
  final output = extensions['outputPolicy'];
  final budget = extensions['budgetPolicy'];
  final targeting = extensions['targetingPolicy'];
  final activation = extensions['activationPolicy'];
  return <String, dynamic>{
    if (budget is Map) ...Map<String, dynamic>.from(budget),
    if (output is Map) ...Map<String, dynamic>.from(output),
    if (targeting is Map) 'scanSources': targeting['scanSources'],
    if (activation is Map) ...Map<String, dynamic>.from(activation),
  };
}

String _knowledgeTier(WorldbookEntry entry, Map<String, dynamic> policy) {
  final tier = policy['tier'];
  if (tier is String && tier.trim().isNotEmpty) {
    return tier == 'mandatory' ? 'required' : tier;
  }
  return _ignoreBudget(entry, policy) ? 'required' : 'normal';
}

String _admissionTier(
  WorldbookEntry entry,
  Map<String, dynamic> policy, {
  required bool ignore,
}) {
  final tier = policy['tier'];
  if (tier is String && tier.trim().isNotEmpty) {
    return tier == 'required' ? 'mandatory' : tier;
  }
  return ignore ? 'mandatory' : 'normal';
}

bool _ignoreBudget(WorldbookEntry entry, Map<String, dynamic> policy) {
  return policy['ignoreLimit'] == true ||
      entry.extensions['ignoreBudget'] == true;
}

String? _outlet(WorldbookEntry entry) {
  final value =
      entry.extensions['outletName'] ?? entry.extensions['outlet_name'];
  if (value is String && value.trim().isNotEmpty) return value;
  return null;
}

List<String> _scanSources(WorldbookEntry entry, Map<String, dynamic> policy) {
  final value = policy['scanSources'] ?? entry.extensions['scanSources'];
  if (value is List) return value.whereType<String>().toList(growable: false);
  return const <String>[];
}

List<String> _generationTriggers(
  WorldbookEntry entry,
  Map<String, dynamic> policy,
) {
  final value =
      policy['generationTriggers'] ?? entry.extensions['generationTriggers'];
  if (value is List) return value.whereType<String>().toList(growable: false);
  return const <String>[];
}

String _roleName(int role) => switch (role) {
  0 => 'system',
  2 => 'user',
  _ => 'assistant',
};

String? _selectiveLogic(int value) => switch (value) {
  0 => 'and_any',
  1 => 'not_all',
  2 => 'not_any',
  3 => 'and_all',
  _ => 'and_any',
};
