// Task 9.1: turning a workspace request into an explicit one.
//
// The planner owns binding resolution. A host says only where it is, and this
// file is where "where I am" becomes "this card and these books" -- so the
// downstream resolver keeps taking exactly one shape of request and never has to
// know a workspace exists.
//
// Why this is a separate step rather than logic inside the resolver: the
// resolver is pure business logic with no storage and no HTTP, and binding
// resolution needs the bindings view. Putting it there would drag storage into
// the one class that is deliberately free of it.

import 'bindings_read_source.dart';
import '../application/workspace_resolution.dart';
import '../protocol/resolve_injections.dart';

/// The id inside a locator, or null when the locator is not parseable.
///
/// A locator is `<library>#<type>/<id>`, and the library itself may contain '#'
/// (`account#<hash>`), so the id is taken from the right of the LAST '/' rather
/// than by splitting on '#' -- the same trap `libraryOfLocator` avoids.
String? resourceIdOfLocator(String locator) {
  final slash = locator.lastIndexOf('/');
  if (slash <= 0 || slash == locator.length - 1) return null;
  final id = locator.substring(slash + 1);
  return id.isEmpty ? null : id;
}

/// The type inside a locator (`character`, `worldbook`, ...), or null.
String? resourceTypeOfLocator(String locator) {
  final slash = locator.lastIndexOf('/');
  if (slash <= 0) return null;
  final head = locator.substring(0, slash);
  final hash = head.lastIndexOf('#');
  if (hash < 0 || hash == head.length - 1) return null;
  return head.substring(hash + 1);
}

/// Roles that name a character card. Anything else is treated as a worldbook,
/// because a binding row whose role we do not recognise is still a row the user
/// created, and dropping it silently would look like the binding never existed.
const Set<String> _cardRoles = <String>{'card', 'character', 'characterCard'};

/// A request rewritten from workspace form into explicit form.
class WorkspaceRequestRewrite {
  const WorkspaceRequestRewrite({
    required this.request,
    required this.resolution,
  });

  /// True when resolution found nothing bound for this workspace.
  ///
  /// The caller must answer directly instead of running the resolver. The
  /// resolver decides emptiness from `isEmptyBinding`, which is false for a
  /// workspace request by design -- nothing has been resolved at that point, so
  /// treating it as empty would skip resolution. Handing it a no-binding
  /// request anyway makes it fall through to its normal path and answer
  /// `resolved`, which silently un-does the very distinction 8.3 added.
  bool get isNoBinding =>
      resolution.resolution == WorkspaceResolution.noBinding;

  /// The explicit-form request to hand the resolver.
  final ResolveInjectionsRequest request;

  /// What resolution produced it, for diagnostics and for the response.
  final WorkspaceResolutionResult resolution;
}

/// Resolves the binding for [request] and returns it in explicit form.
///
/// Throws the protocol exceptions the HTTP layer already maps, so a failure that
/// happens during binding resolution is reported the same way as the equivalent
/// failure during asset loading. That matters: the four asset outcomes were made
/// distinguishable in 8.3, and a workspace request must not collapse them back
/// into one by having its own error path.
///
/// Returns null when [request] is already in explicit form, so the caller can
/// pass it through untouched.
Future<WorkspaceRequestRewrite?> rewriteWorkspaceRequest(
  ResolveInjectionsRequest request,
  BindingsReadSource bindings, {
  WorkspaceAssetProbe? assetProbe,
  bool? windows,
}) async {
  if (!request.isWorkspaceForm) return null;

  final view = await bindings.read();
  final result = resolveWorkspace(
    request.workspacePath!,
    view,
    assetProbe: assetProbe,
    windows: windows,
  );

  switch (result.resolution) {
    case WorkspaceResolution.unusablePath:
      // 400, because the host sent something it should not have. Answering
      // "nothing bound" would hide a host bug behind a legitimate state.
      throw InjectionProtocolException(
        'workspacePath is not usable: ${result.detail ?? 'not normalizable'}',
      );

    case WorkspaceResolution.libraryUnavailable:
      throw InjectionLibraryUnavailableException(
        library: result.library ?? 'unknown',
        kind: result.assetLocator == null
            ? null
            : resourceTypeOfLocator(result.assetLocator!),
        id: result.assetLocator == null
            ? null
            : resourceIdOfLocator(result.assetLocator!),
      );

    case WorkspaceResolution.missingAsset:
      throw InjectionAssetNotFoundException(
        kind: _kindOf(result.assetLocator),
        id: _idOf(result.assetLocator),
        failure: InjectionAssetFailure.missingFile,
        detail: result.detail,
      );

    case WorkspaceResolution.undecodableAsset:
      throw InjectionAssetNotFoundException(
        kind: _kindOf(result.assetLocator),
        id: _idOf(result.assetLocator),
        failure: InjectionAssetFailure.undecodable,
        detail: result.detail ?? 'binding asset could not be decoded',
      );

    case WorkspaceResolution.bindingBroken:
      // Not an empty request and not the default profile: the row matched this
      // workspace but points at a profile that is gone. Throwing keeps it out of
      // the noBinding path (which would answer 200 and look unconfigured) and
      // never lets resolution fall through to the default card.
      throw InjectionBindingBrokenException(
        profileId: result.profileId,
        detail: result.detail,
      );

    case WorkspaceResolution.noBinding:
      // Not an error. The response carries `outcome: noBinding`, which is what
      // distinguishes "never configured" from "configured and matched nothing
      // this turn" -- the two were byte-identical before 8.3.
      return WorkspaceRequestRewrite(
        request: ResolveInjectionsRequest(
          characterCardId: '',
          worldbookIds: const <String>[],
          probe: request.probe,
          workspacePath: request.workspacePath,
          workspaceId: request.workspaceId,
          model: request.model,
          alreadyInjected: request.alreadyInjected,
          alreadyInjectedContent: request.alreadyInjectedContent,
          budget: request.budget,
          recall: request.recall,
        ),
        resolution: result,
      );

    case WorkspaceResolution.resolved:
      String cardId = '';
      final books = <String>[];
      for (final asset in result.assets) {
        final id = asset.resourceId ?? resourceIdOfLocator(asset.locator);
        if (id == null) continue;
        if (_cardRoles.contains(asset.role)) {
          // First card wins and the rest are ignored rather than replacing it:
          // only one card can be rendered, and letting the last row win would
          // make the answer depend on stored row order.
          if (cardId.isEmpty) cardId = id;
          continue;
        }
        books.add(id);
      }
      return WorkspaceRequestRewrite(
        request: ResolveInjectionsRequest(
          characterCardId: cardId,
          worldbookIds: books,
          probe: request.probe,
          // The workspace fields are dropped: the request is explicit now, and
          // the protocol rejects carrying both. Keeping them would make the
          // rewritten request one the wire form forbids. The current-step model
          // remains request identity and must survive this binding rewrite.
          model: request.model,
          alreadyInjected: request.alreadyInjected,
          alreadyInjectedContent: request.alreadyInjectedContent,
          budget: request.budget,
          recall: request.recall,
        ),
        resolution: result,
      );
  }
}

String _kindOf(String? locator) =>
    locator == null ? 'asset' : (resourceTypeOfLocator(locator) ?? 'asset');

String _idOf(String? locator) =>
    locator == null ? 'unknown' : (resourceIdOfLocator(locator) ?? locator);
