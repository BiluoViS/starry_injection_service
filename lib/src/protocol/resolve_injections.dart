// Wire protocol for `POST /v1/injections:resolve`.
//
// This is the only endpoint the service exposes. The host (a plugin, or the
// Flutter app itself) asks *what* should be injected for this turn; it never
// hands over the conversation and never asks the core to rewrite a request.
//
// Deliberately absent from the request: the message history. The host probes
// with just the new user text (`probe`) and tells us what it already injected
// (`alreadyInjected`), because durable hosts keep injected content in their own
// log — re-sending it every turn would make the core the source of truth for a
// transcript it must not own.

/// Per-request identity of one injected entry: `"<bookId>:<uid>"`.
///
/// The host stores this token alongside the content it wrote to its log, then
/// echoes the set back on the next turn so the same entry is not injected twice.
String injectionToken(String bookId, String uid) => '$bookId:$uid';

final _installedLocator = RegExp(
  r'^edition:[0-9a-f]{64}#(character|worldbook)/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// The host's token budget for this step, in the host's own yardstick.
///
/// The allowance is max(0, floor(contextWindow * injectRatio) - currentEstimate).
/// Entry costs use the endpoint's fixed UTF-16 div-4 plus 4 estimate; the optional
/// estimation fields are accepted but do not change that cost. The model host
/// remains responsible for its final context budget.
class ResolveInjectionsBudget {
  const ResolveInjectionsBudget({
    required this.contextWindow,
    required this.currentEstimate,
    this.injectRatio = 0.7,
    this.charsPerToken = 4,
    this.blockOverhead = 4,
    this.messageOverhead = 4,
  });

  factory ResolveInjectionsBudget.fromJson(Map<String, dynamic> json) {
    return ResolveInjectionsBudget(
      contextWindow: _requirePositiveInt(json, 'contextWindow'),
      currentEstimate: _requireNonNegativeInt(json, 'currentEstimate'),
      injectRatio: _optionalRatio(json, 'injectRatio') ?? 0.7,
      charsPerToken: _optionalPositiveInt(json, 'charsPerToken') ?? 4,
      blockOverhead: _optionalNonNegativeInt(json, 'blockOverhead') ?? 4,
      messageOverhead: _optionalNonNegativeInt(json, 'messageOverhead') ?? 4,
    );
  }

  final int contextWindow;
  final int currentEstimate;
  final double injectRatio;
  final int charsPerToken;
  final int blockOverhead;
  final int messageOverhead;

  /// Tokens still available for injected content, never negative.
  int get availableTokens {
    final cap = (contextWindow * injectRatio).floor();
    final remaining = cap - currentEstimate;
    return remaining < 0 ? 0 : remaining;
  }
}

/// Host override for lexical recall **thresholds**.
///
/// There is deliberately no `enabled` field. Recall is not a feature to switch on
/// — it is the fix for keyword matching being broken in Chinese, where an author's
/// key 「陆离的父亲」 never fires for 「你父亲怎么了」 because `contains` cannot
/// see the shared substring. A host asking to turn that off would be asking for
/// incorrect matching, and since the symptom is a *missing* injection, nobody
/// would ever notice it had been turned off.
///
/// What remains tunable is *how wide* recall reaches, which is a legitimate
/// per-deployment judgment: [minScore] filters near-zero noise and
/// [maxCandidates] caps how many recall-only entries one turn may add. Omitted
/// fields fall back to the book-level values.
class ResolveInjectionsRecall {
  const ResolveInjectionsRecall({this.minScore, this.maxCandidates});

  factory ResolveInjectionsRecall.fromJson(Map<String, dynamic> json) {
    final rawScore = json['minScore'];
    if (rawScore != null && rawScore is! num) {
      throw const InjectionProtocolException(
        'recall.minScore must be a number',
      );
    }
    if (rawScore is num && rawScore < 0) {
      throw const InjectionProtocolException('recall.minScore must be >= 0');
    }
    // A stale `enabled` is rejected rather than ignored. Silently accepting it
    // would let a host believe it had disabled recall while entries kept being
    // injected — the failure would look like the service ignoring the contract.
    if (json.containsKey('enabled')) {
      throw const InjectionProtocolException(
        'recall.enabled was removed: lexical recall always runs, since it fixes '
        'Chinese keyword matching rather than adding an optional feature. Use '
        'recall.minScore / recall.maxCandidates to tune reach.',
      );
    }
    return ResolveInjectionsRecall(
      minScore: (rawScore as num?)?.toDouble(),
      maxCandidates: _optionalNonNegativeInt(json, 'maxCandidates'),
    );
  }

  final double? minScore;
  final int? maxCandidates;
}

/// A resolve request, already validated into typed form.
///
/// Three mutually exclusive ways to select injection resources:
///
///  * **workspace form** (`workspacePath`, optionally `workspaceId`) -- the host
///    says only where it is, and the planner resolves the binding. This is the
///    form task 9.1 moves the DSH plugin to.
///  * **explicit form** (`characterCardId`, `worldbookIds`) -- the caller names
///    resources directly. Kept for the dev CLI and for tests, which need to
///    resolve a specific card without configuring a binding first.
///  * **locator form** (`assetLocators`) -- an explicit conversation selection
///    retains the exact library addresses, without changing workspace defaults.
///
/// Supplying both is rejected rather than resolved by precedence. A precedence
/// rule here would be a second binding authority, which is exactly the shape
/// that already went wrong on the host side: `settings.bindings` winning over
/// the session log means two writers disagree and the loser is silently
/// discarded. When the disagreement is over *which character card*, the symptom
/// is the model answering as the wrong character, not an error anyone sees.
class ResolveInjectionsRequest {
  const ResolveInjectionsRequest({
    required this.characterCardId,
    required this.worldbookIds,
    required this.probe,
    this.workspacePath,
    this.workspaceId,
    this.model,
    this.alreadyInjected = const <String>{},
    this.alreadyInjectedContent,
    this.budget,
    this.recall,
    this.assetLocators = const <String>[],
  });

  /// [installedEditionId] is supplied only by the private local worker after
  /// decoding its edition envelope. HTTP never opts into this address space.
  factory ResolveInjectionsRequest.fromJson(
    Map<String, dynamic> json, {
    String? installedEditionId,
  }) {
    final rawBudget = json['budget'];
    if (rawBudget != null && rawBudget is! Map) {
      throw const InjectionProtocolException('budget must be an object');
    }
    final rawRecall = json['recall'];
    if (rawRecall != null && rawRecall is! Map) {
      throw const InjectionProtocolException('recall must be an object');
    }
    final workspacePath = _optionalString(json, 'workspacePath');
    final hasWorkspace =
        workspacePath != null && workspacePath.trim().isNotEmpty;
    final cardId = _optionalString(json, 'characterCardId') ?? '';
    final bookIds = _stringList(json, 'worldbookIds');
    final locators = _stringList(json, 'assetLocators');
    if (locators.isNotEmpty &&
        (hasWorkspace || cardId.trim().isNotEmpty || bookIds.isNotEmpty)) {
      throw const InjectionProtocolException(
        'assetLocators cannot be combined with workspace or bare resource IDs',
      );
    }
    for (final locator in locators) {
      final valid = installedEditionId == null
          ? RegExp(
              r'^(local|account:[^#/:\s]+)#(character|worldbook)/[^#/\s]+$',
            ).hasMatch(locator)
          : locator.startsWith('edition:$installedEditionId#') &&
                _installedLocator.hasMatch(locator);
      if (!valid) {
        throw const InjectionProtocolException('invalid asset locator');
      }
    }
    if (locators.where((value) => value.contains('#character/')).length > 1) {
      throw const InjectionProtocolException('only one character is allowed');
    }

    // Rejected, not merged. See the class doc: a precedence rule would make
    // this a second binding authority.
    if (hasWorkspace && (cardId.trim().isNotEmpty || bookIds.isNotEmpty)) {
      throw const InjectionProtocolException(
        'workspacePath cannot be combined with characterCardId/worldbookIds: '
        'the planner resolves the binding for a workspace, so naming resources '
        'as well would leave two answers with no way to tell which was used',
      );
    }

    // A workspace id without a path is meaningless: the id is a hint used to
    // recognise the same workspace after a move, never the lookup key (paths
    // are the one anchor every host shares). Accepting it alone would resolve
    // nothing and look exactly like an unconfigured binding.
    final workspaceId = _optionalString(json, 'workspaceId');
    if (workspaceId != null && workspaceId.trim().isNotEmpty && !hasWorkspace) {
      throw const InjectionProtocolException(
        'workspaceId requires workspacePath: the path is the lookup key and the '
        'id only identifies the same workspace after a move',
      );
    }

    return ResolveInjectionsRequest(
      characterCardId: cardId,
      worldbookIds: bookIds,
      assetLocators: locators,
      probe: _optionalString(json, 'probe') ?? '',
      workspacePath: workspacePath,
      workspaceId: workspaceId,
      model: _optionalString(json, 'model'),
      alreadyInjected: _stringList(json, 'alreadyInjected').toSet(),
      alreadyInjectedContent: json.containsKey('alreadyInjectedContent')
          ? _stringList(json, 'alreadyInjectedContent').toSet()
          : null,
      budget: rawBudget == null
          ? null
          : ResolveInjectionsBudget.fromJson(
              Map<String, dynamic>.from(rawBudget as Map),
            ),
      recall: rawRecall == null
          ? null
          : ResolveInjectionsRecall.fromJson(
              Map<String, dynamic>.from(rawRecall as Map),
            ),
    );
  }

  /// Card to resolve, or empty when the session has no card bound.
  final String characterCardId;

  /// Worldbooks to consider, **in host-supplied order** -- that order is part of
  /// the contract because it decides the deterministic flatten order.
  final List<String> worldbookIds;

  /// Complete library addresses selected explicitly for one conversation.
  final List<String> assetLocators;

  /// The new user text for this step. Keyword scanning runs against this.
  final String probe;

  /// Absolute directory the host is working in, when it wants the planner to
  /// resolve the binding.
  ///
  /// Normalization and longest-segment matching happen in the planner, so hosts
  /// send the path as they know it and must not pre-normalize: a host folding
  /// case on POSIX, where case is significant, would lose real matches.
  final String? workspacePath;

  /// Host-native workspace identity, when the host has one (DSH does; a Codex
  /// hook only reports `cwd`). Diagnostics and recognising a moved workspace
  /// only -- never the lookup key.
  final String? workspaceId;

  /// Model name for this step, when the host knows it.
  ///
  /// This does not replace [budget]. A budget needs `currentEstimate`, which
  /// only the host can measure because it is counting its own live
  /// conversation. A model name at most supplies the context window, which is
  /// why a host with a real token meter should still send a budget: a Codex
  /// hook reports a model and no counter, DSH reports a counter.
  final String? model;

  /// `"<bookId>:<uid>"` tokens the host already injected in this session.
  final Set<String> alreadyInjected;

  /// Post-admission body exclusions for HTTP and snapshot resolves. When
  /// non-null this replaces [alreadyInjected]. Each string encodes a compact
  /// JSON array containing the response book identity, textual UID, and body
  /// digest. A null digest excludes only the named book and UID.
  final Set<String>? alreadyInjectedContent;

  final ResolveInjectionsBudget? budget;

  /// Host override for recall thresholds, or null to use each book's own values.
  final ResolveInjectionsRecall? recall;

  /// True when this request asks the planner to resolve a workspace binding.
  bool get isWorkspaceForm =>
      workspacePath != null && workspacePath!.trim().isNotEmpty;

  /// True when there is nothing bound at all, so no work is possible.
  ///
  /// Only meaningful for the explicit form. A workspace request has not been
  /// resolved at this point, so "no resources named" says nothing about whether
  /// anything is bound -- treating it as empty would skip resolution entirely.
  bool get isEmptyBinding =>
      !isWorkspaceForm &&
      characterCardId.trim().isEmpty &&
      worldbookIds.isEmpty &&
      assetLocators.isEmpty;
}

/// The rendered card to place in the host's system prompt.
class ResolvedCard {
  const ResolvedCard({required this.name, required this.systemText});

  final String name;
  final String systemText;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'systemText': systemText,
  };
}

/// One entry the host should inject, already ordered and budget-admitted.
///
/// There is intentionally no `trimmed` flag. Budget admission is all-or-nothing:
/// `WorldInfoBudgetAdmissionService` either retains an entry whole or drops it,
/// and never edits `contentTemplate`. A flag that is structurally always `false`
/// is worse than no flag — hosts would branch on it and trust a guarantee the
/// core does not make. If partial admission is ever introduced, it needs its own
/// explicit shape (original length, retained length) rather than a lone boolean.
class ResolvedEntry {
  const ResolvedEntry({
    required this.book,
    required this.uid,
    required this.content,
    required this.insertionOrder,
    this.key,
    this.contentDigest,
    this.placement,
  });

  /// Opaque host-facing book identity: a full locator for library sources,
  /// the requested ID for explicit/file sources, or `card:embedded`.
  final String book;

  /// Free-form entry identity, always a String — numeric-looking (`"5"`) or
  /// symbolic (`"intro-a"`). Combined with [book] it forms the host's dedupe
  /// token, so the host must compare it as text and never parse it as a number.
  final String uid;
  final String content;
  final String? contentDigest;
  final int insertionOrder;
  final WorldInfoPlacement? placement;

  /// The primary key that fired, or `null` for always-on (constant) entries.
  final String? key;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'book': book,
    'uid': uid,
    if (key != null) 'key': key,
    'content': content,
    if (contentDigest != null) 'contentDigest': contentDigest,
    'insertionOrder': insertionOrder,
    if (placement != null) 'placement': placement!.toJson(),
  };
}

/// Only emitted by the private snapshot worker. The HTTP response stays flat.
typedef WorldInfoPlacement = ({
  String position,
  String role,
  int? depth,
  String? outlet,
});

extension WorldInfoPlacementJson on WorldInfoPlacement {
  Map<String, dynamic> toJson() => {
    'position': position,
    'role': role,
    if (depth != null) 'depth': depth,
    if (outlet != null) 'outlet': outlet,
  };
}

/// Why a resolve produced what it produced.
///
/// Exists because an empty result has two very different causes that the wire
/// shape could not previously tell apart: nothing is bound to this workspace,
/// versus something is bound and no entry matched this turn. The first is a
/// configuration state worth surfacing in a diagnostics row; the second is
/// normal operation. Without this field a host reporting "no injection" cannot
/// say which, so a never-configured binding looks identical to a working one.
enum ResolveOutcome {
  /// Nothing was bound, so no lookup was attempted.
  noBinding,

  /// Assets were resolved. [ResolveInjectionsResult.entries] may still be empty
  /// when no entry matched the probe.
  resolved,
}

/// A successful resolve result.
class ResolveInjectionsResult {
  const ResolveInjectionsResult({
    this.card,
    this.entries = const [],
    this.outcome = ResolveOutcome.resolved,
    this.unplaced = const [],
  });

  /// The "nothing was bound" answer. Distinct from a resolved-but-empty result.
  static const ResolveInjectionsResult empty = ResolveInjectionsResult(
    outcome: ResolveOutcome.noBinding,
  );

  final ResolvedCard? card;
  final List<ResolvedEntry> entries;
  final List<({String book, String uid, WorldInfoPlacement placement})>
  unplaced;

  /// Whether anything was bound at all.
  final ResolveOutcome outcome;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'card': card?.toJson(),
    'entries': entries.map((entry) => entry.toJson()).toList(growable: false),
    'outcome': outcome.name,
    if (unplaced.isNotEmpty)
      'unplaced': [
        for (final entry in unplaced)
          {
            'book': entry.book,
            'uid': entry.uid,
            'placement': entry.placement.toJson(),
          },
      ],
  };
}

/// A malformed request body. Surfaces as HTTP 400.
class InjectionProtocolException implements Exception {
  const InjectionProtocolException(this.message);

  final String message;

  @override
  String toString() => 'InjectionProtocolException: $message';
}

/// Why a referenced asset could not be produced.
///
/// The distinction is not cosmetic. "The binding names an id that does not
/// exist" sends the user to the binding table; "the file the binding points at
/// is gone" sends them to the filesystem; "the file is there but unreadable"
/// sends them to the file contents. Collapsing all three into one message makes
/// two of the three answers a wild goose chase -- and the earlier behaviour did
/// exactly that, reporting a corrupt card as `unknown characterCard`, which
/// reads as "the card was deleted".
enum InjectionAssetFailure {
  /// No binding declares this id.
  unbound,

  /// A binding declares the id, but the file it points at is missing.
  missingFile,

  /// The file exists and cannot be decoded.
  undecodable,
}

/// A referenced asset could not be produced.
///
/// Never silently substituted with a default: a host asking for a card or book
/// that is gone has stale bindings, and quietly injecting something else would
/// put unrequested content in front of the model.
class InjectionAssetNotFoundException implements Exception {
  const InjectionAssetNotFoundException({
    required this.kind,
    required this.id,
    this.failure = InjectionAssetFailure.unbound,
    this.detail,
  });

  /// `'characterCard'` or `'worldbook'`.
  final String kind;
  final String id;

  /// Which of the three asset failures this is.
  final InjectionAssetFailure failure;

  /// Decoder or filesystem detail, when there is one worth reporting.
  final String? detail;

  String get message {
    final suffix = detail == null ? '' : ': $detail';
    switch (failure) {
      case InjectionAssetFailure.unbound:
        return 'unknown $kind: $id';
      case InjectionAssetFailure.missingFile:
        return 'the file bound to $kind $id is missing$suffix';
      case InjectionAssetFailure.undecodable:
        return 'the file bound to $kind $id could not be decoded$suffix';
    }
  }

  /// Machine-readable code the host branches on.
  String get errorCode {
    switch (failure) {
      case InjectionAssetFailure.unbound:
        return 'not_found';
      case InjectionAssetFailure.missingFile:
        return 'asset_file_missing';
      case InjectionAssetFailure.undecodable:
        return 'asset_undecodable';
    }
  }

  @override
  String toString() => 'InjectionAssetNotFoundException: $message';
}

/// The library a binding points at is not open, so the asset cannot be read.
///
/// Deliberately distinct from a missing asset, because the two mean opposite
/// things to the user: a binding into another account's library is correctly
/// configured and starts working again the moment that account signs in,
/// whereas a missing resource never will. Reported as HTTP 409 -- the request
/// is well-formed and the asset may well exist; the conflict is with the
/// current session.
///
/// The one behaviour this type exists to prevent is falling back to whichever
/// library *is* open. That would read one account's card under another's
/// session and inject it into the model, and it would look like success.
class InjectionLibraryUnavailableException implements Exception {
  const InjectionLibraryUnavailableException({
    required this.library,
    this.kind,
    this.id,
  });

  /// Wire form of the library the binding names, e.g. `account#<hash>`.
  final String library;

  /// `'characterCard'` or `'worldbook'`, when the caller knows which.
  final String? kind;

  /// The resource the binding names, when the caller knows it.
  final String? id;

  String get message {
    final subject = kind == null || id == null ? 'asset' : '$kind $id';
    return 'the library holding this $subject is not open: $library';
  }

  /// Machine-readable code the host branches on.
  String get errorCode => 'library_unavailable';

  @override
  String toString() => 'InjectionLibraryUnavailableException: $message';
}

/// A stored workspace binding matched the request, but the profile it points at
/// no longer exists.
///
/// Reported as HTTP 409, the same family as [InjectionLibraryUnavailableException]:
/// the request is well-formed -- the host sent a valid absolute path -- so this
/// is neither a bad request (400) nor a missing asset (404) nor a broken service
/// (500). The conflict is with stored state: a profile the binding referenced was
/// deleted.
///
/// The outcome this type exists to prevent is the silent fallback. A 200 empty
/// plan reads as "nothing is bound here", which hides a broken configuration; and
/// re-resolving against the default profile would inject the default card into a
/// workspace the user deliberately pointed elsewhere -- the wrong persona, looking
/// like success. The fail-safe answer is "do not inject anything here", surfaced
/// so the binding is repaired.
///
/// The [profileId] is a short identifier, never a filesystem path; the matched
/// absolute path is deliberately not carried here, because a diagnostics row must
/// not leak where on disk the workspace lives.
class InjectionBindingBrokenException implements Exception {
  const InjectionBindingBrokenException({this.profileId, this.detail});

  /// The dangling profile id, for a diagnostics row. Never a filesystem path.
  final String? profileId;

  /// Human-readable detail, never containing an absolute path or asset text.
  final String? detail;

  String get message =>
      detail ??
      'a stored workspace binding references a profile that no longer exists';

  /// Machine-readable code the host branches on.
  String get errorCode => 'binding_broken';

  @override
  String toString() => 'InjectionBindingBrokenException: $message';
}

List<String> _stringList(Map<String, dynamic> json, String field) {
  final raw = json[field];
  if (raw == null) return const <String>[];
  if (raw is! List) {
    throw InjectionProtocolException('$field must be an array');
  }
  final items = <String>[];
  for (final item in raw) {
    if (item is! String) {
      throw InjectionProtocolException('$field must contain only strings');
    }
    final trimmed = item.trim();
    if (trimmed.isEmpty) continue;
    if (!items.contains(trimmed)) items.add(trimmed);
  }
  return List<String>.unmodifiable(items);
}

String? _optionalString(Map<String, dynamic> json, String field) {
  final raw = json[field];
  if (raw == null) return null;
  if (raw is! String) {
    throw InjectionProtocolException('$field must be a string');
  }
  return raw;
}

int _requirePositiveInt(Map<String, dynamic> json, String field) {
  final value = _optionalPositiveInt(json, field);
  if (value == null) {
    throw InjectionProtocolException('budget.$field is required');
  }
  return value;
}

int _requireNonNegativeInt(Map<String, dynamic> json, String field) {
  final value = _optionalNonNegativeInt(json, field);
  if (value == null) {
    throw InjectionProtocolException('budget.$field is required');
  }
  return value;
}

int? _optionalPositiveInt(Map<String, dynamic> json, String field) {
  final value = _optionalNonNegativeInt(json, field);
  if (value == null) return null;
  if (value <= 0) {
    throw InjectionProtocolException('budget.$field must be > 0');
  }
  return value;
}

int? _optionalNonNegativeInt(Map<String, dynamic> json, String field) {
  final raw = json[field];
  if (raw == null) return null;
  if (raw is int) {
    if (raw < 0) {
      throw InjectionProtocolException('budget.$field must be >= 0');
    }
    return raw;
  }
  if (raw is num && raw == raw.roundToDouble()) {
    final rounded = raw.toInt();
    if (rounded < 0) {
      throw InjectionProtocolException('budget.$field must be >= 0');
    }
    return rounded;
  }
  throw InjectionProtocolException('budget.$field must be an integer');
}

double? _optionalRatio(Map<String, dynamic> json, String field) {
  final raw = json[field];
  if (raw == null) return null;
  if (raw is! num) {
    throw InjectionProtocolException('budget.$field must be a number');
  }
  final value = raw.toDouble();
  if (value <= 0 || value > 1) {
    throw InjectionProtocolException('budget.$field must be in (0, 1]');
  }
  return value;
}
