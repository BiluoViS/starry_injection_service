// Tests for the dev-only file-backed bindings source.
//
// This adapter exists so `bin/serve.dart` can answer workspace-form requests at
// all: without it the carrier serves `EmptyBindingsReadSource`, every workspace
// resolves to `noBinding`, and the path the DSH host now uses exclusively cannot
// be exercised outside the Flutter app.
//
// The cases below concentrate on the ways this file could fail SILENTLY, because
// those are the ones that would waste someone's afternoon: a bare id attributed to
// no library comes back as `library_unavailable` ("your library is closed") when
// the real problem is a missing line here, and a malformed file degrading to an
// empty view would be indistinguishable from a deliberately unbound workspace.

import 'dart:io';

import 'package:starry_injection_service/starry_injection_service_dev.dart';
import 'package:test/test.dart';

void main() {
  late Directory scratch;

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('starry-bindings-');
  });

  tearDown(() async {
    if (scratch.existsSync()) await scratch.delete(recursive: true);
  });

  Future<FileBindingsReadSource> write(String json) async {
    final file = File('${scratch.path}${Platform.pathSeparator}b.json');
    await file.writeAsString(json);
    return FileBindingsReadSource.fromFile(file.path);
  }

  group('short shape', () {
    test('a bare id is expanded to a device-library locator', () async {
      final source = await write('''
{"workspaces": {"d:\\\\proj": {"card": "michele-lee",
 "worldbooks": ["klbq-collapse"]}}}
''');
      final view = await source.read();

      final assets = view.profiles.single.assets;
      expect(assets[0].locator, 'local#character/michele-lee');
      expect(assets[0].role, 'card');
      expect(assets[1].locator, 'local#worldbook/klbq-collapse');
      expect(assets[1].role, 'worldbook');
    });

    test('the device library is declared open', () async {
      final source = await write(
        '{"workspaces": {"d:\\\\proj": {"card": "c1"}}}',
      );
      final view = await source.read();

      // Load-bearing: `resolveWorkspace` reports a locator whose library is not
      // in this list as `library_unavailable`, so a bare id with no declared
      // library would surface as "the library is closed" -- a message about the
      // app's state for what is really a missing line in the bindings file.
      expect(view.openLibraries, contains('local'));
    });

    test('a full locator is passed through unchanged', () async {
      final source = await write(
        '{"workspaces": {"d:\\\\proj": '
        '{"card": "account#abc123#character/c1"}}}',
      );
      final view = await source.read();

      expect(
        view.profiles.single.assets.single.locator,
        'account#abc123#character/c1',
      );
    });

    test('"default" becomes the default profile', () async {
      final source = await write('{"default": {"card": "c1"}}');
      final view = await source.read();

      expect(view.profiles.single.isDefault, isTrue);
      // No workspace rows: a default profile answers paths that match nothing,
      // which is how a single binding covers every workspace.
      expect(view.workspaces, isEmpty);
    });

    test('a per-path profile is not the default', () async {
      final source = await write(
        '{"workspaces": {"d:\\\\proj": {"card": "c1"}}}',
      );
      final view = await source.read();

      expect(view.profiles.single.isDefault, isFalse);
      expect(view.workspaces.single.normalizedPath, r'd:\proj');
      expect(view.workspaces.single.profileId, view.profiles.single.id);
    });

    test('default and per-path bindings coexist', () async {
      final source = await write('''
{"default": {"card": "fallback"},
 "workspaces": {"d:\\\\a": {"card": "a"}, "d:\\\\b": {"card": "b"}}}
''');
      final view = await source.read();

      expect(view.profiles.length, 3);
      expect(view.profiles.where((p) => p.isDefault).length, 1);
      expect(view.workspaces.length, 2);
      // Distinct profile ids, or two paths would share one binding.
      expect(
        view.workspaces.map((w) => w.profileId).toSet().length,
        2,
      );
    });

    test('worldbook order is preserved', () async {
      final source = await write('''
{"default": {"worldbooks": ["third", "first", "second"]}}
''');
      final view = await source.read();

      expect(
        view.profiles.single.assets.map((a) => a.locator).toList(),
        [
          'local#worldbook/third',
          'local#worldbook/first',
          'local#worldbook/second',
        ],
      );
    });
  });

  group('full shape', () {
    test('profiles and workspaces are read as written', () async {
      final source = await write('''
{"profiles": [{"id": "p1", "name": "Main", "isDefault": true,
  "assets": [{"locator": "local#character/c1", "role": "card"}]}],
 "workspaces": [{"normalizedPath": "d:\\\\proj", "profileId": "p1",
  "displayPath": "D:\\\\Proj", "workspaceId": "ws-1"}],
 "openLibraries": ["local"]}
''');
      final view = await source.read();

      expect(view.profiles.single.name, 'Main');
      expect(view.workspaces.single.displayPath, r'D:\Proj');
      expect(view.workspaces.single.workspaceId, 'ws-1');
    });

    test('a library a binding names is added when undeclared', () async {
      final source = await write('''
{"profiles": [{"id": "p1", "name": "p1", "isDefault": true,
  "assets": [{"locator": "account#hash9#character/c1", "role": "card"}]}],
 "workspaces": [],
 "openLibraries": []}
''');
      final view = await source.read();

      // Otherwise a correctly written binding resolves to `library_unavailable`
      // purely because this file forgot to list the library.
      expect(view.openLibraries, contains('account#hash9'));
    });

    test('an empty workspaces array is the wire view, not the shorthand', () async {
      // `workspaces` appears in both shapes and is told apart by TYPE. A list
      // means the wire view; reading an empty list as shorthand would throw
      // "declares neither default nor workspaces" for a valid file.
      final source = await write('{"workspaces": []}');
      final view = await source.read();

      expect(view.profiles, isEmpty);
      expect(view.workspaces, isEmpty);
    });
  });

  group('malformed input is rejected, not degraded', () {
    // Every case here would otherwise become an empty view, which the resolver
    // answers with `noBinding` and a host reports as "no card configured" -- so a
    // typo would be indistinguishable from a deliberately unbound workspace,
    // exactly the confusion `outcome: noBinding` exists to remove.

    test('a JSON array is rejected', () async {
      await expectLater(write('[]'), throwsA(isA<FormatException>()));
    });

    test('an empty object is rejected', () async {
      await expectLater(write('{}'), throwsA(isA<FormatException>()));
    });

    test('a binding naming nothing is rejected', () async {
      await expectLater(
        write('{"default": {}}'),
        throwsA(isA<FormatException>()),
      );
    });

    test('an empty card id is rejected', () async {
      await expectLater(
        write('{"default": {"card": ""}}'),
        throwsA(isA<FormatException>()),
      );
    });

    test('a non-string worldbook is rejected', () async {
      await expectLater(
        write('{"default": {"worldbooks": [7]}}'),
        throwsA(isA<FormatException>()),
      );
    });

    test('a profile without an id is rejected', () async {
      await expectLater(
        write('{"profiles": [{"name": "x", "assets": []}]}'),
        throwsA(isA<FormatException>()),
      );
    });

    test('an asset without a locator is rejected', () async {
      await expectLater(
        write('{"profiles": [{"id": "p", "assets": [{"role": "card"}]}]}'),
        throwsA(isA<FormatException>()),
      );
    });

    test('a missing file throws rather than serving nothing', () async {
      await expectLater(
        FileBindingsReadSource.fromFile(
          '${scratch.path}${Platform.pathSeparator}absent.json',
        ),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('invalid JSON throws', () async {
      await expectLater(write('{not json'), throwsA(isA<FormatException>()));
    });
  });

  test('read() is stable across calls', () async {
    final source = await write('{"default": {"card": "c1"}}');

    // The file is loaded once at construction: no watch, no reload. A view that
    // changed underneath an in-flight resolve would be harder to reason about
    // than restarting the carrier.
    final first = await source.read();
    final second = await source.read();
    expect(identical(first, second), isTrue);
  });
}
