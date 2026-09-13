// Task 9.1: the planner resolves the binding, the host only says where it is.
//
// The point of these tests is not that the rewrite produces some ids. It is that
// moving resolution into the planner did not create a SECOND set of behaviours:
// a workspace request must fail the same distinguishable ways an explicit one
// does, and must not acquire its own precedence rules.

import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:test/test.dart';

class _StubBindings implements BindingsReadSource {
  _StubBindings(this.view);

  final BindingsView view;
  int reads = 0;

  @override
  Future<BindingsView> read() async {
    reads += 1;
    return view;
  }
}

BindingProfile _profile(
  String id, {
  bool isDefault = false,
  List<BindingAsset> assets = const <BindingAsset>[],
}) => BindingProfile(id: id, name: id, isDefault: isDefault, assets: assets);

BindingsView _view({
  List<WorkspaceBinding> workspaces = const <WorkspaceBinding>[],
  List<BindingProfile> profiles = const <BindingProfile>[],
  List<String> openLibraries = const <String>['local'],
}) => BindingsView(
  profiles: profiles,
  workspaces: workspaces,
  openLibraries: openLibraries,
);

ResolveInjectionsRequest _workspaceRequest(
  String path, {
  String probe = 'hello',
  String? workspaceId,
  String? model,
}) => ResolveInjectionsRequest(
  characterCardId: '',
  worldbookIds: const <String>[],
  probe: probe,
  workspacePath: path,
  workspaceId: workspaceId,
  model: model,
);

void main() {
  group('9.1 the wire form', () {
    test('a workspace request needs no resource ids', () {
      final request = ResolveInjectionsRequest.fromJson(<String, dynamic>{
        'workspacePath': r'D:\Proj',
        'probe': 'hi',
        'model': 'gpt-5.6-terra',
      });

      expect(request.isWorkspaceForm, isTrue);
      expect(request.workspacePath, r'D:\Proj');
      expect(request.model, 'gpt-5.6-terra');
      // Critically NOT treated as an empty binding: nothing has been resolved
      // yet, so short-circuiting here would skip resolution entirely and look
      // exactly like "nothing configured".
      expect(request.isEmptyBinding, isFalse);
    });

    test('an explicit request still works unchanged', () {
      final request = ResolveInjectionsRequest.fromJson(<String, dynamic>{
        'characterCardId': 'c1',
        'worldbookIds': <String>['b1'],
        'probe': 'hi',
      });

      expect(request.isWorkspaceForm, isFalse);
      expect(request.characterCardId, 'c1');
      expect(request.isEmptyBinding, isFalse);
    });

    test('an empty explicit request is still an empty binding', () {
      final request = ResolveInjectionsRequest.fromJson(<String, dynamic>{
        'probe': 'hi',
      });
      expect(request.isEmptyBinding, isTrue);
    });

    test('mixing the two forms is rejected, not merged', () {
      // A precedence rule would make this a second binding authority, which is
      // the shape that already went wrong host-side. Two answers with no way to
      // tell which was used shows up as the wrong character, not as an error.
      expect(
        () => ResolveInjectionsRequest.fromJson(<String, dynamic>{
          'workspacePath': r'D:\Proj',
          'characterCardId': 'c1',
        }),
        throwsA(isA<InjectionProtocolException>()),
      );
      expect(
        () => ResolveInjectionsRequest.fromJson(<String, dynamic>{
          'workspacePath': r'D:\Proj',
          'worldbookIds': <String>['b1'],
        }),
        throwsA(isA<InjectionProtocolException>()),
      );
    });

    test('a workspace id without a path is rejected', () {
      // The id is never the lookup key. Accepting it alone would resolve
      // nothing and be indistinguishable from an unconfigured binding.
      expect(
        () => ResolveInjectionsRequest.fromJson(<String, dynamic>{
          'workspaceId': 'ws-1',
          'probe': 'hi',
        }),
        throwsA(isA<InjectionProtocolException>()),
      );
    });

    test('a blank workspace path is not the workspace form', () {
      final request = ResolveInjectionsRequest.fromJson(<String, dynamic>{
        'workspacePath': '   ',
        'characterCardId': 'c1',
      });
      // Whitespace must not count as "workspace form", or it would make the
      // combination above unreachable while still naming a card.
      expect(request.isWorkspaceForm, isFalse);
      expect(request.characterCardId, 'c1');
    });

    test('model is accepted alongside a budget, not instead of it', () {
      // currentEstimate can only come from the host: it is counting its own
      // live conversation. A model name at most supplies the context window.
      final request = ResolveInjectionsRequest.fromJson(<String, dynamic>{
        'workspacePath': r'D:\Proj',
        'model': 'gpt-5.6-terra',
        'budget': <String, dynamic>{
          'contextWindow': 100000,
          'currentEstimate': 1200,
        },
      });

      expect(request.model, 'gpt-5.6-terra');
      expect(request.budget, isNotNull);
      expect(request.budget!.currentEstimate, 1200);
    });
  });

  group('9.1 the rewrite', () {
    test('an explicit request is passed through untouched', () async {
      final bindings = _StubBindings(_view());
      final rewrite = await rewriteWorkspaceRequest(
        ResolveInjectionsRequest(
          characterCardId: 'c1',
          worldbookIds: const <String>['b1'],
          probe: 'hi',
        ),
        bindings,
      );

      expect(rewrite, isNull);
      // And storage was never consulted, so an explicit caller pays nothing for
      // a feature it does not use.
      expect(bindings.reads, 0);
    });

    test('a workspace request becomes explicit ids', () async {
      final bindings = _StubBindings(
        _view(
          workspaces: <WorkspaceBinding>[
            const WorkspaceBinding(normalizedPath: r'd:\proj', profileId: 'p'),
          ],
          profiles: <BindingProfile>[
            _profile(
              'p',
              assets: <BindingAsset>[
                const BindingAsset(
                  locator: 'local#character/card-1',
                  role: 'card',
                ),
                const BindingAsset(
                  locator: 'local#worldbook/book-1',
                  role: 'worldbook',
                ),
                const BindingAsset(
                  locator: 'local#worldbook/book-2',
                  role: 'worldbook',
                ),
              ],
            ),
          ],
        ),
      );

      final rewrite = await rewriteWorkspaceRequest(
        _workspaceRequest(r'D:\Proj\inner', model: 'deepseek-v3-current-step'),
        bindings,
        windows: true,
      );

      expect(rewrite, isNotNull);
      expect(rewrite!.request.characterCardId, 'card-1');
      expect(rewrite.request.worldbookIds, <String>['book-1', 'book-2']);
      // The probe, current-step model, and the host's own measurements survive
      // the workspace-to-explicit rewrite.
      expect(rewrite.request.probe, 'hello');
      expect(rewrite.request.model, 'deepseek-v3-current-step');
      // The rewritten request is a legal explicit request: carrying the
      // workspace fields too would produce one the wire form rejects.
      expect(rewrite.request.isWorkspaceForm, isFalse);
    });

    test('worldbook order follows stored order', () async {
      // Array order is the flatten order, which becomes each entry's
      // sourceOrder and acts as the tie-break in admission. Reading the assets
      // out of a map would make injection order unstable between runs.
      final books = <String>['b3', 'b1', 'b2'];
      final bindings = _StubBindings(
        _view(
          profiles: <BindingProfile>[
            _profile(
              'd',
              isDefault: true,
              assets: books
                  .map(
                    (id) => BindingAsset(
                      locator: 'local#worldbook/$id',
                      role: 'worldbook',
                    ),
                  )
                  .toList(),
            ),
          ],
        ),
      );

      final rewrite = await rewriteWorkspaceRequest(
        _workspaceRequest(r'D:\Anywhere'),
        bindings,
        windows: true,
      );

      expect(rewrite!.request.worldbookIds, books);
    });

    test('the first card wins and later ones do not replace it', () async {
      // Only one card can be rendered. Letting the last row win would make the
      // answer depend on stored row order.
      final bindings = _StubBindings(
        _view(
          profiles: <BindingProfile>[
            _profile(
              'd',
              isDefault: true,
              assets: <BindingAsset>[
                const BindingAsset(
                  locator: 'local#character/first',
                  role: 'card',
                ),
                const BindingAsset(
                  locator: 'local#character/second',
                  role: 'card',
                ),
              ],
            ),
          ],
        ),
      );

      final rewrite = await rewriteWorkspaceRequest(
        _workspaceRequest(r'D:\Anywhere'),
        bindings,
        windows: true,
      );

      expect(rewrite!.request.characterCardId, 'first');
    });

    test('nothing bound rewrites to an empty request, not an error', () async {
      final bindings = _StubBindings(_view());
      final rewrite = await rewriteWorkspaceRequest(
        _workspaceRequest(r'D:\Unbound'),
        bindings,
        windows: true,
      );

      expect(rewrite, isNotNull);
      expect(rewrite!.resolution.resolution, WorkspaceResolution.noBinding);
      expect(rewrite.request.characterCardId, isEmpty);
      expect(rewrite.request.worldbookIds, isEmpty);
      // Still the workspace form, so the response can report `noBinding`
      // instead of being byte-identical to a resolved-but-empty answer.
      expect(rewrite.request.isWorkspaceForm, isTrue);
    });
  });

  group('9.1 failures stay distinguishable across stages', () {
    Future<Object?> failureOf(
      BindingsView view, {
      WorkspaceAssetProbe? probe,
    }) async {
      try {
        await rewriteWorkspaceRequest(
          _workspaceRequest(r'D:\Proj'),
          _StubBindings(view),
          assetProbe: probe,
          windows: true,
        );
        return null;
      } on Object catch (error) {
        return error;
      }
    }

    BindingsView viewWith(String locator, {List<String>? open}) => _view(
      profiles: <BindingProfile>[
        _profile(
          'd',
          isDefault: true,
          assets: <BindingAsset>[BindingAsset(locator: locator, role: 'card')],
        ),
      ],
      openLibraries: open ?? const <String>['local'],
    );

    test('a closed library is a library problem', () async {
      final error = await failureOf(viewWith('account#abc#character/c1'));
      expect(error, isA<InjectionLibraryUnavailableException>());
      final e = error! as InjectionLibraryUnavailableException;
      expect(e.library, 'account#abc');
      // The id survives, so the diagnostic names which asset was unreachable.
      expect(e.id, 'c1');
      expect(e.kind, 'character');
    });

    test('a missing asset is a filesystem problem', () async {
      final error = await failureOf(
        viewWith('local#character/c1'),
        probe: (_) => WorkspaceAssetState.missing,
      );
      expect(error, isA<InjectionAssetNotFoundException>());
      expect(
        (error! as InjectionAssetNotFoundException).failure,
        InjectionAssetFailure.missingFile,
      );
    });

    test('an undecodable asset is a content problem', () async {
      final error = await failureOf(
        viewWith('local#character/c1'),
        probe: (_) => WorkspaceAssetState.undecodable,
      );
      expect(
        (error! as InjectionAssetNotFoundException).failure,
        InjectionAssetFailure.undecodable,
      );
    });

    test('an unusable path is a protocol problem', () async {
      // 400, not "nothing bound": the host sent something it should not have,
      // and answering with a legitimate state would hide the host bug.
      Object? thrown;
      try {
        await rewriteWorkspaceRequest(
          _workspaceRequest('relative/path'),
          _StubBindings(_view()),
          windows: true,
        );
      } on Object catch (error) {
        thrown = error;
      }
      expect(thrown, isA<InjectionProtocolException>());
    });

    test('the three asset failures are three different types/codes', () async {
      final closed = await failureOf(viewWith('account#abc#character/c1'));
      final missing = await failureOf(
        viewWith('local#character/c1'),
        probe: (_) => WorkspaceAssetState.missing,
      );
      final undecodable = await failureOf(
        viewWith('local#character/c1'),
        probe: (_) => WorkspaceAssetState.undecodable,
      );

      final codes = <String>{
        (closed! as InjectionLibraryUnavailableException).errorCode,
        (missing! as InjectionAssetNotFoundException).errorCode,
        (undecodable! as InjectionAssetNotFoundException).errorCode,
      };
      // Same guarantee as 8.3, now reached through binding resolution rather
      // than asset loading: whichever stage found the problem, the host still
      // learns which of the three it was.
      expect(codes, hasLength(3));
    });
  });
}
