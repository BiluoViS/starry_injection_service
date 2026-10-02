// Resolving a workspace path to the assets bound to it.
//
// This is the one place that answers "given this directory, what should be
// injected?". It sits above `workspace_path.dart` (which only knows how to
// compare paths) and below the HTTP carrier (which only knows how to turn an
// answer into a status code), because the interesting part is neither: it is
// that the *four* ways this can fail have to stay apart from each other and
// from success.
//
// Why that matters more than it looks: every one of the four, if collapsed into
// another, produces a plausible-looking outcome that sends the user to the
// wrong place.
//
//   no binding          nothing is configured for this directory
//   library unavailable configured, but into a library that is not open
//   missing asset       configured, but the resource is gone
//   undecodable asset   the resource is there and cannot be read
//   binding broken      a stored row matched, but the profile it names is gone
//
// The tempting simplification is to treat all of these as "nothing to inject"
// and return an empty plan. That is exactly the bug: an empty plan is also what
// a correctly working, deliberately empty binding looks like, so the user gets no
// signal at all and concludes the feature is broken. A broken row in particular
// used to collapse into `noBinding`, and the detail was never carried onto the
// wire -- so a deleted profile looked identical to an unconfigured workspace.

import '../protocol/resolve_injections.dart';
import '../server/bindings_read_source.dart';
import 'workspace_path.dart';

/// How a workspace resolved.
enum WorkspaceResolution {
  /// A profile matched and every asset it names is usable.
  resolved,

  /// The path is valid but no profile, not even a default, applies.
  noBinding,

  /// A profile matched, but at least one asset lives in a library that is not
  /// currently open.
  ///
  /// Distinct from [missingAsset] because it is temporary: the binding is
  /// correct and starts working when that account signs in. Reporting it as
  /// missing would tell the user to recreate a binding that is already right.
  libraryUnavailable,

  /// A profile matched and a named asset does not exist.
  missingAsset,

  /// A named asset exists and could not be decoded.
  undecodableAsset,

  /// The path itself could not be normalized (relative, or climbing past root).
  ///
  /// Kept separate from [noBinding] because the caller sent something
  /// unusable; answering "nothing bound" would hide a host bug behind a
  /// legitimate-looking state.
  unusablePath,

  /// A stored workspace row matched this path, but the profile it points at no
  /// longer exists.
  ///
  /// Deliberately not [noBinding]: the user *did* configure this directory, and
  /// the configuration is now broken. Two things must not happen, both of which
  /// would look like success:
  ///
  ///   * reporting it as `noBinding` -- that reads as "you never set this up",
  ///     and the existing detail string was never carried onto the wire, so the
  ///     broken row was indistinguishable from an unconfigured one;
  ///   * falling through to the default profile -- injecting the default card
  ///     into a workspace the user deliberately bound elsewhere is exactly the
  ///     "wrong character card" failure the whole binding layer exists to stop.
  ///
  /// The fail-safe answer is "do not inject anything here", reported loudly
  /// enough that the user repairs the binding rather than silently getting the
  /// wrong persona.
  bindingBroken,
}

/// One asset a resolution names, with the library it lives in.
class ResolvedBindingAsset {
  const ResolvedBindingAsset({
    required this.locator,
    required this.role,
    required this.library,
    this.resourceType,
    this.resourceId,
  });

  final String locator;
  final String role;

  /// Wire value of the library holding the asset.
  final String library;

  final String? resourceType;
  final String? resourceId;
}

/// The answer for one workspace path.
///
/// Carries a single [WorkspaceResolution] plus whatever detail that outcome
/// needs, so a caller branches once instead of inferring the situation from a
/// combination of nulls and empty lists.
class WorkspaceResolutionResult {
  const WorkspaceResolutionResult({
    required this.resolution,
    this.profileId,
    this.matchedPath,
    this.assets = const <ResolvedBindingAsset>[],
    this.library,
    this.assetLocator,
    this.detail,
  });

  const WorkspaceResolutionResult.noBinding({this.detail})
    : resolution = WorkspaceResolution.noBinding,
      profileId = null,
      matchedPath = null,
      assets = const <ResolvedBindingAsset>[],
      library = null,
      assetLocator = null;

  const WorkspaceResolutionResult.unusablePath({required String reason})
    : resolution = WorkspaceResolution.unusablePath,
      profileId = null,
      matchedPath = null,
      assets = const <ResolvedBindingAsset>[],
      library = null,
      assetLocator = null,
      detail = reason;

  final WorkspaceResolution resolution;

  /// The profile that matched, when one did.
  final String? profileId;

  /// The normalization key of the binding that matched.
  ///
  /// Returned so a diagnostics row can show *which* binding answered, which is
  /// the only way a user can tell a nested binding won over an enclosing one.
  final String? matchedPath;

  final List<ResolvedBindingAsset> assets;

  /// The library involved, for [WorkspaceResolution.libraryUnavailable].
  final String? library;

  /// The asset involved, for the two asset failures.
  final String? assetLocator;

  /// Human-readable detail, never containing asset contents.
  final String? detail;
}

/// Extracts the library portion of a locator wire value.
///
/// A locator is `<library>#<type>/<id>`, and the library itself may contain a
/// `#` (`account#<hash>`), so the split has to come from the right of the type
/// separator rather than the first `#`.
String? libraryOfLocator(String locator) {
  final slash = locator.lastIndexOf('/');
  if (slash <= 0) return null;
  final head = locator.substring(0, slash);
  final hash = head.lastIndexOf('#');
  if (hash <= 0) return null;
  return head.substring(0, hash);
}

/// Resolves [rawPath] against [view].
///
/// Pure: takes the bindings view and the set of open libraries as data, so the
/// decision can be tested without a database, a socket or a filesystem. The
/// asset existence check is delegated to [assetProbe] for the same reason --
/// the caller decides what "exists" means, and this function only decides which
/// of the six outcomes that produces.
WorkspaceResolutionResult resolveWorkspace(
  String rawPath,
  BindingsView view, {
  WorkspaceAssetProbe? assetProbe,
  bool? windows,
}) {
  final NormalizedWorkspacePath path;
  try {
    path = normalizeWorkspacePath(rawPath, windows: windows);
  } on WorkspacePathNotNormalizable catch (error) {
    return WorkspaceResolutionResult.unusablePath(reason: error.reason);
  }

  final candidates = <WorkspaceBindingCandidate<WorkspaceBinding>>[];
  // A stored row that will not normalize under the effective platform is not
  // always "unrelated garbage": it may be the SPECIFIC binding for this very
  // workspace, written in the other OS's path syntax, or keyed by a corrupted
  // value while its user-typed display path survives. Silently dropping it lets
  // a parent binding or the default profile win -- which injects the wrong
  // character into a directory the user bound specifically.
  //
  // Track the deepest such row we can recover, and compare it against the best
  // *clean* match below. This is deliberately best-effort and path-free: we
  // only use it to decide "fail safe", never to re-key resolution.
  NormalizedWorkspacePath? suspectedBrokenPath;
  WorkspaceBinding? suspectedBrokenRow;

  for (final workspace in view.workspaces) {
    final candidatePath = tryNormalizeWorkspacePath(
      workspace.normalizedPath,
      windows: windows,
    );
    if (candidatePath != null) {
      candidates.add(
        WorkspaceBindingCandidate<WorkspaceBinding>(
          path: candidatePath,
          value: workspace,
        ),
      );
      continue;
    }
    // The stored key will not normalize. Try to recover which workspace the row
    // was meant for: the opposite platform flavor, then the row's display path.
    final recovered = recoverSuspectedBindingPath(
      workspace,
      path,
      windows: windows,
    );
    if (recovered != null &&
        (suspectedBrokenPath == null ||
            recovered.segments.length > suspectedBrokenPath.segments.length)) {
      suspectedBrokenPath = recovered;
      suspectedBrokenRow = workspace;
    }
  }

  final match = resolveWorkspaceBinding(path, candidates);

  // Fail-safe gate: a broken row that plausibly targets this request is at least
  // as specific as the best clean match. Letting a shorter parent binding -- or
  // the default profile, reached below when there is no clean match -- win would
  // be the silent mis-injection this exists to prevent. Report it as broken
  // instead of injecting anything. The recovered absolute path is deliberately
  // NOT carried: a diagnostics line must not leak where on disk the workspace is.
  final cleanSegments = match?.path.segments.length ?? -1;
  if (suspectedBrokenPath != null &&
      suspectedBrokenPath.segments.length > cleanSegments) {
    return WorkspaceResolutionResult(
      resolution: WorkspaceResolution.bindingBroken,
      profileId: suspectedBrokenRow?.profileId,
      matchedPath: null,
      detail: 'a stored binding path for this workspace could not be read',
    );
  }

  String? profileId = match?.value.profileId;
  String? matchedPath = match?.path.key;
  if (profileId == null) {
    // Fall back to the default profile, which is what makes a single binding
    // useful without the user enumerating every directory.
    final fallback = view.profiles.where((profile) => profile.isDefault);
    if (fallback.isEmpty) {
      return const WorkspaceResolutionResult.noBinding();
    }
    profileId = fallback.first.id;
    matchedPath = null;
  }

  final profiles = view.profiles.where((profile) => profile.id == profileId);
  if (profiles.isEmpty) {
    // A workspace row pointing at a profile that no longer exists. This is a
    // broken stored binding, not "nothing bound": the user configured this
    // directory and the row is now dangling. Report it as [bindingBroken] so it
    // surfaces as a distinct, fixable configuration error rather than a 200 that
    // looks like an unconfigured workspace.
    //
    // Control: this return happens BEFORE any default-profile fallback could run
    // (that fallback only ran when `profileId` was null), and it does not pick
    // another stored row. Injecting the default card here would be a silent
    // mis-injection. The matched path is deliberately NOT formatted into the
    // detail -- it is an absolute filesystem path, and diagnostics must not carry
    // those.
    return WorkspaceResolutionResult(
      resolution: WorkspaceResolution.bindingBroken,
      profileId: profileId,
      matchedPath: matchedPath,
      detail:
          'stored binding references a profile that no longer exists: '
          '$profileId',
    );
  }
  final profile = profiles.first;

  if (profile.assets.isEmpty) {
    return WorkspaceResolutionResult(
      resolution: WorkspaceResolution.resolved,
      profileId: profile.id,
      matchedPath: matchedPath,
    );
  }

  final resolved = <ResolvedBindingAsset>[];
  for (final asset in profile.assets) {
    final library = libraryOfLocator(asset.locator);
    if (library == null) {
      return WorkspaceResolutionResult(
        resolution: WorkspaceResolution.undecodableAsset,
        profileId: profile.id,
        matchedPath: matchedPath,
        assetLocator: asset.locator,
        detail: 'locator is not parseable',
      );
    }

    if (!view.openLibraries.contains(library)) {
      return WorkspaceResolutionResult(
        resolution: WorkspaceResolution.libraryUnavailable,
        profileId: profile.id,
        matchedPath: matchedPath,
        library: library,
        assetLocator: asset.locator,
      );
    }

    if (assetProbe != null) {
      final state = assetProbe(asset.locator);
      switch (state) {
        case WorkspaceAssetState.missing:
          return WorkspaceResolutionResult(
            resolution: WorkspaceResolution.missingAsset,
            profileId: profile.id,
            matchedPath: matchedPath,
            library: library,
            assetLocator: asset.locator,
          );
        case WorkspaceAssetState.undecodable:
          return WorkspaceResolutionResult(
            resolution: WorkspaceResolution.undecodableAsset,
            profileId: profile.id,
            matchedPath: matchedPath,
            library: library,
            assetLocator: asset.locator,
          );
        case WorkspaceAssetState.usable:
          break;
      }
    }

    resolved.add(
      ResolvedBindingAsset(
        locator: asset.locator,
        role: asset.role,
        library: library,
        resourceType: asset.resourceType,
        resourceId: asset.resourceId,
      ),
    );
  }

  return WorkspaceResolutionResult(
    resolution: WorkspaceResolution.resolved,
    profileId: profile.id,
    matchedPath: matchedPath,
    assets: resolved,
  );
}

/// Best-effort recovery of which workspace an un-normalizable [row] was meant
/// for, so a corrupt key is not silently dropped.
///
/// Tries two independent signals, and only when one turns out to be an ancestor
/// of (or equal to) the request:
///
///   * the stored key read in the opposite platform flavor -- a control plane may
///     have written a Windows path that the auto-detect/reject logic refuses;
///   * the row's [WorkspaceBinding.displayPath], the user-typed form, which can
///     survive even when the stored key is corrupted.
///
/// Returns the recovered normalized path when the row plausibly targets
/// [request], else null. It is used ONLY to decide "fail safe" -- never to
/// re-key a match -- so the recovered absolute path is not propagated anywhere
/// on the wire.
NormalizedWorkspacePath? recoverSuspectedBindingPath(
  WorkspaceBinding row,
  NormalizedWorkspacePath request, {
  bool? windows,
}) {
  final flavors = windows == null
      ? const <bool>[true, false]
      : <bool>[!windows];
  for (final flavor in flavors) {
    final alt = tryNormalizeWorkspacePath(row.normalizedPath, windows: flavor);
    if (alt != null && workspacePathContains(alt, request)) return alt;
  }
  final display = row.displayPath;
  if (display != null && display.isNotEmpty) {
    final recovered = tryNormalizeWorkspacePath(display, windows: windows);
    if (recovered != null && workspacePathContains(recovered, request)) {
      return recovered;
    }
  }
  return null;
}

/// Inspects [view] for stored workspace rows that will not reduce to a path key
/// on the effective platform, and returns a redacted summary of them.
///
/// A row lands in the summary when `tryNormalizeWorkspacePath` fails on its
/// `normalizedPath` -- i.e. the key is garbage, not merely written for the
/// other OS (a Windows key on Linux auto-detects as Windows and normalizes, so
/// it stays a clean candidate that simply never matches a POSIX request).
///
/// These rows are NOT promoted to errors: resolution still skips them, a clean
/// match still wins, and a broken row that recovers to the request path still
/// surfaces as 409 `binding_broken`. What this adds is observability of the
/// rows that fall through every gate -- previously they were dropped without a
/// trace, so the user had no signal that their binding store held unreadable
/// rows at all.
///
/// The output never carries a path, the display path, or any stored row text.
/// Each entry is a one-way [IgnoredBrokenBinding.safeId] plus a reason and the
/// stored profile id (already a short identifier).
IgnoredBrokenBindingsSummary summarizeIgnoredBrokenBindings(
  BindingsView view, {
  bool? windows,
}) {
  final entries = <IgnoredBrokenBinding>[];
  for (final row in view.workspaces) {
    if (tryNormalizeWorkspacePath(row.normalizedPath, windows: windows) !=
        null) {
      continue;
    }
    entries.add(
      IgnoredBrokenBinding(
        reason: 'un-normalizable-path',
        safeId: _safeBindingId(row),
        profileId: row.profileId,
      ),
    );
  }
  return IgnoredBrokenBindingsSummary(entries: entries);
}

/// One-way, short identifier for a stored [row].
///
/// FNV-1a 64-bit over the row's identifying fields, rendered as lowercase hex
/// and truncated to 12 characters. Deliberately not the path: a diagnostics
/// row must not echo where on disk the workspace lives, and a hash prefix is
/// stable across polls without being reversible. Two different rows that hash
/// to the same prefix is tolerable here -- the field is for "which row is this"
/// in a diagnostics list, not for de-duplication or security.
String _safeBindingId(WorkspaceBinding row) {
  final input = '${row.normalizedPath}\u0000${row.profileId}';
  var hash = BigInt.parse('cbf29ce484222325', radix: 16);
  final prime = BigInt.parse('100000001b3', radix: 16);
  final mask = BigInt.parse('ffffffffffffffff', radix: 16);
  for (final unit in input.codeUnits) {
    hash = (hash ^ BigInt.from(unit)) & mask;
    hash = (hash * prime) & mask;
  }
  return hash.toRadixString(16).padLeft(16, '0').substring(0, 12);
}

/// Whether one bound asset can be used.
enum WorkspaceAssetState { usable, missing, undecodable }

/// Reports the state of one asset by locator.
typedef WorkspaceAssetProbe = WorkspaceAssetState Function(String locator);

/// Maps a resolution onto the exception the resolve endpoint reports.
///
/// Lives here rather than in the carrier so the mapping is stated once. Returns
/// null for outcomes that are not failures.
Object? resolutionFailure(WorkspaceResolutionResult result) {
  switch (result.resolution) {
    case WorkspaceResolution.resolved:
    case WorkspaceResolution.noBinding:
      return null;
    case WorkspaceResolution.libraryUnavailable:
      return InjectionLibraryUnavailableException(
        library: result.library ?? 'unknown',
        id: result.assetLocator,
      );
    case WorkspaceResolution.missingAsset:
      return InjectionAssetNotFoundException(
        kind: 'asset',
        id: result.assetLocator ?? 'unknown',
        failure: InjectionAssetFailure.missingFile,
      );
    case WorkspaceResolution.undecodableAsset:
      return InjectionAssetNotFoundException(
        kind: 'asset',
        id: result.assetLocator ?? 'unknown',
        failure: InjectionAssetFailure.undecodable,
        detail: result.detail,
      );
    case WorkspaceResolution.bindingBroken:
      return InjectionBindingBrokenException(
        profileId: result.profileId,
        detail: result.detail,
      );
    case WorkspaceResolution.unusablePath:
      return InjectionProtocolException(
        result.detail ?? 'workspace path is not usable',
      );
  }
}
