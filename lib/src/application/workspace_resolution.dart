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
//
// The tempting simplification is to treat all four as "nothing to inject" and
// return an empty plan. That is exactly the bug: an empty plan is also what a
// correctly working, deliberately empty binding looks like, so the user gets no
// signal at all and concludes the feature is broken.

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

  bool get isResolved => resolution == WorkspaceResolution.resolved;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'resolution': resolution.name,
    if (profileId != null) 'profileId': profileId,
    if (matchedPath != null) 'matchedPath': matchedPath,
    if (library != null) 'library': library,
    if (assetLocator != null) 'assetLocator': assetLocator,
    if (detail != null) 'detail': detail,
    'assets': assets
        .map(
          (asset) => <String, dynamic>{
            'locator': asset.locator,
            'role': asset.role,
            'library': asset.library,
          },
        )
        .toList(growable: false),
  };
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
  for (final workspace in view.workspaces) {
    final candidatePath = tryNormalizeWorkspacePath(
      workspace.normalizedPath,
      windows: windows,
    );
    // A stored row that will not normalize is skipped rather than fatal: one
    // corrupt row must not make every other binding unresolvable.
    if (candidatePath == null) continue;
    candidates.add(
      WorkspaceBindingCandidate<WorkspaceBinding>(
        path: candidatePath,
        value: workspace,
      ),
    );
  }

  final match = resolveWorkspaceBinding(path, candidates);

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
    // A workspace row pointing at a profile that no longer exists. Not
    // "nothing bound": the user configured something and it is now broken.
    return WorkspaceResolutionResult.noBinding(
      detail: 'binding references unknown profile: $profileId',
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
    case WorkspaceResolution.unusablePath:
      return InjectionProtocolException(
        result.detail ?? 'workspace path is not usable',
      );
  }
}
