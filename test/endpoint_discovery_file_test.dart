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
