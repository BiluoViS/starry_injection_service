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
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:starry_injection_service/starry_injection_service_dev.dart';
import 'package:test/test.dart';

/// Samples the permission bits of [args] `[tmpPath, reply, ready, sentinel]`.
///
/// This runs in its own isolate, and therefore on its own thread, which is the
/// whole point: `write()` is synchronous, so an in-isolate check can only ever
/// run before or after it, never during. Only a concurrent observer can see an
/// intermediate state, and an intermediate state is exactly what the discovery
/// file's guarantee is about.
void _samplePermissions(List<Object> args) {
  final tmpPath = args[0] as String;
  final reply = args[1] as SendPort;
  final ready = args[2] as SendPort;
  final sentinelPath = args[3] as String;

  ready.send('ready');

  final modes = <int>[];
  final sentinel = File(sentinelPath);
  // The hard deadline only exists so a failing test cannot hang the suite.
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (DateTime.now().isBefore(deadline)) {
    final stat = FileStat.statSync(tmpPath);
    if (stat.type != FileSystemEntityType.notFound) {
      modes.add(stat.mode & 0x1FF);
    }
    if (sentinel.existsSync()) break;
  }

  reply.send(modes);
}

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
  // publishes the path a reader watches. This asserts the final mode only: the
  // name says what it covers, because an in-isolate check runs either side of a
  // synchronous `write()`, never during it. The interval itself is the next
  // test's job.
  test(
    'a rewrite does not widen the published mode again',
    () {
      final file = EndpointDiscoveryFile(path: path);
      file.write(port: 44777, apiKey: 'sk-starry-a');
      file.write(port: 44778, apiKey: 'sk-starry-b');

      final mode = File(path).statSync().mode & 0x1FF;
      expect(mode, 0x180, reason: 'a rewrite must not widen the mode again');
    },
    skip: Platform.isWindows ? 'POSIX mode bits do not apply on Windows' : null,
  );

  // The intermediate state, which is where the exposure actually lived.
  //
  // The final file was already 0600, so every assertion on the final mode
  // passed while `endpoint.json.tmp` sat at the umask default (0644 under a
  // common 022) for the duration of a `chmod` fork/exec. A reader polling a
  // predictable path needs one instant, not the steady state, so this samples
  // the `.tmp` from a concurrent isolate instead of inspecting the outcome.
  test(
    'the temp file is never group- or world-readable while it exists',
    () async {
      final tmpPath = '$path.tmp';
      final sentinel = p.join(temp.path, 'writes-finished');

      final reply = ReceivePort();
      final ready = ReceivePort();
      final isolate = await Isolate.spawn(_samplePermissions, <Object>[
        tmpPath,
        reply.sendPort,
        ready.sendPort,
        sentinel,
      ]);
      addTearDown(() {
        isolate.kill(priority: Isolate.immediate);
        reply.close();
      });

      await ready.first; // do not race the observer's first sample
      ready.close();

      final file = EndpointDiscoveryFile(path: path);
      // Several writes: one .tmp lifetime can be missed, eight cannot.
      for (var i = 0; i < 8; i++) {
        file.write(port: 44777 + i, apiKey: 'sk-starry-$i');
        sleep(const Duration(milliseconds: 20));
      }
      File(sentinel).writeAsStringSync('done');

      final modes = (await reply.first as List).cast<int>();

      // Without this the test would pass vacuously on a machine where the
      // observer never managed to stat the .tmp at all.
      expect(
        modes,
        isNotEmpty,
        reason: 'the observer never saw the temp file, so it proved nothing',
      );

      final loose = modes.where((mode) => mode & 0x03F != 0).toSet();
      expect(
        loose.map((mode) => mode.toRadixString(8)).toList(),
        isEmpty,
        reason:
            'the temp file carries the apiKey; a single group- or '
            'other-readable instant at a predictable path is the exposure, '
            'and the final mode cannot reveal it',
      );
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
