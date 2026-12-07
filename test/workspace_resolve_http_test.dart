// Task 9.1, HTTP layer: the status code a host actually receives.
//
// The rewrite tests check the exception types. These check that the exceptions
// survive the trip through handleResolve, because that is the layer the host
// sees -- and the whole point of 8.3 was that a host can tell the four
// situations apart. Resolution moving into the planner must not undo that.

import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:starry_prompt_compiler/starry_prompt_compiler.dart';
import 'package:test/test.dart';

import 'support/fake_asset_source.dart';
import 'support/test_entries.dart';

class _StubBindings implements BindingsReadSource {
  const _StubBindings(this.view);
  final BindingsView view;

  @override
  Future<BindingsView> read() async => view;
}

BindingsView _viewWith(
  String locator, {
  List<String> open = const <String>['local'],
  String role = 'card',
}) => BindingsView(
  profiles: <BindingProfile>[
    BindingProfile(
      id: 'd',
      name: 'default',
      isDefault: true,
      assets: <BindingAsset>[BindingAsset(locator: locator, role: role)],
    ),
  ],
  workspaces: const <WorkspaceBinding>[],
  openLibraries: open,
);

Future<InjectionHttpResponse> _resolve(
  Map<String, dynamic> body, {
  BindingsView? view,
  WorkspaceAssetProbe? probe,
}) => handleResolve(
  body,
  InjectionResolver(
    assetSource: FakeAssetSource(
      cards: <String, Character>{
        'c1': testCard(now: DateTime.utc(2026), id: 'c1'),
      },
    ),
  ),
  bindings: _StubBindings(view ?? _viewWith('local#character/c1')),
  assetProbe: probe,
);

void main() {
  test('a workspace request resolves without naming any resource', () async {
    final response = await _resolve(<String, dynamic>{
      'workspacePath': r'D:\Proj',
      'probe': 'hi',
      'model': 'gpt-5.6-terra',
    });

    expect(response.statusCode, 200);
    expect(response.body['outcome'], 'resolved');
  });

  test('workspace binding preserves the body exclusion mode', () async {
    final resolver = InjectionResolver(
      assetSource: FakeAssetSource(
        cards: {'c1': testCard(now: testEpoch, id: 'c1')},
        embeddedBooks: {
          'c1': testBook(
            id: 'embedded',
            now: testEpoch,
            entries: [testEntry(uid: '1', constant: true)],
          ),
        },
      ),
    );
    final bindings = _StubBindings(_viewWith('local#character/c1'));
    const body = {
      'workspacePath': r'D:\Proj',
      'alreadyInjected': ['card:embedded:1'],
    };
    final changed = await handleResolve(
      {
        ...body,
        'alreadyInjectedContent': ['["card:embedded","1","old-digest"]'],
      },
      resolver,
      bindings: bindings,
    );
    expect(changed.statusCode, 200);
    expect(
      (changed.body['entries'] as List).single,
      containsPair('contentDigest', promptDigest('entry content')),
    );
    final duplicate = await handleResolve(
      {
        ...body,
        'alreadyInjectedContent': ['["card:embedded","1",null]'],
      },
      resolver,
      bindings: bindings,
    );
    expect(duplicate.statusCode, 200);
    expect(duplicate.body['entries'], isEmpty);
    expect(duplicate.body['card'], changed.body['card']);
  });

  test('nothing bound is 200 with outcome noBinding', () async {
    final response = await _resolve(
      <String, dynamic>{'workspacePath': r'D:\Proj', 'probe': 'hi'},
      view: const BindingsView(
        profiles: <BindingProfile>[],
        workspaces: <WorkspaceBinding>[],
        openLibraries: <String>['local'],
      ),
    );

    expect(response.statusCode, 200);
    // Not an error, and not byte-identical to a resolved-but-empty answer --
    // that pair was indistinguishable before 8.3, so a binding that was never
    // configured looked exactly like one that works.
    expect(response.body['outcome'], 'noBinding');
  });

  test('a closed library is 409, never a silent redirect', () async {
    final response = await _resolve(<String, dynamic>{
      'workspacePath': r'D:\Proj',
    }, view: _viewWith('account#abc#character/c1'));

    expect(response.statusCode, 409);
    expect(response.body['error'], 'library_unavailable');
    expect(response.body['library'], 'account#abc');
    // Falling back to whichever library is open would serve one account's card
    // under another's session and look like success.
    expect(response.statusCode, isNot(200));
  });

  test('a broken stored binding is 409, never the default card', () async {
    // Production path: handleResolve never passes an explicit `windows`, so path
    // semantics come from auto-detection (windows:null). The stored row points
    // at a profile that was deleted, and a default profile exists.
    final view = BindingsView(
      profiles: <BindingProfile>[
        BindingProfile(
          id: 'default',
          name: 'Default',
          isDefault: true,
          assets: <BindingAsset>[
            const BindingAsset(locator: 'local#character/c1', role: 'card'),
          ],
        ),
      ],
      workspaces: <WorkspaceBinding>[
        const WorkspaceBinding(normalizedPath: r'd:\proj', profileId: 'ghost'),
      ],
      openLibraries: const <String>['local'],
    );

    final response = await _resolve(<String, dynamic>{
      'workspacePath': r'D:\Proj',
      'probe': 'hi',
    }, view: view);

    expect(response.statusCode, 409);
    expect(response.body['error'], 'binding_broken');
    expect(response.body['profileId'], 'ghost');
    // A 200 here would silently inject the default card into a workspace the
    // user bound elsewhere -- the wrong character, looking like success.
    expect(response.statusCode, isNot(200));
    expect(response.body.containsKey('card'), isFalse);
    // Diagnostics must not carry the matched absolute path, in either casing.
    expect(response.body.toString(), isNot(contains(r'd:\proj')));
    expect(response.body.toString(), isNot(contains(r'D:\Proj')));
  });

  test(
    'an unreadable stored row does not resolve to the default card (windows:null)',
    () async {
      // Production branch: handleResolve never passes `windows`, so this runs on
      // auto-detection. The user's specific binding for D:\Proj has a stored key
      // that cannot be normalized; only its display path survives. A default profile
      // exists and would be silently substituted without the fail-safe gate.
      final view = BindingsView(
        profiles: <BindingProfile>[
          BindingProfile(
            id: 'specific',
            name: 'Specific',
            isDefault: false,
            assets: <BindingAsset>[
              const BindingAsset(locator: 'local#character/c1', role: 'card'),
            ],
          ),
          BindingProfile(
            id: 'default',
            name: 'Default',
            isDefault: true,
            assets: <BindingAsset>[
              const BindingAsset(locator: 'local#character/c1', role: 'card'),
            ],
          ),
        ],
        workspaces: <WorkspaceBinding>[
          WorkspaceBinding(
            normalizedPath: 'corrupt!!',
            profileId: 'specific',
            displayPath: r'D:\Proj',
          ),
        ],
        openLibraries: const <String>['local'],
      );

      final response = await _resolve(<String, dynamic>{
        'workspacePath': r'D:\Proj',
        'probe': 'hi',
      }, view: view);

      expect(response.statusCode, 409);
      expect(response.body['error'], 'binding_broken');
      expect(response.body['profileId'], 'specific');
      // Must be the row's own id, not the default, and never a 200 with a card.
      expect(response.body['profileId'], isNot('default'));
      expect(response.statusCode, isNot(200));
      expect(response.body.containsKey('card'), isFalse);
      // Diagnostics must not carry the recovered absolute path.
      expect(response.body.toString(), isNot(contains(r'd:\proj')));
      expect(response.body.toString(), isNot(contains(r'D:\Proj')));
    },
  );

  test(
    'an explicit Windows binding resolves under the windows:null branch',
    () async {
      // Without an explicit `windows` flag the request and the stored key are
      // normalized independently by auto-detection. A lowercase stored Windows key
      // and a cased request must still be the same binding; otherwise an explicitly
      // bound workspace would silently fall to the default or to noBinding.
      final view = BindingsView(
        profiles: <BindingProfile>[
          BindingProfile(
            id: 'work',
            name: 'Work',
            isDefault: false,
            assets: <BindingAsset>[
              const BindingAsset(locator: 'local#character/c1', role: 'card'),
            ],
          ),
          BindingProfile(
            id: 'default',
            name: 'Default',
            isDefault: true,
            assets: const <BindingAsset>[],
          ),
        ],
        workspaces: <WorkspaceBinding>[
          const WorkspaceBinding(normalizedPath: r'd:\proj', profileId: 'work'),
        ],
        openLibraries: const <String>['local'],
      );

      final response = await _resolve(<String, dynamic>{
        'workspacePath': r'D:\Proj',
        'probe': 'hi',
      }, view: view);

      expect(response.statusCode, 200);
      expect(response.body['outcome'], 'resolved');
    },
  );

  test('a missing bound asset is 404 with its own code', () async {
    final response = await _resolve(<String, dynamic>{
      'workspacePath': r'D:\Proj',
    }, probe: (_) => WorkspaceAssetState.missing);

    expect(response.statusCode, 404);
    expect(response.body['error'], 'asset_file_missing');
  });

  test('an undecodable bound asset is 422, not 404 and not 500', () async {
    final response = await _resolve(<String, dynamic>{
      'workspacePath': r'D:\Proj',
    }, probe: (_) => WorkspaceAssetState.undecodable);

    // The asset is there, so not 404; the service is fine, so not 500.
    expect(response.statusCode, 422);
    expect(response.body['error'], 'asset_undecodable');
  });

  test('an unusable workspace path is 400', () async {
    final response = await _resolve(<String, dynamic>{
      'workspacePath': 'relative/path',
    });

    expect(response.statusCode, 400);
    expect(response.body['error'], 'bad_request');
  });

  test('mixing workspace and explicit form is 400', () async {
    final response = await _resolve(<String, dynamic>{
      'workspacePath': r'D:\Proj',
      'characterCardId': 'c1',
    });

    expect(response.statusCode, 400);
  });

  test('the five workspace outcomes give five distinct signals', () async {
    final signals = <String>{};
    for (final probe in <(BindingsView?, WorkspaceAssetProbe?)>[
      (null, (_) => WorkspaceAssetState.usable),
      (
        const BindingsView(
          profiles: <BindingProfile>[],
          workspaces: <WorkspaceBinding>[],
          openLibraries: <String>['local'],
        ),
        null,
      ),
      (_viewWith('account#abc#character/c1'), null),
      (null, (_) => WorkspaceAssetState.missing),
      (null, (_) => WorkspaceAssetState.undecodable),
    ]) {
      final response = await _resolve(
        <String, dynamic>{'workspacePath': r'D:\Proj'},
        view: probe.$1,
        probe: probe.$2,
      );
      signals.add(
        '${response.statusCode}/${response.body['error'] ?? response.body['outcome']}',
      );
    }

    // Same guarantee as 8.3, now reached through binding resolution instead of
    // asset loading. Asserting the set size is what catches two of them
    // collapsing; checking each alone would pass even then.
    expect(signals, hasLength(5), reason: 'got $signals');
  });

  test('an explicit request is unaffected by the bindings source', () async {
    // The path that already worked must keep working without consulting
    // bindings at all -- the dev CLI and the existing tests depend on it.
    final response = await _resolve(<String, dynamic>{
      'characterCardId': '',
      'probe': 'hi',
    });

    expect(response.statusCode, 200);
    expect(response.body['outcome'], 'noBinding');
  });
}
