// Builders for the compiler runtime models used by resolver tests.
//
// These emit `WorldbookEntry` / `Worldbook` / `Character` — the same types the
// asset seam hands over in production — so resolver tests exercise exactly the
// shape the resolver consumes. Dialect translation is the codec's job and is
// covered by the codec's own tests, plus the projection tests in
// `file_asset_source_projection_test.dart`.

import 'package:starry_domain_entities/starry_domain_entities.dart';

/// Fixed timestamp for fixtures that do not care about time.
///
/// A constant rather than `DateTime.now()`: nothing in matching or admission
/// reads these, and a moving value would undermine the "same request resolves
/// byte-identically" assertions.
final DateTime testEpoch = DateTime.utc(2024, 1, 1);

WorldbookEntry testEntry({
  required String uid,
  String bookId = 'book',
  List<String> keys = const <String>[],
  List<String> secondaryKeys = const <String>[],
  String content = 'entry content',
  String comment = '',
  String position = 'before_char',
  bool constant = false,
  bool enabled = true,
  bool selective = false,
  int selectiveLogic = 0,
  bool caseSensitive = false,
  bool matchWholeWords = false,
  int insertionOrder = 0,
  int budgetPriority = 0,
  Map<String, dynamic> extensions = const <String, dynamic>{},
}) {
  return WorldbookEntry(
    id: 'wi:$bookId:$uid',
    worldbookId: bookId,
    entryUid: uid,
    comment: comment,
    content: content,
    keys: keys,
    secondaryKeys: secondaryKeys,
    enabled: enabled,
    position: position,
    role: 0,
    entryOrder: 0,
    depth: 0,
    probability: 100,
    // Probability is off so entries are deterministic: the compiler's
    // probability gate consults the wall clock.
    useProbability: false,
    sticky: 0,
    cooldown: 0,
    delay: 0,
    selectiveLogic: selectiveLogic,
    caseSensitive: caseSensitive,
    matchWholeWords: matchWholeWords,
    constant: constant,
    selective: selective,
    groupName: '',
    groupWeight: 0,
    groupOverride: 0,
    useGroup: false,
    useGroupScoring: false,
    preventRecursion: false,
    excludeRecursion: false,
    delayUntilRecursion: false,
    automationId: '',
    addMemo: false,
    characterFilter: const <String, dynamic>{},
    entryScanDepth: null,
    insertionOrder: insertionOrder,
    budgetPriority: budgetPriority,
    vectorizedValue: null,
    displayIndex: 0,
    isFavorite: false,
    extensions: extensions,
    createdAt: testEpoch,
    updatedAt: testEpoch,
  );
}

Worldbook testBook({
  required String id,
  required DateTime now,
  required List<WorldbookEntry> entries,
  String name = 'Test Book',
  bool recursiveScanning = false,
  int maxRecursionDepth = 3,
  bool allowEntryCascade = true,
  Map<String, dynamic> extensions = const <String, dynamic>{},
}) {
  return Worldbook(
    id: id,
    ownerUserId: 'test-owner',
    name: name,
    description: '',
    scanDepth: 4,
    tokenBudget: null,
    // Off by default, matching both the canonical default and SillyTavern's.
    recursiveScanning: recursiveScanning,
    maxRecursionDepth: maxRecursionDepth,
    allowEntryCascade: allowEntryCascade,
    tags: const <String>[],
    creatorNotes: '',
    extensions: extensions,
    isSystem: false,
    visibilityScope: 'private',
    createdAt: now,
    updatedAt: now,
    entries: entries,
  );
}

Character testCard({
  required DateTime now,
  String id = 'card-a',
  String name = 'Tester',
  String nickname = '',
  String description = '',
  String personality = '',
  String scenario = '',
  String exampleMessages = '',
  String systemPrompt = '',
  String historyInstructions = '',
  String creatorNotes = '',
  List<String> tags = const <String>[],
  CharacterDepthPrompt? depthPrompt,
}) {
  return Character(
    id: id,
    ownerUserId: 'test-owner',
    name: name,
    nickname: nickname,
    description: description,
    personality: personality,
    scenario: scenario,
    firstMessage: '',
    alternateGreetings: const <String>[],
    exampleMessages: exampleMessages,
    systemPrompt: systemPrompt,
    // The parameter keeps the draft's shorter spelling so existing call sites
    // read unchanged; the runtime model spells it out in full.
    postHistoryInstructions: historyInstructions,
    depthPrompt: depthPrompt,
    talkativeness: 0.5,
    creatorNotes: creatorNotes,
    characterVersion: '',
    tags: tags,
    isSystem: false,
    visibilityScope: 'private',
    createdAt: now,
    updatedAt: now,
  );
}
