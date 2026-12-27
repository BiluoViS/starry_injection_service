// The business core of the service: turns a request plus canonical assets into
// "what to inject".
//
// Division of labor, deliberately strict:
//   * this class      — flatten books in host order, call the core, apply the
//                       host's dedupe set, shape the response;
//   * WorldInfoMatcher — keyword / constant / selective-logic matching;
//   * WorldInfoBudgetAdmissionService — ordering and budget admission.
//
// The service never re-implements matching or trimming. That rule exists because
// the earlier Node mock did exactly that and silently drifted from the Dart core
// (its matcher was plain substring, so `matchWholeWords`, `caseSensitive` and
// `selectiveLogic` had no effect) — and fail-open hid the divergence.

import 'dart:math';

import 'package:starry_domain_entities/starry_domain_entities.dart';

import '../assets/injection_asset_source.dart';
import '../ffi/prompt_compiler_ffi.dart';
import '../protocol/resolve_injections.dart';
import '../render/card_system_text_renderer.dart';
import 'rust_injection_models.dart';

/// Resolves one turn's injections. Pure business logic: no HTTP, no filesystem.
class InjectionResolver {
  InjectionResolver({
    required InjectionAssetSource assetSource,
    CardSystemTextRenderer renderer = const CardSystemTextRenderer(),
    void Function(String message)? logger,
    int Function()? matchRandomSeed,
  }) : _assetSource = assetSource,
       _renderer = renderer,
       _log = logger,
       _matchRandomSeed = matchRandomSeed ?? _newMatchSeed;

  // Rust owns the rolls. Each resolve gets one independent stream, which a
  // host can reproduce by supplying its seed instead of drawing a new one.
  static final _random = Random();
  static int _newMatchSeed() => _random.nextInt(1 << 30);
  final int Function() _matchRandomSeed;
  final InjectionAssetSource _assetSource;
  final CardSystemTextRenderer _renderer;

  /// Optional sink for why-was-this-injected diagnostics. See [_logDecisions].
  final void Function(String message)? _log;

  Future<ResolveInjectionsResult> resolve(
    ResolveInjectionsRequest request, {
    List<String>? assetLocators,
    ({
      List<String> history,
      String personaDescription,
      bool Function(WorldInfoPlacement) accepts,
    })?
    snapshotContext,
  }) async {
    // Nothing bound: answer immediately without touching storage, so a session
    // with no card and no books costs nothing.
    if (request.isEmptyBinding) return ResolveInjectionsResult.empty;

    final source = _assetSource;
    final locators =
        assetLocators ??
        (request.assetLocators.isEmpty ? null : request.assetLocators);
    if (request.assetLocators.isNotEmpty &&
        source is! LocatorInjectionAssetSource) {
      throw const InjectionProtocolException(
        'this asset source does not support library locators',
      );
    }
    final binding = locators != null && source is LocatorInjectionAssetSource
        ? await source.loadLocators(locators)
        : await source.load(
            characterCardId: request.characterCardId,
            worldbookIds: request.worldbookIds,
          );

    final card = binding.card == null
        ? null
        : ResolvedCard(
            name: binding.card!.name,
            systemText: _renderer.render(binding.card!),
          );

    // The card's own embedded book leads: it is the character's personal lore,
    // and placing it first gives its entries the lowest `sourceOrder`, so it wins
    // ties against the shared books bound alongside it.
    final books = <ResolvedWorldbook>[
      if (binding.embeddedWorldbook != null) binding.embeddedWorldbook!,
      ...binding.worldbooks,
    ];

    final flattened = _flatten(books);
    if (flattened.isEmpty) {
      return ResolveInjectionsResult(card: card);
    }

    final recall = _recallFor(books, request.recall);
    final boundCard = binding.card;
    final matches = snapshotContext == null
        ? _match(
            flattened,
            books,
            boundCard,
            request,
            recall,
            currentInput: request.probe,
          )
        : _match(
            flattened,
            books,
            boundCard,
            request,
            recall,
            history: snapshotContext.history,
            currentInput: null,
            personaDescription: snapshotContext.personaDescription,
          );
    if (matches.isEmpty) {
      return ResolveInjectionsResult(card: card);
    }

    final unplaced =
        <({String book, String uid, WorldInfoPlacement placement})>[];
    final placeable = snapshotContext == null
        ? matches
        : matches.where((match) {
            final placement = _placement(match.book.compiled);
            if (snapshotContext.accepts(placement)) return true;
            unplaced.add((
              book: match.book.bookId,
              uid: match.book.uid,
              placement: placement,
            ));
            return false;
          }).toList();
    final admitted = _admit(placeable, request);
    _logDecisions(matches);

    // Dedupe last, after ordering and admission, so the host's already-injected
    // set never changes which entries the core would have chosen — it only
    // suppresses re-sending. Constant entries are dropped here too: durable
    // hosts keep injected content in their log, so "always on" must not mean
    // "appended again every turn".
    final entries = <ResolvedEntry>[];
    for (final source in _inInjectionOrder(admitted)) {
      final seenContent = request.alreadyInjectedContent;
      final digest = seenContent == null
          ? null
          : promptDigest(source.compiled.content);
      final placement = snapshotContext == null
          ? null
          : _placement(source.compiled);
      if (seenContent == null
          ? request.alreadyInjected.contains(
              injectionToken(source.bookId, source.uid),
            )
          : seenContent.contains(
                  canonicalPromptJson([source.bookId, source.uid, null]),
                ) ||
                seenContent.contains(
                  canonicalPromptJson([source.bookId, source.uid, digest]),
                )) {
        continue;
      }
      entries.add(
        ResolvedEntry(
          book: source.bookId,
          uid: source.uid,
          key: source.matchedKey,
          content: source.compiled.content,
          contentDigest: digest,
          insertionOrder: source.compiled.insertionOrder,
          placement: placement,
        ),
      );
    }

    return ResolveInjectionsResult(
      card: card,
      entries: entries,
      unplaced: unplaced,
    );
  }

  WorldInfoPlacement _placement(WorldbookEntry entry) => placementFor(entry);

  /// Puts admitted entries into the response order the contract promises:
  /// `insertionOrder` ascending, ties broken by position in the flattened books.
  List<FlatInjectionEntry> _inInjectionOrder(
    List<FlatInjectionEntry> admitted,
  ) {
    return admitted.toList()..sort((a, b) {
      final byOrder = a.injectionOrder.compareTo(b.injectionOrder);
      return byOrder != 0 ? byOrder : a.sourceOrder.compareTo(b.sourceOrder);
    });
  }

  /// Flat probes and snapshot history have the same default source: history.
  /// Explicit sources remain entry-local; all entries share Rust's recursion
  /// state, recall limit and one probability stream.
  List<RustInjectionMatch> _match(
    List<FlatInjectionEntry> flattened,
    List<ResolvedWorldbook> books,
    Character? card,
    ResolveInjectionsRequest request,
    WorldInfoRecallOptions recall, {
    List<String> history = const <String>[],
    String? currentInput,
    String? personaDescription,
  }) {
    final worldbooks = {for (final book in books) book.id: book.book};
    final tags = card?.tags ?? const <String>[];
    final characterId = card?.id ?? request.characterCardId;
    final description = card?.description ?? '';
    final personality = card?.personality ?? '';
    final depthPrompt = card?.depthPrompt?.text ?? '';
    final scenario = card?.scenario ?? '';
    final creatorNotes = card?.creatorNotes ?? '';
    final persona = personaDescription ?? '';

    final payload = matchRequestJson(
      entries: flattened,
      books: worldbooks,
      currentInput: currentInput,
      characterId: characterId,
      characterTags: tags,
      characterDescription: description,
      characterPersonality: personality,
      characterDepthPrompt: depthPrompt,
      scenario: scenario,
      creatorNotes: creatorNotes,
      personaDescription: persona,
      minScore: recall.minScore,
      maxCandidates: recall.maxCandidates,
      history: history,
      flat: currentInput != null,
      randomSeed: _matchRandomSeed(),
    );
    final result = PromptCompilerFfi.instance().callAny(
      'starry_prompt_compiler_match',
      payload,
    );
    final matches = (result is Map ? result['matches'] : result) as List;
    final byIdentity = {
      for (final item in flattened) (item.bookId, item.uid): item,
    };
    final found = <(String, String), RustInjectionMatch>{};
    for (final value in matches) {
      final raw = value as Map;
      final key = (raw['book_id'] as String, raw['entry_id'] as String);
      final item = byIdentity[key];
      if (item == null) throw StateError('unknown native match identity');
      item.matchedKey = raw['matched_key'] as String?;
      found[key] = RustInjectionMatch(
        book: item,
        entry: item.unitId,
        matchedKey: item.matchedKey,
        reason: switch (raw['reason']) {
          'lexical' => 'semantic',
          final reason => '$reason',
        },
        score: (raw['score'] as num?)?.toDouble(),
      );
    }
    return [
      for (final item in flattened)
        if (found[(item.bookId, item.uid)] case final match?) match,
    ];
  }

  /// Records *why* each entry matched, without recording any of its text.
  ///
  /// Probabilistic recall makes this necessary rather than nice to have: with only
  /// keyword matching, "why did this appear" was answerable by reading the keys,
  /// but a BM25 hit is not reproducible by eye. Logging the reason and score means
  /// a surprising injection can be explained after the fact instead of guessed at.
  ///
  /// Logged: entry identity, activation reason, matched key, score. Not logged:
  /// entry content, card text, or the probe — an operator debugging injection
  /// behavior needs the decision, not the user's private prose. Entry keys are
  /// authored metadata (they are the thing being debugged), so the matched key is
  /// included while the conversation is not.
  void _logDecisions(List<RustInjectionMatch> matches) {
    final log = _log;
    if (log == null) return;
    for (final match in matches) {
      final score = match.score;
      log(
        'starry-injection match id=${match.entry} reason=${match.reason}'
        '${match.matchedKey == null ? '' : ' key=${match.matchedKey}'}'
        '${score == null ? '' : ' score=${score.toStringAsFixed(3)}'}',
      );
    }
  }

  /// Recall thresholds for this request. Recall itself always runs.
  ///
  /// Substring keyword matching only fires when the probe contains the whole key,
  /// which is backwards for Chinese: authors write 「陆离的父亲」 while users type
  /// 「你父亲怎么了」, and `contains` cannot see the shared 父亲. Recall closes that
  /// gap, so it is not optional — **there is no off switch at any layer**:
  ///
  ///  * no request field, because a host asking to disable it would be asking for
  ///    incorrect matching;
  ///  * no book field, because an author following SillyTavern habits does not know
  ///    such a field exists, and setting it once would silently break their book's
  ///    Chinese matching forever;
  ///  * and nothing observable to the user either way — a missing injection has no
  ///    error, so a switch left in the wrong position would never be found.
  ///
  /// What books *may* tune is reach, via `extensions.recallPolicy`: `minScore`
  /// filters near-zero noise, `maxCandidates` caps how many recall-only entries one
  /// turn may add. Those are creative choices like `recursive_scanning`'s depth, and
  /// merge most-permissive-wins across books (lowest floor, highest cap) so one
  /// narrowly-tuned book cannot constrain the others it is bound with. A
  /// host-supplied [override] wins over all of them.
  WorldInfoRecallOptions _recallFor(
    List<ResolvedWorldbook> books,
    ResolveInjectionsRecall? override,
  ) {
    double? minScore;
    int? maxCandidates;

    for (final book in books) {
      final policy = book.book.extensions['recallPolicy'];
      if (policy is! Map) continue;
      final settings = Map<String, dynamic>.from(policy);
      // Most permissive across books: the lowest floor, the highest cap.
      final score = settings['minScore'];
      if (score is num && (minScore == null || score < minScore)) {
        minScore = score.toDouble();
      }
      final cap = settings['maxCandidates'];
      if (cap is int && (maxCandidates == null || cap > maxCandidates)) {
        maxCandidates = cap;
      }
    }

    return WorldInfoRecallOptions(
      minScore:
          override?.minScore ??
          minScore ??
          WorldInfoRecallOptions.defaultMinScore,
      maxCandidates:
          override?.maxCandidates ??
          maxCandidates ??
          WorldInfoRecallOptions.defaultMaxCandidates,
    );
  }

  /// Flattens books into one list, strictly in host-requested order.
  ///
  /// Source position breaks display order ties in the response.
  List<FlatInjectionEntry> _flatten(List<ResolvedWorldbook> books) {
    final flattened = <FlatInjectionEntry>[];
    var index = 0;
    for (final book in books) {
      final identities = <String>{};
      for (final entry in book.book.entries) {
        if (entry.entryUid.trim().isEmpty || !identities.add(entry.entryUid)) {
          throw InjectionAssetNotFoundException(
            kind: 'worldbook',
            id: book.id,
            failure: InjectionAssetFailure.undecodable,
          );
        }
        flattened.add(
          FlatInjectionEntry(
            bookId: book.id,
            uid: entry.entryUid,
            sourceOrder: index,
            compiled: entry,
          ),
        );
        index++;
      }
    }
    return flattened;
  }

  /// Uses the Rust matcher and the Rust admission pass.
  /// This endpoint's allowance is a worldbook sublimit: ignoreBudget content
  /// remains subject to the caller's final model budget, outside this endpoint.
  List<FlatInjectionEntry> _admit(
    List<RustInjectionMatch> matches,
    ResolveInjectionsRequest request,
  ) {
    final entries = [for (final match in matches) match.book];
    final result = PromptCompilerFfi.instance().call(
      'starry_prompt_compiler_admit_flat',
      admissionRequestJson(
        entries: entries,
        availableTokens: request.budget?.availableTokens,
      ),
    );
    final selected = (result['selected_unit_ids'] as List? ?? const [])
        .cast<String>()
        .toSet();
    return [
      for (final entry in entries)
        if (selected.contains(entry.unitId)) entry,
    ];
  }
}
