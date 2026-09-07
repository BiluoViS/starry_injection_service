import 'package:path/path.dart' as p;
import 'package:starry_injection_service/src/application/workspace_path.dart';
import 'package:test/test.dart';

String _key(String path, {bool? windows}) =>
    normalizeWorkspacePath(path, windows: windows).key;

void main() {
  group('normalizeWorkspacePath', () {
    test('folds case on Windows so config.toml and rollout agree', () {
      // The observed mismatch this exists for: Codex's config.toml writes
      // [projects.'d:\starry-1.07\_hook_probe'] all lowercase while the rollout
      // log carries "D:\\Starry-1.07\\_hook_probe". Without folding, a binding
      // written by one is invisible to the other -- and the symptom is a
      // *missing* injection, which looks like the feature being broken.
      expect(
        _key(r'D:\Starry-1.07\_hook_probe'),
        _key(r'd:\starry-1.07\_hook_probe'),
      );
    });

    test('unifies separators', () {
      expect(_key(r'D:\Starry\Proj'), _key('D:/Starry/Proj'));
      expect(_key(r'D:\Starry/Proj'), _key(r'D:\Starry\Proj'));
    });

    test('drops a trailing separator but keeps a bare root', () {
      expect(_key(r'D:\Proj\'), _key(r'D:\Proj'));
      expect(_key('D:/Proj/'), _key(r'D:\Proj'));
      // A root is all separator; stripping it would leave nothing to compare.
      expect(_key(r'D:\'), isNotEmpty);
      expect(_key('/', windows: false), '/');
    });

    test('resolves dot segments', () {
      expect(_key(r'D:\a\.\b\..\c'), _key(r'D:\a\c'));
      expect(_key(r'D:\a\b\..\..\c'), _key(r'D:\c'));
      expect(_key('/home/a/./b/../c', windows: false), '/home/a/c');
    });

    test('reduces every spelling of one directory to a single key', () {
      // The whole point of the type: all of these are the same directory.
      final keys = <String>{
        _key(r'D:\Starry-1.07\_hook_probe'),
        _key(r'd:\starry-1.07\_hook_probe'),
        _key('D:/Starry-1.07/_hook_probe'),
        _key(r'D:\Starry-1.07\_hook_probe\'),
        _key(r'D:\Starry-1.07\.\_hook_probe'),
        _key(r'D:\Starry-1.07\other\..\_hook_probe'),
        _key(r'  D:\Starry-1.07\_hook_probe  '),
      };
      expect(keys, hasLength(1));
    });

    test('keeps case on POSIX, where two cases are two directories', () {
      // Folding here would merge directories that genuinely differ, binding a
      // workspace the user never named.
      expect(
        _key('/home/Proj', windows: false),
        isNot(_key('/home/proj', windows: false)),
      );
    });

    test('handles UNC paths, root included', () {
      final unc = normalizeWorkspacePath(r'\\wsl$\Ubuntu\home\allen\projects');
      expect(unc.isWindows, isTrue);
      expect(unc.segments.first, r'\\wsl$\ubuntu');
      expect(unc.segments, contains('projects'));
      expect(_key(r'\\WSL$\Ubuntu\home'), _key(r'\\wsl$\ubuntu\home'));
    });

    test('infers the style from the path when not told', () {
      expect(normalizeWorkspacePath(r'D:\x').isWindows, isTrue);
      expect(normalizeWorkspacePath(r'\\server\share\x').isWindows, isTrue);
      expect(normalizeWorkspacePath('/home/allen/x').isWindows, isFalse);
    });

    test('rejects a relative path instead of guessing a working directory', () {
      // Includes the drive-relative form, which names a drive but still depends
      // on that drive's current directory.
      for (final path in <String>[
        'relative/x',
        r'relative\x',
        'C:relative',
        r'..\sibling',
        '',
        '   ',
      ]) {
        expect(
          () => normalizeWorkspacePath(path),
          throwsA(isA<WorkspacePathNotNormalizable>()),
          reason: 'must reject $path',
        );
      }
    });

    test('rejects a path that climbs past its root', () {
      // `path.normalize` clamps at the root instead of reporting: it turns
      // `D:\..\..\x` into `D:\x` with no signal. Accepting the rewrite would
      // bind a directory the user never wrote, so the climb has to be detected
      // on the raw segments before normalization.
      expect(
        p.Context(style: p.Style.windows).normalize(r'D:\..\..\x'),
        r'D:\x',
        reason: 'the silent rewrite this guard exists for',
      );

      for (final path in <String>[r'D:\..\..\x', r'D:\..\x', 'D:/../x']) {
        expect(
          () => normalizeWorkspacePath(path),
          throwsA(isA<WorkspacePathNotNormalizable>()),
          reason: 'must reject $path',
        );
      }
      expect(
        () => normalizeWorkspacePath('/../x', windows: false),
        throwsA(isA<WorkspacePathNotNormalizable>()),
      );

      // A `..` that stays inside the tree is still resolved, not rejected.
      expect(_key(r'D:\a\..\b'), _key(r'D:\b'));
    });

    test('tryNormalize reports failure without throwing', () {
      // Stored rows can be malformed, and reading a binding table must not
      // crash on one bad row.
      expect(tryNormalizeWorkspacePath('relative/x'), isNull);
      expect(tryNormalizeWorkspacePath(r'D:\ok'), isNotNull);
    });

    test('equality follows the key, not the spelling', () {
      expect(
        normalizeWorkspacePath(r'D:\Proj'),
        normalizeWorkspacePath('d:/proj/'),
      );
      expect(
        normalizeWorkspacePath(r'D:\Proj').hashCode,
        normalizeWorkspacePath('d:/proj/').hashCode,
      );
      // Usable as a map key, which is how a binding table is indexed.
      final seen = <NormalizedWorkspacePath, int>{
        normalizeWorkspacePath(r'D:\Proj'): 1,
      };
      expect(seen[normalizeWorkspacePath('D:/PROJ')], 1);
    });
  });

  group('workspacePathContains', () {
    test('does not let a sibling prefix match', () {
      // The defect a string prefix test would produce: one project's persona
      // injected into a different project's session.
      final proj = normalizeWorkspacePath(r'D:\Proj');
      final projects = normalizeWorkspacePath(r'D:\Projects');
      expect(workspacePathContains(proj, projects), isFalse);
      expect(workspacePathContains(projects, proj), isFalse);

      // Confirms the sibling case really is a string prefix, so the test is
      // exercising the distinction rather than a pair that could not collide.
      expect(projects.key.startsWith(proj.key), isTrue);
    });

    test('matches a directory and its descendants', () {
      final root = normalizeWorkspacePath(r'D:\Proj');
      expect(workspacePathContains(root, root), isTrue);
      expect(
        workspacePathContains(root, normalizeWorkspacePath(r'D:\Proj\sub')),
        isTrue,
      );
      expect(
        workspacePathContains(root, normalizeWorkspacePath(r'D:\Proj\a\b\c')),
        isTrue,
      );
      expect(
        workspacePathContains(normalizeWorkspacePath(r'D:\Proj\sub'), root),
        isFalse,
      );
    });

    test('does not match across roots', () {
      expect(
        workspacePathContains(
          normalizeWorkspacePath(r'C:\Proj'),
          normalizeWorkspacePath(r'D:\Proj\sub'),
        ),
        isFalse,
      );
    });
  });

  group('resolveWorkspaceBinding', () {
    WorkspaceBindingCandidate<String> candidate(String path, String value) =>
        WorkspaceBindingCandidate<String>(
          path: normalizeWorkspacePath(path),
          value: value,
        );

    test('returns null when nothing matches', () {
      final result = resolveWorkspaceBinding(
        normalizeWorkspacePath(r'D:\Elsewhere'),
        <WorkspaceBindingCandidate<String>>[candidate(r'D:\Proj', 'p1')],
      );
      expect(result, isNull);
    });

    test('picks the longest match so a nested binding wins', () {
      // A user who binds the subsite specifically means the subsite.
      final result = resolveWorkspaceBinding(
        normalizeWorkspacePath(r'D:\Proj\subsite\deep'),
        <WorkspaceBindingCandidate<String>>[
          candidate(r'D:\Proj', 'outer'),
          candidate(r'D:\Proj\subsite', 'inner'),
        ],
      );
      expect(result?.value, 'inner');
    });

    test('is independent of candidate order', () {
      // Order-dependence here would make the answer depend on row order in the
      // binding table.
      final ordered = <WorkspaceBindingCandidate<String>>[
        candidate(r'D:\Proj', 'outer'),
        candidate(r'D:\Proj\subsite', 'inner'),
      ];
      final target = normalizeWorkspacePath(r'D:\Proj\subsite\deep');
      expect(resolveWorkspaceBinding(target, ordered)?.value, 'inner');
      expect(
        resolveWorkspaceBinding(target, ordered.reversed)?.value,
        'inner',
      );
    });

    test('matches a binding stored in a different spelling', () {
      // The stored row and the host's report will not agree on case or
      // separators; the key is what has to agree.
      final result = resolveWorkspaceBinding(
        normalizeWorkspacePath(r'D:\Starry-1.07\_hook_probe'),
        <WorkspaceBindingCandidate<String>>[
          candidate('d:/starry-1.07/', 'root'),
        ],
      );
      expect(result?.value, 'root');
    });

    test('does not pick a sibling binding', () {
      final result = resolveWorkspaceBinding(
        normalizeWorkspacePath(r'D:\Projects\app'),
        <WorkspaceBindingCandidate<String>>[candidate(r'D:\Proj', 'wrong')],
      );
      expect(result, isNull);
    });

    test('prefers an exact match over an ancestor', () {
      final result = resolveWorkspaceBinding(
        normalizeWorkspacePath(r'D:\Proj\subsite'),
        <WorkspaceBindingCandidate<String>>[
          candidate(r'D:\Proj', 'outer'),
          candidate(r'D:\Proj\subsite', 'exact'),
        ],
      );
      expect(result?.value, 'exact');
    });
  });
}
