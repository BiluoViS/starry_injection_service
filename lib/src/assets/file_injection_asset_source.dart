// Development / CLI asset source: reads assets from disk.
//
// This is the adapter `bin/serve.dart` and the tests use. The Flutter app will
// implement `InjectionAssetSource` over its own repositories instead — and it
// will have *less* work to do than this file, because its Drift rows already map
// column-for-column onto `Worldbook` / `Character` (see its
// `_mapWorldbookEntry` / `_mapCharacter`). Only a file-backed source needs the
// dialect parse plus the projection below.
//
// `dart:io` lives here (and in `server/`) rather than in the resolver, so the
// business layer stays testable without a filesystem.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:starry_character_card_codec/starry_character_card_codec.dart';
import 'package:starry_domain_entities/starry_domain_entities.dart';
import 'package:starry_prompt_compiler/starry_prompt_compiler.dart';

import '../protocol/resolve_injections.dart';
import 'injection_asset_source.dart';

/// One binding file entry: a host-facing id and the file backing it.
class FileAssetBindingEntry {
  const FileAssetBindingEntry({required this.id, required this.file});

  final String id;
  final String file;
}

/// The id -> file map, normally loaded from `binding.json`.
class FileAssetBinding {
  const FileAssetBinding({
    this.cards = const <FileAssetBindingEntry>[],
    this.worldbooks = const <FileAssetBindingEntry>[],
  });

  factory FileAssetBinding.fromJson(Map<String, dynamic> json) {
    return FileAssetBinding(
      cards: _entries(json['cards'], 'cards'),
      worldbooks: _entries(json['worldbooks'], 'worldbooks'),
    );
  }

  final List<FileAssetBindingEntry> cards;
  final List<FileAssetBindingEntry> worldbooks;

  static List<FileAssetBindingEntry> _entries(dynamic raw, String field) {
    if (raw == null) return const <FileAssetBindingEntry>[];
    if (raw is! List) {
      throw FormatException('binding.$field must be an array');
    }
    return raw
        .map((item) {
          if (item is! Map) {
            throw FormatException('binding.$field entries must be objects');
          }
          final map = Map<String, dynamic>.from(item);
          final id = (map['id'] ?? '').toString().trim();
          final file = (map['file'] ?? '').toString().trim();
          if (id.isEmpty || file.isEmpty) {
            throw FormatException(
              'binding.$field entries need "id" and "file"',
            );
          }
          return FileAssetBindingEntry(id: id, file: file);
        })
        .toList(growable: false);
  }
}

/// Reads cards and worldbooks from disk via a binding file.
///
/// Parsed drafts are cached per absolute path and invalidated on mtime change,
/// so editing an asset takes effect without restarting the service, while a
/// steady state does not re-parse on every request.
class FileInjectionAssetSource implements InjectionAssetSource {
  FileInjectionAssetSource({
    required this.rootDirectory,
    required FileAssetBinding binding,
    CardParseService? parser,
  }) : _binding = binding,
       _parser = parser ?? CardParseService();

  /// Loads the binding file, resolving relative asset paths against its folder.
  static Future<FileInjectionAssetSource> fromBindingFile(
    String bindingPath, {
    CardParseService? parser,
  }) async {
    final file = File(bindingPath);
    if (!file.existsSync()) {
      throw FileSystemException('binding file not found', bindingPath);
    }
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) {
      throw const FormatException('binding file must contain a JSON object');
    }
    return FileInjectionAssetSource(
      rootDirectory: p.dirname(file.absolute.path),
      binding: FileAssetBinding.fromJson(Map<String, dynamic>.from(decoded)),
      parser: parser,
    );
  }

  final String rootDirectory;
  final FileAssetBinding _binding;
  final CardParseService _parser;

  /// How many cards the binding declares.
  ///
  /// Exposed so a carrier can report a truthful health reading. Counting the
  /// declared entries rather than the parsed ones is deliberate: parsing every
  /// asset just to answer a status probe would turn a cheap call into a full
  /// disk read, and a file that fails to parse is still a card the user
  /// configured — reporting zero would send them looking for a binding problem
  /// they do not have.
  int get cardCount => _binding.cards.length;

  /// How many worldbooks the binding declares. See [cardCount].
  int get worldbookCount => _binding.worldbooks.length;
  final Map<String, _CachedAsset<CharacterDraftBundle>> _cardCache =
      <String, _CachedAsset<CharacterDraftBundle>>{};
  final Map<String, _CachedAsset<WorldBookDraftBundle>> _bookCache =
      <String, _CachedAsset<WorldBookDraftBundle>>{};

  @override
  Future<InjectionBinding> load({
    required String characterCardId,
    required List<String> worldbookIds,
  }) async {
    final cardId = characterCardId.trim();
    final card = cardId.isEmpty ? null : await _loadCard(cardId);

    final books = <ResolvedWorldbook>[];
    for (final id in worldbookIds) {
      final bundle = await _loadWorldbook(id);
      books.add(
        ResolvedWorldbook(id: id, book: _projectBook(bundle.draft, id)),
      );
    }
    final embedded = card?.embeddedWorldBook;
    return InjectionBinding(
      card: card == null ? null : _projectCard(card.draft, cardId),
      worldbooks: books,
      embeddedWorldbook: embedded == null
          ? null
          : ResolvedWorldbook(
              id: embeddedWorldbookId,
              book: _projectBook(embedded, embeddedWorldbookId),
            ),
    );
  }

  Future<CharacterDraftBundle> _loadCard(String id) async {
    final path = _resolvePath(_binding.cards, id, 'characterCard');
    final cached = _cardCache[path];
    final stamp = _stampOf(path);
    if (cached != null && cached.stamp == stamp) return cached.value;
    // Decode failures are translated rather than allowed to escape. An
    // untyped FormatException reaches the carrier as a 500, which reads as
    // "the service is broken" when the truth is "this one file is broken" --
    // and the host cannot tell the two apart, so it cannot report either.
    final ParsedCharacterPackage parsed;
    try {
      parsed = await _parser.parseCharacterFile(path);
    } on Object catch (error) {
      throw InjectionAssetNotFoundException(
        kind: 'characterCard',
        id: id,
        failure: InjectionAssetFailure.undecodable,
        detail: _decodeDetail(error),
      );
    }
    final bundle = CharacterDraftBundle(
      draft: parsed.draft,
      embeddedWorldBook: parsed.embeddedWorldBook,
    );
    _cardCache[path] = _CachedAsset<CharacterDraftBundle>(
      stamp: stamp,
      value: bundle,
    );
    return bundle;
  }

  Future<WorldBookDraftBundle> _loadWorldbook(String id) async {
    final path = _resolvePath(_binding.worldbooks, id, 'worldbook');
    final cached = _bookCache[path];
    final stamp = _stampOf(path);
    if (cached != null && cached.stamp == stamp) return cached.value;
    final ParsedWorldBookPackage parsed;
    try {
      parsed = await _parser.parseWorldBookFile(path);
    } on Object catch (error) {
      throw InjectionAssetNotFoundException(
        kind: 'worldbook',
        id: id,
        failure: InjectionAssetFailure.undecodable,
        detail: _decodeDetail(error),
      );
    }
    final bundle = WorldBookDraftBundle(
      draft: parsed.draft,
      warnings: parsed.warnings,
    );
    _bookCache[path] = _CachedAsset<WorldBookDraftBundle>(
      stamp: stamp,
      value: bundle,
    );
    return bundle;
  }

  String _resolvePath(
    List<FileAssetBindingEntry> entries,
    String id,
    String kind,
  ) {
    for (final entry in entries) {
      if (entry.id != id) continue;
      final path = p.isAbsolute(entry.file)
          ? entry.file
          : p.normalize(p.join(rootDirectory, entry.file));
      if (!File(path).existsSync()) {
        // A declared binding whose file is gone is a different problem from an
        // id nothing declares: this one points the user at the filesystem, not
        // at the binding table.
        throw InjectionAssetNotFoundException(
          kind: kind,
          id: id,
          failure: InjectionAssetFailure.missingFile,
          detail: path,
        );
      }
      return path;
    }
    throw InjectionAssetNotFoundException(
      kind: kind,
      id: id,
      failure: InjectionAssetFailure.unbound,
    );
  }

  /// A one-line decoder detail.
  ///
  /// Kept short and stripped of newlines so it stays readable in a diagnostic
  /// row; the file contents are never included, only the decoder complaint.
  static String _decodeDetail(Object error) {
    final text = error is FormatException
        ? (error.message.isEmpty ? error.toString() : error.message)
        : error.toString();
    final line = text.split(RegExp(r'[\r\n]')).first.trim();
    return line.length > 160 ? '${line.substring(0, 157)}...' : line;
  }

  String _stampOf(String path) {
    final stat = File(path).statSync();
    return '${stat.modified.microsecondsSinceEpoch}:${stat.size}';
  }

  // ---------------------------------------------------------------------------
  // Projection: editor draft -> compiler runtime model.
  //
  // Every field is written out by hand, deliberately. A reflective or
  // map-based copy would be shorter and would fail *silently*: drop
  // `selectiveLogic` and all four branches collapse to AND_ANY, drop
  // `matchWholeWords` and Chinese keywords start over-firing — in both cases
  // entries still get injected, so nothing looks broken.
  //
  // Fields that a file simply does not have (`ownerUserId`, `visibilityScope`,
  // `syncState`) get fixed placeholders rather than anything derived from the
  // clock or the environment: `resolve` promises byte-identical output for a
  // repeated request, and a `DateTime.now()` here would quietly break that.
  // ---------------------------------------------------------------------------

  /// Placeholder owner for file-backed assets: a dev source has no account.
  static const String _fileOwnerUserId = 'local-dev';

  /// Placeholder scope. `private` is the conservative choice — if this value
  /// ever reaches an authorization check, denying is the safe default.
  static const String _fileVisibilityScope = 'private';

  Worldbook _projectBook(WorldBookDraft draft, String hostFacingId) {
    return Worldbook(
      // The host-facing id, not `draft.id`: a file-backed draft mints a fresh id
      // on every parse, and this value ends up in `worldbookId` on each entry.
      id: hostFacingId,
      ownerUserId: _fileOwnerUserId,
      name: draft.name,
      description: draft.description,
      scanDepth: draft.scanDepth,
      tokenBudget: draft.tokenBudget,
      recursiveScanning: draft.recursiveScanning,
      maxRecursionDepth: draft.maxRecursionDepth,
      allowEntryCascade: draft.allowEntryCascade,
      tags: draft.tags,
      creatorNotes: draft.creatorNotes,
      extensions: draft.extensions,
      isSystem: false,
      visibilityScope: _fileVisibilityScope,
      createdAt: draft.createdAt,
      updatedAt: draft.modifiedAt,
      entries: <WorldbookEntry>[
        for (final entry in draft.entries)
          _projectEntry(entry, hostFacingId, draft),
      ],
    );
  }

  WorldbookEntry _projectEntry(
    WorldInfoEntryModel model,
    String bookId,
    WorldBookDraft draft,
  ) {
    return WorldbookEntry(
      id: 'wi:$bookId:${model.uid}',
      worldbookId: bookId,
      entryUid: model.uid,
      comment: model.comment,
      content: model.content,
      keys: model.keys,
      secondaryKeys: model.secondaryKeys,
      enabled: model.enabled,
      // `position` is already a canonical String spelling on the domain model.
      position: model.position,
      role: model.role,
      // Cross-mapped on purpose: the draft's `order` is display order, and the
      // runtime model's `entryOrder` is the same concept. Injection priority
      // travels in `insertionOrder` on both sides.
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
      characterFilter: model.characterFilter ?? const <String, dynamic>{},
      entryScanDepth: model.scanDepth,
      insertionOrder: model.insertionOrder,
      budgetPriority: model.budgetPriority,
      eligibility: model.eligibility,
      unitProjections: model.unitProjections,
      vectorizedValue: model.vectorized?.toString(),
      displayIndex: model.displayIndex,
      isFavorite: model.isFavorite,
      // Carries the runtime-policy sub-maps (`budgetPolicy`, `targetingPolicy`,
      // ...) that `WorldInfoRuntimePolicy.fromEntryExtensions` reads. Losing
      // this map would silently discard every imported policy.
      extensions: <String, dynamic>{
        ...model.extensions,
        if (model.outletName.isNotEmpty) 'outletName': model.outletName,
      },
      createdAt: draft.createdAt,
      updatedAt: draft.modifiedAt,
    );
  }

  Character _projectCard(CharacterDraft draft, String cardId) {
    return Character(
      id: cardId,
      ownerUserId: _fileOwnerUserId,
      name: draft.name,
      nickname: draft.nickname,
      description: draft.description,
      personality: draft.personality,
      scenario: draft.scenario,
      firstMessage: draft.firstMessage,
      alternateGreetings: draft.alternateGreetings,
      groupOnlyGreetings: draft.groupOnlyGreetings,
      loreConditions: draft.loreConditions,
      exampleMessages: draft.exampleMessages,
      systemPrompt: draft.systemPrompt,
      // Same field, longer name on the runtime side.
      postHistoryInstructions: draft.historyInstructions,
      depthPrompt: draft.depthPrompt,
      talkativeness: draft.talkativeness,
      creatorNotes: draft.creatorNotes,
      characterVersion: draft.characterVersion,
      tags: draft.tags,
      isSystem: false,
      visibilityScope: _fileVisibilityScope,
      createdAt: draft.createdAt,
      updatedAt: draft.modifiedAt,
    );
  }
}

/// A parsed card plus the book it carries, when it has one.
class CharacterDraftBundle {
  const CharacterDraftBundle({required this.draft, this.embeddedWorldBook});

  final CharacterDraft draft;

  /// The card's own `character_book`, already canonical. Bound implicitly with
  /// the card — the host never names it.
  final WorldBookDraft? embeddedWorldBook;
}

/// A parsed worldbook and its non-fatal import warnings.
class WorldBookDraftBundle {
  const WorldBookDraftBundle({required this.draft, this.warnings = const []});

  final WorldBookDraft draft;
  final List<String> warnings;
}

class _CachedAsset<T> {
  const _CachedAsset({required this.stamp, required this.value});

  final String stamp;
  final T value;
}
