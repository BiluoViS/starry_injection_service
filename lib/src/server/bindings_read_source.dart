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
