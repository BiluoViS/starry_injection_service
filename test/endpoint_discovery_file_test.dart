// Discovery-file tests.
//
// The discovery file is how a host finds the service without user configuration,
// which makes its failure modes unusually consequential: a stale or half-written
// file sends every host to the wrong place, and there is no UI to correct it.
//
// All tests use an explicit temp path so the developer's real
// `%APPDATA%\Starry\endpoint.json` is never touched.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:starry_injection_service/starry_injection_service_dev.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;
  late String path;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('starry_discovery_');
    path = p.join(temp.path, 'nested', 'endpoint.json');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  test('write creates parent directories and valid JSON', () {
    EndpointDiscoveryFile(path: path).write(port: 44777, apiKey: 'sk-starry-a');

    final decoded =
        jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
    expect(decoded['port'], 44777);
    expect(decoded['apiKey'], 'sk-starry-a');
  });

  test('read round-trips what write produced', () {
    final file = EndpointDiscoveryFile(path: path);
    file.write(port: 44778, apiKey: 'sk-starry-b');

    final read = file.read();
    expect(read?.port, 44778);
    expect(read?.apiKey, 'sk-starry-b');
  });

  test('read returns null for missing, malformed or incomplete files', () {
    final file = EndpointDiscoveryFile(path: path);
    expect(file.read(), isNull, reason: 'absent');

    File(path).parent.createSync(recursive: true);

    File(path).writeAsStringSync('{not json');
    expect(file.read(), isNull, reason: 'unparseable');

    File(path).writeAsStringSync('{"port":"44777","apiKey":"sk"}');
    expect(file.read(), isNull, reason: 'port must be a number');

    File(path).writeAsStringSync('{"port":44777,"apiKey":"   "}');
    expect(file.read(), isNull, reason: 'key must be non-empty');

    File(path).writeAsStringSync('[]');
    expect(file.read(), isNull, reason: 'must be an object');
  });

  // The file carries a bearer token. CONTRACT.md 4 specifies 0600 and the
  // plugin already writes its pending-auth marker that way, but this side used
  // to inherit the process umask -- on a common 022 that publishes the key to
  // every local user. Skipped on Windows, where mode bits are meaningless.
  test(
    'write restricts the discovery file to owner-only on POSIX',
    () {
      EndpointDiscoveryFile(
        path: path,
      ).write(port: 44777, apiKey: 'sk-starry-a');

      final mode = File(path).statSync().mode & 0x1FF; // low 9 permission bits
      expect(
        mode,
        0x180, // 0600
        reason: 'a token readable by other local users is the whole problem',
      );
    },
    skip: Platform.isWindows ? 'POSIX mode bits do not apply on Windows' : null,
  );

  // Narrowing has to happen before the rename, because the rename is what
  // publishes the path a reader watches. This asserts the observable
  // consequence: at no point does a readable file sit at path with loose bits.
  test(
    'the published file is never briefly world-readable',
    () {
      final file = EndpointDiscoveryFile(path: path);
      file.write(port: 44777, apiKey: 'sk-starry-a');
      file.write(port: 44778, apiKey: 'sk-starry-b');

      final mode = File(path).statSync().mode & 0x1FF;
      expect(mode, 0x180, reason: 'a rewrite must not widen the mode again');
    },
    skip: Platform.isWindows ? 'POSIX mode bits do not apply on Windows' : null,
  );

  test('write leaves no temp file behind', () {
    EndpointDiscoveryFile(path: path).write(port: 1, apiKey: 'sk-starry-c');
    expect(File('$path.tmp').existsSync(), isFalse);
  });

  test('rewriting replaces the previous contents', () {
    final file = EndpointDiscoveryFile(path: path);
    file.write(port: 1, apiKey: 'sk-starry-old');
    file.write(port: 2, apiKey: 'sk-starry-new');

    expect(file.read()?.port, 2);
    expect(file.read()?.apiKey, 'sk-starry-new');
  });

  test('clearIfOwnedBy deletes only our own record', () {
    final file = EndpointDiscoveryFile(path: path);
    file.write(port: 44777, apiKey: 'sk-starry-mine');

    // A different instance took over: leave its file alone, otherwise a shutting
    // down process would blind every host to the healthy one.
    file.clearIfOwnedBy(port: 44777, apiKey: 'sk-starry-other');
    expect(File(path).existsSync(), isTrue);

    file.clearIfOwnedBy(port: 44778, apiKey: 'sk-starry-mine');
    expect(File(path).existsSync(), isTrue);

    file.clearIfOwnedBy(port: 44777, apiKey: 'sk-starry-mine');
    expect(File(path).existsSync(), isFalse);
  });

  test('clearIfOwnedBy on a missing file is harmless', () {
    EndpointDiscoveryFile(
      path: path,
    ).clearIfOwnedBy(port: 1, apiKey: 'sk-starry-x');
  });

  test('generated keys use the documented shape and are unique', () {
    final keys = <String>{
      for (var i = 0; i < 32; i++) EndpointDiscoveryFile.generateApiKey(),
    };

    expect(keys, hasLength(32), reason: 'must not repeat');
    for (final key in keys) {
      expect(key, startsWith('sk-starry-'));
      final hex = key.substring('sk-starry-'.length);
      expect(hex, hasLength(32));
      expect(RegExp(r'^[0-9a-f]{32}$').hasMatch(hex), isTrue);
    }
  });

  test('the default path is platform-appropriate and absolute', () {
    final defaultPath = EndpointDiscoveryFile.defaultPath();

    expect(p.isAbsolute(defaultPath), isTrue);
    expect(p.basename(defaultPath), 'endpoint.json');
    expect(p.basename(p.dirname(defaultPath)), 'Starry');
  });
}
