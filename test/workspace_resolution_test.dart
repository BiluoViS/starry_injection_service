// Task 8.5: the seven cases the task names, checked end to end.
//
// 8.2's suite covers path normalization in isolation. This file covers the same
// seven concerns through `resolveWorkspace`, i.e. path plus bindings plus open
// libraries producing one outcome, because that is the layer a user actually
// meets: normalizing correctly and then answering with the wrong profile is
// still the wrong character card.
//
// The last of the seven -- "each failure result" -- is asserted as mutual
// distinctness rather than one test per case. Checking each in isolation would
// pass even if two of them returned the same thing, and two failures that look
// alike is precisely the defect worth preventing.

import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:test/test.dart';

BindingsView _view({
  List<WorkspaceBinding> workspaces = const <WorkspaceBinding>[],
  List<BindingProfile> profiles = const <BindingProfile>[],
  List<String> openLibraries = const <String>['local'],
}) => BindingsView(
  profiles: profiles,
  workspaces: workspaces,
  openLibraries: openLibraries,
);

BindingProfile _profile(
  String id, {
  bool isDefault = false,
  List<BindingAsset> assets = const <BindingAsset>[],
}) => BindingProfile(id: id, name: id, isDefault: isDefault, assets: assets);

BindingAsset _asset(String locator, {String role = 'card'}) =>
    BindingAsset(locator: locator, role: role);

WorkspaceBinding _bind(String path, String profileId) =>
    WorkspaceBinding(normalizedPath: path, profileId: profileId);

const _card = 'local#character/card-1';

void main() {
  group('8.5 case folding', () {
    test('a differently-cased path finds a Windows binding', () {
      final view = _view(
        workspaces: <WorkspaceBinding>[_bind(r'd:\proj', 'p')],
        profiles: <BindingProfile>[
          _profile('p', assets: <BindingAsset>[_asset(_card)]),
        ],
      );

      // Stored lowercase (as Codex's config.toml writes it), asked with the
      // original casing (as a rollout log carries it).
      final result = resolveWorkspace(r'D:\Proj', view, windows: true);

      expect(result.resolution, WorkspaceResolution.resolved);
      expect(result.profileId, 'p');
      expect(result.matchedPath, r'd:\proj');
    });

    test('case is significant on POSIX', () {
      final view = _view(
        workspaces: <WorkspaceBinding>[_bind('/home/Proj', 'p')],
        profiles: <BindingProfile>[_profile('p')],
      );

      // No default profile, so a miss is observable as noBinding rather than
      // being absorbed by a fallback.
      final result = resolveWorkspace('/home/proj', view, windows: false);
      expect(result.resolution, WorkspaceResolution.noBinding);
    });
  });

  group('8.5 separators and trailing separators', () {
    test('forward and back slashes reach the same binding', () {
      final view = _view(
        workspaces: <WorkspaceBinding>[_bind(r'd:\a\b', 'p')],
        profiles: <BindingProfile>[_profile('p')],
      );

      for (final spelling in <String>[r'D:\a\b', 'D:/a/b', r'D:\a/b']) {
        expect(
          resolveWorkspace(spelling, view, windows: true).profileId,
          'p',
          reason: spelling,
        );
      }
    });

    test('a trailing separator does not change the answer', () {
      final view = _view(
        workspaces: <WorkspaceBinding>[_bind(r'd:\a\b', 'p')],
        profiles: <BindingProfile>[_profile('p')],
      );

      expect(resolveWorkspace(r'D:\a\b\', view, windows: true).profileId, 'p');
      expect(resolveWorkspace('D:/a/b/', view, windows: true).profileId, 'p');
    });

    test('a binding stored with a trailing separator still matches', () {
      // The stored side gets normalized too; otherwise a row the user typed
      // with a trailing slash would silently never match.
      final view = _view(
        workspaces: <WorkspaceBinding>[_bind(r'D:\a\b\', 'p')],
        profiles: <BindingProfile>[_profile('p')],
      );

      expect(resolveWorkspace(r'D:\a\b', view, windows: true).profileId, 'p');
    });
  });

  group('8.5 dot segments', () {
    test('. and .. resolve before matching', () {
      final view = _view(
        workspaces: <WorkspaceBinding>[_bind(r'd:\a\c', 'p')],
        profiles: <BindingProfile>[_profile('p')],
      );

      for (final spelling in <String>[
        r'D:\a\.\c',
        r'D:\a\b\..\c',
        r'D:\a\b\.\..\c',
      ]) {
        expect(
          resolveWorkspace(spelling, view, windows: true).profileId,
          'p',
          reason: spelling,
        );
      }
    });

    test('a path climbing past its root is unusable, not unbound', () {
      // Two different problems: the host sent something impossible, versus
      // nothing being configured. Collapsing them hides a host bug behind a
      // legitimate state.
      final view = _view(
        profiles: <BindingProfile>[_profile('d', isDefault: true)],
      );

      final result = resolveWorkspace(r'D:\..\..\x', view, windows: true);
      expect(result.resolution, WorkspaceResolution.unusablePath);
      expect(result.resolution, isNot(WorkspaceResolution.noBinding));
      // Even though a default profile exists, it must not be applied.
      expect(result.profileId, isNull);
    });

    test('a relative path is unusable rather than guessed at', () {
      final view = _view(
        profiles: <BindingProfile>[_profile('d', isDefault: true)],
      );

      expect(
        resolveWorkspace('relative/path', view, windows: true).resolution,
        WorkspaceResolution.unusablePath,
      );
      // Drive-relative is the sneaky one: it looks absolute.
      expect(
        resolveWorkspace('C:relative', view, windows: true).resolution,
        WorkspaceResolution.unusablePath,
      );
    });
  });

  group('8.5 sibling prefix', () {
    test(r'D:\Proj does not answer for D:\Projects', () {
      // A string prefix test passes here, which is why the implementation
      // compares path segments.
      final view = _view(
        workspaces: <WorkspaceBinding>[_bind(r'd:\proj', 'p')],
        profiles: <BindingProfile>[_profile('p')],
      );

      final result = resolveWorkspace(r'D:\Projects', view, windows: true);
      expect(result.resolution, WorkspaceResolution.noBinding);
      // Confirms the test is meaningful: it really is a string prefix.
      expect(r'd:\projects'.startsWith(r'd:\proj'), isTrue);
    });

    test('a sibling does not win over a real ancestor', () {
      final view = _view(
        workspaces: <WorkspaceBinding>[
          _bind(r'd:\proj', 'ancestor'),
          _bind(r'd:\projects', 'sibling'),
        ],
        profiles: <BindingProfile>[_profile('ancestor'), _profile('sibling')],
      );

      expect(
        resolveWorkspace(r'D:\Proj\inner', view, windows: true).profileId,
        'ancestor',
      );
    });
  });

  group('8.5 nested bindings', () {
    test('the longest match wins', () {
      final view = _view(
        workspaces: <WorkspaceBinding>[
          _bind(r'd:\proj', 'outer'),
          _bind(r'd:\proj\site', 'inner'),
        ],
        profiles: <BindingProfile>[_profile('outer'), _profile('inner')],
      );

      expect(
        resolveWorkspace(r'D:\Proj\site\deep', view, windows: true).profileId,
        'inner',
      );
      expect(
        resolveWorkspace(r'D:\Proj\other', view, windows: true).profileId,
        'outer',
      );
    });

    test('candidate order does not matter', () {
      final outer = _bind(r'd:\proj', 'outer');
      final inner = _bind(r'd:\proj\site', 'inner');
      final profiles = <BindingProfile>[_profile('outer'), _profile('inner')];

      for (final order in <List<WorkspaceBinding>>[
        <WorkspaceBinding>[outer, inner],
        <WorkspaceBinding>[inner, outer],
      ]) {
        expect(
          resolveWorkspace(
            r'D:\Proj\site',
            _view(workspaces: order, profiles: profiles),
            windows: true,
          ).profileId,
          'inner',
        );
      }
    });

    test('an explicit binding beats the default profile', () {
      final view = _view(
        workspaces: <WorkspaceBinding>[_bind(r'd:\proj', 'explicit')],
        profiles: <BindingProfile>[
          _profile('explicit'),
          _profile('fallback', isDefault: true),
        ],
      );

      expect(
        resolveWorkspace(r'D:\Proj', view, windows: true).profileId,
        'explicit',
      );
      // And the default still answers an unbound directory.
      final other = resolveWorkspace(r'D:\Elsewhere', view, windows: true);
      expect(other.profileId, 'fallback');
      // matchedPath is null on a fallback, so a diagnostics row can say the
      // default answered rather than implying a binding existed.
      expect(other.matchedPath, isNull);
    });

    test('a corrupt stored row does not disable the others', () {
      final view = _view(
        workspaces: <WorkspaceBinding>[
          _bind('not-an-absolute-path', 'broken'),
          _bind(r'd:\proj', 'good'),
        ],
        profiles: <BindingProfile>[_profile('broken'), _profile('good')],
      );

      expect(
        resolveWorkspace(r'D:\Proj', view, windows: true).profileId,
        'good',
      );
    });
  });

  group('8.5 each failure result', () {
    BindingsView viewWith(String locator, {List<String>? open}) => _view(
      workspaces: <WorkspaceBinding>[_bind(r'd:\proj', 'p')],
      profiles: <BindingProfile>[
        _profile('p', assets: <BindingAsset>[_asset(locator)]),
      ],
      openLibraries: open ?? const <String>['local'],
    );

    test('no binding', () {
      final result = resolveWorkspace(
        r'D:\Nowhere',
        _view(profiles: <BindingProfile>[_profile('p')]),
        windows: true,
      );
      expect(result.resolution, WorkspaceResolution.noBinding);
      expect(resolutionFailure(result), isNull, reason: 'not an error');
    });

    test('library unavailable', () {
      final result = resolveWorkspace(
        r'D:\Proj',
        viewWith('account#abc#character/c1'),
        windows: true,
      );

      expect(result.resolution, WorkspaceResolution.libraryUnavailable);
      expect(result.library, 'account#abc');
      // The library, not just the account hash: the caller has to be able to
      // say which library to open.
      expect(
        resolutionFailure(result),
        isA<InjectionLibraryUnavailableException>(),
      );
    });

    test('missing asset', () {
      final result = resolveWorkspace(
        r'D:\Proj',
        viewWith(_card),
        windows: true,
        assetProbe: (_) => WorkspaceAssetState.missing,
      );

      expect(result.resolution, WorkspaceResolution.missingAsset);
      final failure = resolutionFailure(result);
      expect(failure, isA<InjectionAssetNotFoundException>());
      expect(
        (failure! as InjectionAssetNotFoundException).failure,
        InjectionAssetFailure.missingFile,
      );
    });

    test('undecodable asset', () {
      final result = resolveWorkspace(
        r'D:\Proj',
        viewWith(_card),
        windows: true,
        assetProbe: (_) => WorkspaceAssetState.undecodable,
      );

      expect(result.resolution, WorkspaceResolution.undecodableAsset);
      expect(
        (resolutionFailure(result)! as InjectionAssetNotFoundException).failure,
        InjectionAssetFailure.undecodable,
      );
    });

    test('an unparseable locator is undecodable, not missing', () {
      // The row exists and names something; it just cannot be read. Reporting
      // it as missing would send the user looking for a deleted resource.
      final result = resolveWorkspace(
        r'D:\Proj',
        viewWith('garbage-without-structure'),
        windows: true,
      );
      expect(result.resolution, WorkspaceResolution.undecodableAsset);
    });

    test('all six outcomes are mutually distinct', () {
      // The point of the task. Asserting each in isolation would pass even if
      // two returned the same value.
      final outcomes = <WorkspaceResolution>{
        resolveWorkspace(
          r'D:\Proj',
          viewWith(_card),
          windows: true,
          assetProbe: (_) => WorkspaceAssetState.usable,
        ).resolution,
        resolveWorkspace(
          r'D:\Nowhere',
          _view(profiles: <BindingProfile>[_profile('p')]),
          windows: true,
        ).resolution,
        resolveWorkspace(
          r'D:\Proj',
          viewWith('account#abc#character/c1'),
          windows: true,
        ).resolution,
        resolveWorkspace(
          r'D:\Proj',
          viewWith(_card),
          windows: true,
          assetProbe: (_) => WorkspaceAssetState.missing,
        ).resolution,
        resolveWorkspace(
          r'D:\Proj',
          viewWith(_card),
          windows: true,
          assetProbe: (_) => WorkspaceAssetState.undecodable,
        ).resolution,
        resolveWorkspace(
          r'D:\..\..\x',
          viewWith(_card),
          windows: true,
        ).resolution,
      };

      expect(
        outcomes,
        hasLength(6),
        reason: 'each situation needs its own outcome, got $outcomes',
      );
      expect(outcomes, containsAll(WorkspaceResolution.values));
    });

    test('a broken profile reference is not silently "nothing bound"', () {
      // The user configured something and it is now broken; a bare noBinding
      // with no detail would read as "you never set this up".
      final result = resolveWorkspace(
        r'D:\Proj',
        _view(
          workspaces: <WorkspaceBinding>[_bind(r'd:\proj', 'ghost')],
          profiles: <BindingProfile>[_profile('other')],
        ),
        windows: true,
      );

      expect(result.resolution, WorkspaceResolution.noBinding);
      expect(result.detail, contains('unknown profile'));
    });

    test('an empty profile resolves rather than failing', () {
      // A deliberately empty binding is a legitimate configuration, and must
      // not be reported as any of the failures.
      final result = resolveWorkspace(
        r'D:\Proj',
        _view(
          workspaces: <WorkspaceBinding>[_bind(r'd:\proj', 'p')],
          profiles: <BindingProfile>[_profile('p')],
        ),
        windows: true,
      );

      expect(result.resolution, WorkspaceResolution.resolved);
      expect(result.assets, isEmpty);
      expect(resolutionFailure(result), isNull);
    });

    test('the failure detail never carries asset contents', () {
      final result = resolveWorkspace(
        r'D:\Proj',
        viewWith(_card),
        windows: true,
        assetProbe: (_) => WorkspaceAssetState.undecodable,
      );
      final json = result.toJson();
      expect(json['resolution'], 'undecodableAsset');
      expect(json['assetLocator'], _card);
      // Only identifiers, never prose.
      expect(json.toString(), isNot(contains('description')));
    });
  });

  group('8.5 the locator library split', () {
    test('an account library with its own separator is split correctly', () {
      // account#<hash> contains a '#', so splitting on the first one would
      // report the library as bare "account" and match nothing.
      expect(libraryOfLocator('account#abc123#character/c1'), 'account#abc123');
      expect(libraryOfLocator('local#character/c1'), 'local');
    });

    test('a malformed locator reports null rather than a guess', () {
      expect(libraryOfLocator('nonsense'), isNull);
      expect(libraryOfLocator('local#character'), isNull);
      expect(libraryOfLocator('/leading'), isNull);
    });
  });
}
