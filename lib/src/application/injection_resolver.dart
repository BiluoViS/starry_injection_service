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

import 'package:starry_prompt_compiler/starry_prompt_compiler.dart';

import '../assets/injection_asset_source.dart';
import '../protocol/resolve_injections.dart';
import '../render/card_system_text_renderer.dart';

/// Resolves one turn's injections. Pure business logic: no HTTP, no filesystem.
class InjectionResolver {
  InjectionResolver({
    required InjectionAssetSource assetSource,
    CardSystemTextRenderer renderer = const CardSystemTextRenderer(),
    WorldInfoMatcher matcher = const WorldInfoMatcher(),
    WorldInfoBudgetAdmissionService admission =
        const WorldInfoBudgetAdmissionService(),
    void Function(String message)? logger,
  }) : _assetSource = assetSource,
       _renderer = renderer,
       _matcher = matcher,
       _admission = admission,
       _log = logger;

  final InjectionAssetSource _assetSource;
  final CardSystemTextRenderer _renderer;
  final WorldInfoMatcher _matcher;
  final WorldInfoBudgetAdmissionService _admission;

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
            boundCard,
            request,
            _recursionDepthFor(books),
            recall,
          )
        : _matcher.findMatchingEntriesWithMetadata(
            entries: [for (final entry in flattened) entry.compiled],
            context: WorldInfoMatchContext(
              historyMessages: snapshotContext.history,
              defaultScanSources: const [WorldInfoScanSource.history],
              personaDescription: snapshotContext.personaDescription,
              characterDescription: boundCard?.description ?? '',
              characterPersonality: boundCard?.personality ?? '',
              characterDepthPrompt: boundCard?.depthPrompt?.text ?? '',
              scenario: boundCard?.scenario ?? '',
              creatorNotes: boundCard?.creatorNotes ?? '',
            ),
            characterId: boundCard?.id ?? request.characterCardId,
            characterTags: boundCard?.tags ?? const [],
            worldbooks: {for (final book in books) book.id: book.book},
            generationTrigger: 'normal',
            recall: recall,
          );
    if (matches.isEmpty) {
      return ResolveInjectionsResult(card: card);
    }

    final unplaced =
        <({String book, String uid, WorldInfoPlacement placement})>[];
    final placeable = snapshotContext == null
        ? matches
        : matches.where((match) {
            final placement = _placement(match.entry);
            if (snapshotContext.accepts(placement)) return true;
            final source = flattened.firstWhere(
              (item) => item.compiled.id == match.entry.id,
            );
            unplaced.add((
              book: source.bookId,
              uid: source.uid,
              placement: placement,
            ));
            return false;
          }).toList();
    final admitted = _admit(placeable, flattened, request);
    _logDecisions(matches);

    // Dedupe last, after ordering and admission, so the host's already-injected
    // set never changes which entries the core would have chosen — it only
    // suppresses re-sending. Constant entries are dropped here too: durable
    // hosts keep injected content in their log, so "always on" must not mean
    // "appended again every turn".
    final entries = <ResolvedEntry>[];
    for (final unit in _inInjectionOrder(admitted.units, flattened)) {
      final source = flattened.firstWhere((item) => item.unitId == unit.unitId);
      final seenContent = request.alreadyInjectedContent;
      final digest = seenContent == null
          ? null
          : promptDigest(unit.expandedText);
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
          content: unit.expandedText,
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

  WorldInfoPlacement _placement(WorldInfoEntry entry) => (
    position: entry.position.name,
    role: entry.messageRole,
    depth: entry.position == WorldInfoPosition.atDepth ? entry.depth : null,
    outlet: entry.position == WorldInfoPosition.outlet
        ? entry.outletName
        : null,
  );

  /// Puts the admitted units into the response order the contract promises:
  /// `insertionOrder` ascending, ties broken by position in the flattened books.
  ///
  /// This has to happen *here*, not before admission.
  /// [WorldInfoBudgetAdmissionService] sorts only internally, to decide who gets
  /// the remaining tokens; the plan it returns is the input order minus the
  /// dropped units. So the service still owns *presentation* order, while the
  /// core still owns *priority* — and feeding it units in flatten order is what
  /// makes its `sourceOrder` tie-break mean "position in the host's book list"
  /// instead of "whichever keyword the user happened to type first".
  List<CompiledPromptUnit> _inInjectionOrder(
    List<CompiledPromptUnit> units,
    List<_FlatEntry> flattened,
  ) {
    final sourceOrderById = <String, int>{
      for (final item in flattened) item.unitId: item.sourceOrder,
    };
    return units.toList()..sort((a, b) {
      final byOrder = a.injectionOrder.compareTo(b.injectionOrder);
      if (byOrder != 0) return byOrder;
      return (sourceOrderById[a.unitId] ?? 0).compareTo(
        sourceOrderById[b.unitId] ?? 0,
      );
    });
  }

  /// Runs the compiler's matcher, scanning each entry's declared sources only.
  ///
  /// Entries are matched in two groups because the scan scope is per-entry, and
  /// the matcher takes one context per call:
  ///
  ///  * entries with no explicit `scanSources` scan **the probe only**. That is
  ///    SillyTavern's default (`matchCharacterDescription` and friends default to
  ///    off), and it matters enormously here: the matcher treats an empty source
  ///    list as "scan everything", so handing it a context pre-filled with card
  ///    text would make every card keyword fire on every turn — a plain "你好"
  ///    would drag in the entire worldbook because the card mentions 折光, 叶漫
  ///    and so on.
  ///  * entries that *did* opt in (the codec translated their `match*` flags into
  ///    canonical `scanSources`) get the full context, and the matcher scopes it
  ///    down to exactly the sources they asked for.
  ///
  /// Both groups see the same entry list, so cross-entry recursion still works;
  /// results are merged de-duplicated and restored to flatten order.
  ///
  /// Note what this method deliberately does **not** do: it does not sort by
  /// priority. Ordering is the admission service's job — it owns the five-key
  /// precedence (mandatory, ignoreBudget, tier, injectionOrder, sourceOrder).
  /// Pre-sorting here would either duplicate that logic or, worse, disagree with
  /// it. All this restores is the deterministic flatten order, so the two matcher
  /// passes cannot make the hand-off depend on which group matched first.
  ///
  /// [maxRecursionDepth] comes from the books' own settings (see
  /// [_recursionDepthFor]) rather than the matcher's default, because the matcher
  /// always cascades and only the book knows whether it should.
  ///
  /// [recall] likewise comes from the books (see [_recallFor]); when disabled the
  /// matcher behaves exactly as it did before the channel existed.
  List<WorldInfoMatch> _match(
    List<_FlatEntry> flattened,
    Character? card,
    ResolveInjectionsRequest request,
    int maxRecursionDepth,
    WorldInfoRecallOptions recall,
  ) {
    final entries = flattened
        .map((item) => item.compiled)
        .toList(growable: false);
    final tags = card?.tags ?? const <String>[];

    final probeOnly = WorldInfoMatchContext(history: request.probe);
    final full = WorldInfoMatchContext(
      history: request.probe,
      characterDescription: card?.description ?? '',
      characterPersonality: card?.personality ?? '',
      characterDepthPrompt: card?.depthPrompt?.text ?? '',
      scenario: card?.scenario ?? '',
      creatorNotes: card?.creatorNotes ?? '',
    );

    final hasOptIn = entries.any(
      (entry) => entry.runtimePolicy.targeting.scanSources.isNotEmpty,
    );

    String matchKey(WorldInfoEntry entry) => '${entry.worldbookId}:${entry.id}';
    final merged = <String, WorldInfoMatch>{};
    void collect(
      WorldInfoMatchContext context,
      bool Function(WorldInfoEntry) keep,
    ) {
      for (final match in _matcher.findMatchingEntriesWithMetadata(
        entries: entries,
        context: context,
        characterId: card?.id ?? request.characterCardId,
        characterTags: tags,
        maxRecursionDepth: maxRecursionDepth,
        recall: recall,
      )) {
        if (!keep(match.entry)) continue;
        merged.putIfAbsent(matchKey(match.entry), () => match);
      }
    }

    collect(
      probeOnly,
      (entry) => entry.runtimePolicy.targeting.scanSources.isEmpty,
    );
    if (hasOptIn) {
      collect(
        full,
        (entry) => entry.runtimePolicy.targeting.scanSources.isNotEmpty,
      );
    }

    if (merged.isEmpty) return const <WorldInfoMatch>[];
    // Walk `flattened` rather than sorting `merged`: flatten order is already the
    // canonical source order, so this restores it without inventing a comparator.
    return <WorldInfoMatch>[
      for (final item in flattened)
        if (merged[matchKey(item.compiled)] != null)
          merged[matchKey(item.compiled)]!,
    ];
  }

  /// How deep keyword cascading may go for this request.
  ///
  /// The matcher cascades unconditionally: after each pass it appends the matched
  /// entries' *content* to the scan text and matches again, up to its own default
  /// depth of 3. Worldbook content is dense with cross-references, so on the real
  /// bundled worldbook fixtures that turned "你好" into an almost total pull-in — one entry
  /// mentions 弦化, which matches another, which mentions 巴布洛, and so on.
  ///
  /// SillyTavern gates exactly this behind a per-book `recursive_scanning` flag
  /// which is **off** by default, and the canonical drafts carry it. Depth 0 means
  /// "match the probe once and stop", which is what a non-recursive book asks for.
  ///
  /// With several books bound, the most permissive setting wins: a book that asked
  /// for recursion still gets it, and an entry that must never be reached by
  /// cascading has its own `preventRecursion` for that.
  int _recursionDepthFor(List<ResolvedWorldbook> books) {
    var depth = 0;
    for (final book in books) {
      if (!book.book.recursiveScanning) continue;
      final allowed = book.book.maxRecursionDepth;
      if (allowed > depth) depth = allowed;
    }
    return depth;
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
  void _logDecisions(List<WorldInfoMatch> matches) {
    final log = _log;
    if (log == null) return;
    for (final match in matches) {
      final reason = match.activationReason.name;
      final score = match.score;
      log(
        'starry-injection match id=${match.entry.id} reason=$reason'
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
  /// Order matters beyond aesthetics: the compiler uses source position as a
  /// tie-breaker, so a non-deterministic flatten (e.g. iterating a Map) would
  /// make injection order drift between runs on equal-priority entries.
  List<_FlatEntry> _flatten(List<ResolvedWorldbook> books) {
    final flattened = <_FlatEntry>[];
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
          _FlatEntry(
            bookId: book.id,
            uid: entry.entryUid,
            sourceOrder: index,
            compiled: WorldInfoEntry.fromCanonicalEntry(
              entry,
              sourceEntryId: promptDigest([book.id, entry.entryUid]),
              sourceWorldbookId: book.id,
            ),
          ),
        );
        index++;
      }
    }
    return flattened;
  }

  /// Uses the same planner, frozen candidates and admission as model hosts.
  /// This endpoint's allowance is a worldbook sublimit: ignoreBudget content
  /// remains subject to the caller's final model budget, outside this endpoint.
  _AdmissionOutcome _admit(
    List<WorldInfoMatch> matches,
    List<_FlatEntry> flattened,
    ResolveInjectionsRequest request,
  ) {
    final entries = <WorldInfoEntry>[];
    for (final match in matches) {
      final source = flattened.firstWhere(
        (item) =>
            item.compiled.id == match.entry.id &&
            item.bookId == match.entry.worldbookId,
      );
      source.matchedKey = match.matchedKey;
      entries.add(match.entry);
    }

    final available = request.budget?.availableTokens;
    final policy = WorldInfoBudgetPlan(
      enabled: available != null,
      percent: 1,
      capTokens: available,
    );
    final plan = const PromptExecutionPlanner().buildDomainPlan(
      DomainPromptPlanningInput(
        worldInfoEntries: entries,
        worldInfoPlanningMode: WorldInfoPlanningMode.flatInjections,
        worldInfoBudgetPlan: policy,
      ),
    );
    final snapshots = <PromptSourceSnapshot>[];
    for (final bookId in entries.map((e) => e.worldbookId).toSet()) {
      final contentHash = promptDigest([
        for (final e in entries.where((e) => e.worldbookId == bookId))
          [
            e.id,
            e.content,
            e.insertionOrder,
            e.ignoreBudget,
            e.runtimePolicy.budget.tier,
          ],
      ]);
      snapshots.add(
        PromptSourceSnapshot(
          key: bookId,
          locator: 'injection:$bookId',
          resourceId: bookId,
          revision: contentHash,
          contentHash: contentHash,
        ),
      );
    }
    final candidates = const DomainPromptCompiler().prepareCandidates(
      compilationId: promptDigest(snapshots.map((s) => s.toJson()).toList()),
      executionPlan: plan,
      sourceSnapshots: snapshots,
      unitSnapshotKeys: {
        for (final unit in plan.shellSequence)
          if (unit.sourceKind == ExecutionSourceKind.worldInfoEntry)
            unit.id: unit.sourceRef,
      },
      inputSnapshot: PromptInputSnapshot(
        canonicalInputDigest: promptDigest(request.probe),
        scanHistoryDigest: promptDigest(request.probe),
        variablesDigest: promptDigest({}),
        environmentDigest: promptDigest('literal-injection-v1'),
      ),
      speakerRef: const PromptSpeakerRef(kind: PromptSpeakerKind.assistant),
      transformer: PromptContentTransformer(
        macroService: MacroService(const MacroContext()),
        chatId: 'injection',
      ),
      currentInput: '',
      historyTransformDigest: promptDigest('literal-injection-v1'),
      contentPolicy: PromptContentPolicy.literalInjectionText,
    );
    final byId = {for (final unit in candidates.units) unit.unitId: unit};
    final hostBudget = PromptAdmissionBudget(
      candidateDigest: candidates.digest,
      budgetSnapshotDigest: promptDigest({
        'estimator': 'injection_utf16_div4_message4_v1',
        'available_tokens': available,
      }),
      layoutHistoryDigest: promptDigest([]),
      inputLimit: _unlimitedTokens,
      worldbookAvailableTokens: _unlimitedTokens,
      emissionCosts: {
        for (final emission in candidates.emissions)
          emission.emissionId:
              (byId[emission.unitId]!.expandedText.trim().length / 4).ceil() +
              4,
      },
      admittedNonWorldbookUnitIds: const [],
      fixedContextCost: 0,
      nonWorldbookPromptCost: 0,
      protectedHistoryCost: 0,
    );
    final result = _admission.admitCandidates(
      candidates,
      hostBudget,
      worldInfoPolicy: policy,
      mode: WorldInfoAdmissionMode.injectionAllowance,
    );
    return _AdmissionOutcome(units: result.selectedUnits);
  }

  /// Sentinel for "the host sent no budget": large enough to admit everything
  /// without special-casing the admission service.
  static const int _unlimitedTokens = 1 << 30;
}

class _AdmissionOutcome {
  const _AdmissionOutcome({required this.units});

  final List<CompiledPromptUnit> units;
}

class _FlatEntry {
  _FlatEntry({
    required this.bookId,
    required this.uid,
    required this.sourceOrder,
    required this.compiled,
  });

  final String bookId;
  final String uid;
  String get unitId => 'wi:$bookId:${compiled.id}';

  /// Position in the flattened book list, assigned once at flatten time.
  ///
  /// This is the compiler's last-resort tie-breaker, and it must reflect the
  /// *host's requested* book order — not the order the matcher happened to
  /// discover entries in. Deriving it later (e.g. from match position) would let
  /// which keyword the user typed reshuffle equal-priority entries.
  final int sourceOrder;
  final WorldInfoEntry compiled;
  String? matchedKey;
}
