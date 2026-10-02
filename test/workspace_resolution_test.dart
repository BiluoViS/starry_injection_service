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

import 'dart:convert';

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

    test('all seven outcomes are mutually distinct', () {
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
        resolveWorkspace(
          r'D:\Proj',
          _view(
            workspaces: <WorkspaceBinding>[_bind(r'd:\proj', 'ghost')],
            profiles: <BindingProfile>[_profile('default', isDefault: true)],
          ),
          windows: true,
        ).resolution,
      };

      expect(
        outcomes,
        hasLength(7),
        reason: 'each situation needs its own outcome, got $outcomes',
      );
      expect(outcomes, containsAll(WorkspaceResolution.values));
    });

    test(
      'a broken profile reference is reported, not resolved as nothing bound',
      () {
        // The user configured D:\Proj, but the profile it points at was deleted.
        // A bare noBinding read as "you never set this up", and falling through to
        // the default profile would inject the wrong card. Both are forbidden.
        final view = _view(
          workspaces: <WorkspaceBinding>[_bind(r'd:\proj', 'ghost')],
          profiles: <BindingProfile>[
            _profile(
              'default',
              isDefault: true,
              assets: <BindingAsset>[_asset(_card)],
            ),
          ],
        );

        final result = resolveWorkspace(r'D:\Proj', view, windows: true);

        expect(result.resolution, WorkspaceResolution.bindingBroken);
        // The dangling id is preserved; the default profile is NOT substituted.
        expect(result.profileId, 'ghost');
        expect(result.profileId, isNot('default'));
        expect(result.assets, isEmpty);
        expect(result.detail, contains('profile'));
        expect(
          resolutionFailure(result),
          isA<InjectionBindingBrokenException>(),
        );
      },
    );

    test(
      'a corrupt row targeting this workspace does not fall to a parent binding',
      () {
        // The user's SPECIFIC binding for D:\Proj has a corrupt stored key; a
        // valid, shallower parent binding exists and would otherwise win by
        // longest-match. Silently using the parent injects the wrong character.
        final view = _view(
          workspaces: <WorkspaceBinding>[
            WorkspaceBinding(
              normalizedPath: 'corrupt!!',
              profileId: 'specific',
              displayPath: r'D:\Proj',
            ),
            _bind(r'd:\', 'parent'),
          ],
          profiles: <BindingProfile>[
            _profile('specific'),
            _profile('parent'),
            _profile('default', isDefault: true),
          ],
        );

        final result = resolveWorkspace(r'D:\Proj', view, windows: true);

        expect(result.resolution, WorkspaceResolution.bindingBroken);
        // The row's own id, never the parent's and never the default.
        expect(result.profileId, 'specific');
        expect(result.profileId, isNot('parent'));
        expect(result.profileId, isNot('default'));
        expect(result.assets, isEmpty);
      },
    );

    test(
      'a corrupt row targeting this workspace does not fall to the default profile',
      () {
        // No clean row at all: the corrupt row is the only binding for D:\Proj.
        // Without this gate it would be skipped and the default card injected.
        final view = _view(
          workspaces: <WorkspaceBinding>[
            WorkspaceBinding(
              normalizedPath: 'corrupt!!',
              profileId: 'specific',
              displayPath: r'D:\Proj',
            ),
          ],
          profiles: <BindingProfile>[
            _profile('specific'),
            _profile(
              'default',
              isDefault: true,
              assets: <BindingAsset>[_asset(_card)],
            ),
          ],
        );

        final result = resolveWorkspace(r'D:\Proj', view, windows: true);

        expect(result.resolution, WorkspaceResolution.bindingBroken);
        expect(result.profileId, 'specific');
        expect(result.profileId, isNot('default'));
        // The default card must not be substituted into this workspace.
        expect(result.assets, isEmpty);
        expect(
          resolutionFailure(result),
          isA<InjectionBindingBrokenException>(),
        );
      },
    );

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

  group('ignored broken bindings summary', () {
    test('a clean view reports no ignored rows', () {
      final view = _view(
        workspaces: <WorkspaceBinding>[_bind(r'd:\proj', 'good')],
        profiles: <BindingProfile>[_profile('good')],
      );
      final summary = summarizeIgnoredBrokenBindings(view);
      expect(summary.count, 0);
      expect(summary.entries, isEmpty);
    });

    test('an unrelated broken row is skipped and reported', () {
      // The row's key is garbage and does not recover to the request. It must
      // NOT block resolution, and it must show up in the summary.
      const secretPath = r'C:\Users\someone\very\private\project';
      final view = _view(
        workspaces: <WorkspaceBinding>[
          const WorkspaceBinding(
            normalizedPath: 'not-an-absolute-path',
            profileId: 'ghost',
          ),
          _bind(r'd:\proj', 'good'),
        ],
        profiles: <BindingProfile>[_profile('good')],
      );

      // Resolution: the clean row wins, the broken row does not block.
      final result = resolveWorkspace(r'D:\Proj', view, windows: true);
      expect(result.resolution, WorkspaceResolution.resolved);
      expect(result.profileId, 'good');

      // Summary: the broken row is visible, with a reason and a safe id.
      final summary = summarizeIgnoredBrokenBindings(view);
      expect(summary.count, 1);
      final entry = summary.entries.single;
      expect(entry.reason, 'un-normalizable-path');
      expect(entry.profileId, 'ghost');
      expect(entry.safeId, isNotEmpty);
      // The safe id is a short hex token, not the path.
      expect(entry.safeId, isNot(contains('not-an-absolute-path')));
      expect(entry.safeId.length, lessThanOrEqualTo(16));
      expect(entry.safeId, isNot(contains(secretPath)));
    });

    test('multiple broken rows are counted', () {
      final view = _view(
        workspaces: <WorkspaceBinding>[
          const WorkspaceBinding(normalizedPath: ';;;', profileId: 'a'),
          const WorkspaceBinding(normalizedPath: '', profileId: 'b'),
          const WorkspaceBinding(
            normalizedPath: 'relative/path',
            profileId: 'c',
          ),
          _bind(r'd:\proj', 'good'),
        ],
        profiles: <BindingProfile>[_profile('good')],
      );

      final summary = summarizeIgnoredBrokenBindings(view);
      expect(summary.count, 3);
      expect(
        summary.entries.map((e) => e.profileId),
        containsAll(['a', 'b', 'c']),
      );
    });

    test('the summary never echoes the stored path or display path', () {
      // The whole point: a diagnostics row must not publish where on disk the
      // broken workspace lives. The safeId is a one-way hash, not the path.
      const secretNormalized = r'D:\TopSecret\Project\Alpha';
      const secretDisplay = r'D:\TopSecret\Project\Alpha (copy)';
      final view = _view(
        workspaces: <WorkspaceBinding>[
          const WorkspaceBinding(
            normalizedPath: 'corrupt!!',
            profileId: 'ghost',
            displayPath: secretDisplay,
          ),
        ],
      );

      final summary = summarizeIgnoredBrokenBindings(view, windows: true);
      final json = summary.toJson();
      final encoded = jsonEncode(json);

      expect(encoded, isNot(contains(secretNormalized)));
      expect(encoded, isNot(contains(secretDisplay)));
      expect(encoded, isNot(contains('corrupt!!')));
      // The profile id is safe to carry.
      expect(encoded, contains('ghost'));
      // The safe id itself is present and is a short hex string.
      final entry = summary.entries.single;
      expect(RegExp(r'^[0-9a-f]+$').hasMatch(entry.safeId), isTrue);
    });

    test(
      'a broken row that recovers to the request still 409s, not silent',
      () {
        // The summary lists un-normalizable rows regardless of request context,
        // but resolution itself must still promote a row that recovers to THIS
        // workspace to 409 (not silently skip it).
        final view = _view(
          workspaces: <WorkspaceBinding>[
            WorkspaceBinding(
              normalizedPath: 'corrupt!!',
              profileId: 'specific',
              displayPath: r'D:\Proj',
            ),
          ],
          profiles: <BindingProfile>[
            _profile('specific'),
            _profile('default', isDefault: true),
          ],
        );

        final result = resolveWorkspace(r'D:\Proj', view, windows: true);
        expect(result.resolution, WorkspaceResolution.bindingBroken);
        expect(result.profileId, 'specific');

        // The summary still sees the row as un-normalizable on its key.
        final summary = summarizeIgnoredBrokenBindings(view);
        expect(summary.count, 1);
        expect(summary.entries.single.profileId, 'specific');
      },
    );

    test('a cross-OS path is not broken: it auto-detects and normalizes', () {
      // A Windows key on a Linux server auto-detects as Windows and normalizes
      // cleanly. It is not a "broken" row -- it is an inactive binding. The
      // summary must not flag it as garbage.
      final view = _view(
        workspaces: <WorkspaceBinding>[_bind(r'd:\proj', 'good')],
        profiles: <BindingProfile>[_profile('good')],
      );

      final summary = summarizeIgnoredBrokenBindings(view);
      expect(summary.count, 0);
    });

    test('the safe id is stable across calls', () {
      final row = const WorkspaceBinding(
        normalizedPath: 'garbage',
        profileId: 'ghost',
      );
      final view = _view(workspaces: <WorkspaceBinding>[row]);
      final a = summarizeIgnoredBrokenBindings(view).entries.single.safeId;
      final b = summarizeIgnoredBrokenBindings(view).entries.single.safeId;
      expect(a, b);
    });
  });
}
