// The read-only bindings view served on the loopback port.
//
// Read-only is a structural property here, not a policy note. There is exactly
// one writer of bindings -- the Flutter control plane, which owns the
// installation-global database -- and this endpoint deliberately offers no way
// to become a second one. The reason is concrete rather than theoretical: the
// DSH plugin already carries a `settings.bindings` side file that competes with
// its own session log, and that file's own documentation lists what went wrong
// (a fork does not follow, deleting leaves an orphan, and two writers disagree
// about which is current). Adding a write face here would recreate exactly that
// shape, one layer down, where the disagreement would show up as the wrong
// character card rather than as an error.
//
// So the source below can only be asked questions. It has no save, no upsert,
// no delete, and no mutable state of its own; a host that wants a binding
// changed has to go to the control plane that owns it.

import '../protocol/resolve_injections.dart';

/// One asset a profile binds, kept in the order the profile declares.
class BindingAsset {
  const BindingAsset({
    required this.locator,
    required this.role,
    this.resourceType,
    this.resourceId,
  });

  /// The full `ResourceLocator` wire value, e.g. `account#<hash>#character/<id>`.
  ///
  /// Stored and served whole rather than as a bare id. The same character id can
  /// exist in both the device library and an account library, so "use whichever
  /// library is open" is precisely the path that quietly serves the wrong card;
  /// keeping the library in the value is what lets a binding into a closed
  /// library be *reported* instead of silently redirected.
  final String locator;

  /// What the asset is bound as, e.g. `card` or `worldbook`.
  final String role;

  /// Decoded resource type, when the locator could be parsed.
  final String? resourceType;

  /// Decoded resource id, when the locator could be parsed.
  final String? resourceId;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'locator': locator,
    'role': role,
    if (resourceType != null) 'resourceType': resourceType,
    if (resourceId != null) 'resourceId': resourceId,
  };
}

/// One binding profile: a named set of assets that can be attached to paths.
class BindingProfile {
  const BindingProfile({
    required this.id,
    required this.name,
    required this.isDefault,
    this.assets = const <BindingAsset>[],
  });

  final String id;
  final String name;

  /// Whether this profile answers workspaces that match no explicit binding.
  final bool isDefault;

  final List<BindingAsset> assets;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'name': name,
    'isDefault': isDefault,
    'assets': assets.map((asset) => asset.toJson()).toList(growable: false),
  };
}

/// One workspace path bound to a profile.
class WorkspaceBinding {
  const WorkspaceBinding({
    required this.normalizedPath,
    required this.profileId,
    this.displayPath,
    this.workspaceId,
  });

  /// The normalization key, which is what matching compares against.
  final String normalizedPath;

  final String profileId;

  /// The path as the user typed or picked it, for display only.
  ///
  /// Served separately from the key because the key is case-folded on Windows
  /// and stripped of trailing separators; showing that back to the user would
  /// look like the app had mangled their path.
  final String? displayPath;

  /// The host's own workspace id, when it has one. Never the matching key.
  final String? workspaceId;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'normalizedPath': normalizedPath,
    'profileId': profileId,
    if (displayPath != null) 'displayPath': displayPath,
    if (workspaceId != null) 'workspaceId': workspaceId,
  };
}

/// The whole bindings view: profiles plus the paths attached to them.
class BindingsView {
  const BindingsView({
    this.profiles = const <BindingProfile>[],
    this.workspaces = const <WorkspaceBinding>[],
    this.openLibraries = const <String>[],
  });

  static const BindingsView empty = BindingsView();

  final List<BindingProfile> profiles;
  final List<WorkspaceBinding> workspaces;

  /// Wire values of the libraries currently open.
  ///
  /// Included so a diagnostics row can say *why* a binding cannot be served
  /// right now without the caller having to guess or probe. A binding whose
  /// locator names a library absent from this list is the `library_unavailable`
  /// case: correctly configured, temporarily unusable.
  final List<String> openLibraries;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'profiles': profiles
        .map((profile) => profile.toJson())
        .toList(growable: false),
    'workspaces': workspaces
        .map((workspace) => workspace.toJson())
        .toList(growable: false),
    'openLibraries': openLibraries,
  };
}

/// A read-only view of the bindings the control plane owns.
///
/// One method, and it only reads. This interface is the structural guarantee
/// behind the endpoint: there is no write face to call even by mistake, and a
/// future contributor who wants one has to add it here in the open rather than
/// slipping it in behind a handler.
abstract class BindingsReadSource {
  /// The current bindings, or [BindingsView.empty] when nothing is configured.
  ///
  /// Throws [InjectionLibraryUnavailableException] only if the source itself
  /// cannot be read; an individual binding into a closed library is reported as
  /// data, not as a failure of the whole view -- otherwise one stale row would
  /// hide every working binding from the gateway page.
  Future<BindingsView> read();
}

/// A source that reports nothing configured.
///
/// Used by hosts that resolve bindings themselves and only need the resolve
/// endpoint. Returns an empty view rather than throwing, because "no bindings"
/// is a legitimate state and the gateway page has to render it.
class EmptyBindingsReadSource implements BindingsReadSource {
  const EmptyBindingsReadSource();

  @override
  Future<BindingsView> read() async => BindingsView.empty;
}

/// One stored workspace row the service is silently skipping.
///
/// A row lands here when its `normalizedPath` will not reduce to a path key on
/// the effective platform. Such a row is NOT a failure that blocks resolution:
/// a clean binding for the request still wins, and a broken row that recovers
/// to the request path surfaces as 409 `binding_broken` instead (see
/// `resolveWorkspace`). What this type adds is visibility of the rows that do
/// NEITHER -- rows whose key is garbage and whose recovery signals do not point
/// at the request -- which were previously dropped without any trace, so a
/// corrupt key for an unrelated workspace looked identical to no row at all.
///
/// The wire form deliberately carries no path. Only a one-way [safeId] (so a
/// user can tell the same row apart across polls), a machine-readable [reason],
/// and the stored [profileId] when one exists. Never the normalized path, the
/// display path, or any row text.
class IgnoredBrokenBinding {
  const IgnoredBrokenBinding({
    required this.reason,
    required this.safeId,
    this.profileId,
  });

  /// Why the row could not be used.
  ///
  /// Currently `un-normalizable-path`: the stored key does not reduce to an
  /// absolute, platform-consistent path. Machine-readable so a host can branch
  /// on it; free-text reasons are added here rather than invented on the wire.
  final String reason;

  /// A short, one-way identifier derived from the row's stored fields.
  ///
  /// Never the path itself: it is a hash prefix, so it cannot be reversed into
  /// a filesystem location. Stable across polls, so a diagnostics row can say
  /// "the same broken binding as last time" without echoing where on disk the
  /// workspace lives.
  final String safeId;

  /// The profile the row pointed at, when it had one.
  ///
  /// Already a short identifier in the stored view; carried so a user can tell
  /// a broken row pointing at a deleted profile from one pointing at a live
  /// one. Never a path.
  final String? profileId;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'reason': reason,
    'safeId': safeId,
    if (profileId != null) 'profileId': profileId,
  };
}

/// A count-plus-entries summary of stored rows the service is silently skipping.
///
/// Served on `GET /v1/bindings` as an additive, optional field. Old clients
/// ignore unknown JSON keys, so adding it does not break an existing host: it
/// only gives a host that opts in a structured way to say "you have N bindings
/// we are ignoring because their stored path is unreadable on this platform".
class IgnoredBrokenBindingsSummary {
  const IgnoredBrokenBindingsSummary({
    this.entries = const <IgnoredBrokenBinding>[],
  });

  final List<IgnoredBrokenBinding> entries;

  /// How many broken rows are being ignored.
  int get count => entries.length;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'count': count,
    'entries': entries.map((entry) => entry.toJson()).toList(growable: false),
  };
}
