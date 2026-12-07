import 'package:starry_domain_entities/starry_domain_entities.dart';
import 'package:starry_prompt_compiler/starry_prompt_compiler.dart';

import '../protocol/resolve_injections.dart';
import 'injection_asset_source.dart';

/// Complete catalog fields assembled by the host, with no network or file IO.
///
/// The host verifies authorization, generations and digests before calling this
/// source. This adapter only translates the catalog's canonical storage fields;
/// matching and admission remain in [InjectionResolver].
class CatalogSnapshotAssetSource implements LocatorInjectionAssetSource {
  CatalogSnapshotAssetSource.fromJson(Map<String, dynamic> snapshot) {
    final edition = snapshot['editionId'];
    final account = snapshot['accountId'];
    if (snapshot['schemaVersion'] != 1 || snapshot['assets'] is! List) {
      throw const InjectionProtocolException('invalid catalog snapshot');
    }
    if (snapshot.containsKey('editionId')) {
      if (snapshot.containsKey('accountId') ||
          edition is! String ||
          !_editionDigest.hasMatch(edition)) {
        throw const InjectionProtocolException(
          'invalid installed edition identity',
        );
      }
      _editionId = edition;
    } else if (account is! String || account.isEmpty) {
      throw const InjectionProtocolException(
        'invalid catalog account identity',
      );
    }
    final owner = _editionId == null ? account as String : '[device-library]';
    final assets = snapshot['assets'] as List;
    if (assets.isEmpty || assets.length > 256) {
      throw const InjectionProtocolException('invalid snapshot asset count');
    }
    for (final raw in assets) {
      final asset = _map(raw, 'asset');
      final locator = asset['locator'];
      if (locator is! String ||
          !_validLocator(locator) ||
          _cards.containsKey(locator) ||
          _books.containsKey(locator)) {
        throw const InjectionProtocolException('invalid snapshot locator');
      }
      final content = _map(asset['content'], 'content');
      final id = locator.substring(locator.lastIndexOf('/') + 1);
      if (content['id'] != id) {
        throw const InjectionProtocolException('snapshot identity mismatch');
      }
      if (locator.contains('#character/')) {
        _cards[locator] = _card(content, owner, id);
      } else {
        _books[locator] = _book(content, owner, id, fixed: _editionId != null);
      }
    }
    if (_cards.length != 1) {
      throw const InjectionProtocolException('snapshot requires one character');
    }
  }

  String? _editionId;
  String? get editionId => _editionId;
  static final _editionDigest = RegExp(r'^[0-9a-f]{64}$');
  static final _accountLocator = RegExp(
    r'^account:[^#/:\s]+#(character|worldbook)/[^#/\s]+$',
  );
  static final _editionLocator = RegExp(
    r'^edition:[0-9a-f]{64}#(character|worldbook)/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );
  bool _validLocator(String value) => _editionId == null
      ? _accountLocator.hasMatch(value)
      : value.startsWith('edition:$_editionId#') &&
            _editionLocator.hasMatch(value);

  final _cards = <String, Character>{};
  final _books = <String, Worldbook>{};
  static final _epoch = DateTime.utc(1970);

  @override
  Future<InjectionBinding> load({
    required String characterCardId,
    required List<String> worldbookIds,
  }) async {
    throw const InjectionProtocolException(
      'catalog snapshot requires locators',
    );
  }

  @override
  Future<InjectionBinding> loadLocators(List<String> locators) async {
    if ((_editionId != null &&
            locators.length != _cards.length + _books.length) ||
        locators.toSet().length != locators.length ||
        locators.where(_cards.containsKey).length != 1 ||
        locators.any(
          (locator) =>
              !_cards.containsKey(locator) && !_books.containsKey(locator),
        )) {
      throw const InjectionProtocolException('snapshot selection mismatch');
    }
    return InjectionBinding(
      card: _cards[locators.singleWhere(_cards.containsKey)],
      worldbooks: [
        for (final locator in locators)
          if (_books.containsKey(locator))
            ResolvedWorldbook(id: locator, book: _books[locator]!),
      ],
    );
  }

  static Character _card(Map<String, dynamic> data, String owner, String id) {
    return Character(
      id: id,
      ownerUserId: owner,
      name: _text(data, 'name'),
      nickname: _text(data, 'nickname'),
      description: _text(data, 'description'),
      personality: _text(data, 'personality'),
      scenario: _text(data, 'scenario'),
      firstMessage: _text(data, 'first_message'),
      alternateGreetings: _strings(data, 'alternate_greetings'),
      groupOnlyGreetings: _strings(data, 'group_only_greetings'),
      loreConditions: parseLoreConditions(data['lore_conditions']),
      exampleMessages: _text(data, 'example_messages'),
      systemPrompt: _text(data, 'system_prompt'),
      postHistoryInstructions: _text(data, 'post_history_instructions'),
      depthPrompt: data['depth_prompt'] == null
          ? null
          : CharacterDepthPrompt.fromJson(
              _map(data['depth_prompt'], 'depth_prompt'),
            ),
      talkativeness: parseTalkativeness(data['talkativeness']),
      creatorNotes: _text(data, 'creator_notes'),
      characterVersion: _text(data, 'character_version'),
      tags: _strings(data, 'tags'),
      isSystem: false,
      visibilityScope: 'private',
      createdAt: _epoch,
      updatedAt: _epoch,
    );
  }

  static Worldbook _book(
    Map<String, dynamic> data,
    String owner,
    String id, {
    required bool fixed,
  }) {
    final entries = data['entries'];
    if (entries is! List) {
      throw const InjectionProtocolException(
        'snapshot entries must be complete',
      );
    }
    final models = <WorldInfoEntryModel>[];
    final seen = <String>{};
    for (final (index, raw) in entries.indexed) {
      final entry = _map(raw, 'entry');
      // Older formal bytes may predate stable published UIDs. Derive a
      // deterministic ID from the immutable this-worldbook position only.
      final uid = fixed
          ? entry['uid'] ?? 'fixed-entry:$index'
          : entry['entry_uid'];
      if ((!fixed && entry['worldbook_id'] != id) ||
          uid is! String ||
          uid.isEmpty ||
          !seen.add(uid)) {
        throw const InjectionProtocolException(
          'invalid snapshot entry identity',
        );
      }
      // Catalog stores display order and UID under their first-class names.
      models.add(
        WorldInfoEntryModel.fromJson({
          ...entry,
          'id': 0,
          'uid': uid,
          if (!fixed) ...{
            'order': entry['entry_order'] ?? 0,
            'group': entry['group_name'] ?? '',
            'vectorized': entry['vectorized_value'],
            'scan_depth': entry['entry_scan_depth'],
          },
        }),
      );
    }
    return Worldbook(
      id: id,
      ownerUserId: owner,
      name: _text(data, 'name'),
      description: _text(data, 'description'),
      scanDepth: data['scan_depth'] as int? ?? WorldBookDraft.defaultScanDepth,
      tokenBudget: data['token_budget'] as int?,
      recursiveScanning: data['recursive_scanning'] as bool? ?? false,
      maxRecursionDepth: data['max_recursion_depth'] as int? ?? 3,
      allowEntryCascade: data['allow_entry_cascade'] as bool? ?? true,
      tags: _strings(data, 'tags'),
      creatorNotes: _text(data, 'creator_notes'),
      extensions: data['extensions'] == null
          ? const {}
          : _map(data['extensions'], 'extensions'),
      isSystem: false,
      visibilityScope: 'private',
      createdAt: _epoch,
      updatedAt: _epoch,
      entries: [
        for (final model in models)
          WorldbookEntry(
            id: 'wi:$id:${model.uid}',
            worldbookId: id,
            entryUid: model.uid,
            comment: model.comment,
            content: model.content,
            keys: model.keys,
            secondaryKeys: model.secondaryKeys,
            enabled: model.enabled,
            position: model.position,
            role: model.role,
            entryOrder: model.order,
            depth: model.depth,
            probability: model.probability,
            useProbability: model.useProbability,
            sticky: model.sticky,
            cooldown: model.cooldown,
            delay: model.delay,
            selectiveLogic: model.selectiveLogic,
            caseSensitive: model.caseSensitive,
            matchWholeWords: model.matchWholeWords,
            constant: model.constant,
            selective: model.selective,
            groupName: model.group,
            groupWeight: model.groupWeight,
            groupOverride: model.groupOverride,
            useGroup: model.useGroup,
            useGroupScoring: model.useGroupScoring,
            preventRecursion: model.preventRecursion,
            excludeRecursion: model.excludeRecursion,
            delayUntilRecursion: model.delayUntilRecursion,
            automationId: model.automationId,
            addMemo: model.addMemo,
            characterFilter: model.characterFilter ?? const {},
            entryScanDepth: model.scanDepth,
            insertionOrder: model.insertionOrder,
            budgetPriority: model.budgetPriority,
            eligibility: model.eligibility,
            unitProjections: model.unitProjections,
            vectorizedValue: model.vectorized?.toString(),
            displayIndex: model.displayIndex,
            isFavorite: model.isFavorite,
            extensions: {
              ...model.extensions,
              if (model.outletName.isNotEmpty) 'outletName': model.outletName,
            },
            createdAt: _epoch,
            updatedAt: _epoch,
          ),
      ],
    );
  }

  static Map<String, dynamic> _map(Object? raw, String field) {
    if (raw is! Map) {
      throw InjectionProtocolException('$field must be an object');
    }
    return Map<String, dynamic>.from(raw);
  }

  static String _text(Map<String, dynamic> data, String field) {
    final value = data[field];
    if (value == null) return '';
    if (value is! String) {
      throw InjectionProtocolException('$field must be text');
    }
    return value;
  }

  static List<String> _strings(Map<String, dynamic> data, String field) {
    final value = data[field];
    if (value == null) return const [];
    if (value is! List || value.any((item) => item is! String)) {
      throw InjectionProtocolException('$field must be a string array');
    }
    return value.cast<String>();
  }
}
