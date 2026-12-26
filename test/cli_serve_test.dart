// CLI carrier tests: argument parsing, fault injection and discovery publication.
//
// These matter because the fault switches are how a host's fail-open paths get
// exercised at all. If `--fault=fail401` silently parsed as "none", the DSH
// acceptance matrix would report a passing run while never actually testing the
// failure branch 鈥?the exact class of false-green this whole effort exists to
// remove.
//
// The interceptor is asserted directly rather than over a socket: it *is* the
// distortion, and testing it in place keeps the shipped library free of the test
// backdoor that a server-side hook would require.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:test/test.dart';

// Prefixed: the CLI's entry point is also called `main`, and this file needs its
// own.
import '../bin/serve.dart' as cli;

void main() {
  group('argument parsing', () {
    test('defaults match the documented behaviour', () {
      final options = cli.Options.parse(const <String>[]);
      expect(options.port, 44777);
      // Off by default: the Flutter app owns the discovery file, so a dev
      // instance must not repoint the user's real host at itself.
      expect(options.publishDiscovery, isFalse);
      expect(options.fault, cli.FaultMode.none);
      expect(options.delayMs, 0);
      expect(options.requireNative, isFalse);
      expect(options.bindingPath, 'assets/binding.json');
      expect(options.help, isFalse);
    });

    test('native readiness is an explicit startup gate', () {
      expect(
        cli.Options.parse(const <String>['--require-native']).requireNative,
        isTrue,
      );
    });

    test('every fault mode is reachable by name', () {
      // A typo'd mode must not degrade into `none`; see the header comment.
      for (final mode in cli.FaultMode.values) {
        expect(
          cli.Options.parse(<String>['--fault=${mode.name}']).fault,
          mode,
          reason: mode.name,
        );
        expect(
          cli.Options.parse(<String>['--fault', mode.name]).fault,
          mode,
          reason: '${mode.name} (space form)',
        );
      }
    });

    test('an unknown fault mode is rejected, not ignored', () {
      expect(
        () => cli.Options.parse(const <String>['--fault=fail418']),
        throwsArgumentError,
      );
    });

    test('publish-discovery accepts both spellings and both forms', () {
      expect(
        cli.Options.parse(const <String>[
          '--publish-discovery=false',
        ]).publishDiscovery,
        isFalse,
      );
      expect(
        cli.Options.parse(const <String>[
          '--publish-discovery',
          'no',
        ]).publishDiscovery,
        isFalse,
      );
      expect(
        cli.Options.parse(const <String>[
          '--publish-discovery=1',
        ]).publishDiscovery,
        isTrue,
      );
      expect(
        () => cli.Options.parse(const <String>['--publish-discovery=maybe']),
        throwsArgumentError,
      );
    });

    test('numeric options reject junk and negatives', () {
      expect(cli.Options.parse(const <String>['--port', '44778']).port, 44778);
      expect(
        cli.Options.parse(const <String>['--delay-ms', '2000']).delayMs,
        2000,
      );
      expect(
        () => cli.Options.parse(const <String>['--port', 'abc']),
        throwsArgumentError,
      );
      expect(
        () => cli.Options.parse(const <String>['--delay-ms', '-5']),
        throwsArgumentError,
      );
    });

    test('a flag missing its value is an error, not a silent default', () {
      expect(
        () => cli.Options.parse(const <String>['--port']),
        throwsArgumentError,
      );
      expect(
        () => cli.Options.parse(const <String>['--binding']),
        throwsArgumentError,
      );
    });

    test('unknown options are rejected', () {
      expect(
        () => cli.Options.parse(const <String>['--nope']),
        throwsArgumentError,
      );
    });

    test('paths and keys are carried through', () {
      final options = cli.Options.parse(const <String>[
        '--binding',
        'x/binding.json',
        '--api-key',
        'sk-starry-explicit',
        '--discovery-file',
        'y/endpoint.json',
      ]);
      expect(options.bindingPath, 'x/binding.json');
      expect(options.apiKey, 'sk-starry-explicit');
      expect(options.discoveryPath, 'y/endpoint.json');
    });
  });

  group('fault injection', () {
    const truthful = InjectionHttpResponse(200, <String, dynamic>{
      'card': null,
      'entries': <dynamic>[],
    });

    test('the default run installs no interceptor at all', () {
      // Not merely "an interceptor that passes through": absent means the
      // production path cannot be distorted by a stray default.
      expect(cli.Options.parse(const <String>[]).buildInterceptor(), isNull);
    });

    test('each fault mode produces its documented status', () async {
      final expected = <cli.FaultMode, int>{
        cli.FaultMode.fail400: 400,
        cli.FaultMode.fail401: 401,
        cli.FaultMode.fail404: 404,
        cli.FaultMode.fail500: 500,
      };
      for (final entry in expected.entries) {
        final interceptor = cli.Options.parse(<String>[
          '--fault=${entry.key.name}',
        ]).buildInterceptor();
        final got = await interceptor!(truthful);
        expect(got!.statusCode, entry.value, reason: entry.key.name);
      }
    });

    test('malformed200 keeps the status but breaks the shape', () async {
      // This is the subtle one: a host that only checks the status would treat
      // it as an empty plan and inject nothing, silently.
      final interceptor = cli.Options.parse(const <String>[
        '--fault=malformed200',
      ]).buildInterceptor();
      final got = await interceptor!(truthful);
      expect(got!.statusCode, 200);
      expect(got.body.containsKey('entries'), isFalse);
    });

    test('a delay alone leaves the response truthful', () async {
      final interceptor = cli.Options.parse(const <String>[
        '--delay-ms',
        '30',
      ]).buildInterceptor();
      expect(interceptor, isNotNull);

      final started = DateTime.now();
      final got = await interceptor!(truthful);
      final elapsed = DateTime.now().difference(started);

      expect(elapsed.inMilliseconds, greaterThanOrEqualTo(25));
      expect(got!.statusCode, 200);
      expect(got.body['entries'], isEmpty);
    });

    test('delay and fault compose', () async {
      final interceptor = cli.Options.parse(const <String>[
        '--delay-ms',
        '20',
        '--fault=fail401',
      ]).buildInterceptor();
      final started = DateTime.now();
      final got = await interceptor!(truthful);
      expect(
        DateTime.now().difference(started).inMilliseconds,
        greaterThan(10),
      );
      expect(got!.statusCode, 401);
    });
  });

  group('discovery publication', () {
    late Directory temp;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('starry-cli-');
    });

    tearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    /// Runs the CLI in-process against a temporary binding file.
    ///
    /// The CLI blocks until a signal arrives, so it is started unawaited and the
    /// caller polls for its side effects.
    Future<void> runBriefly(List<String> args) async {
      final bindingPath = p.join(temp.path, 'binding.json');
      File(bindingPath).writeAsStringSync(
        jsonEncode(<String, dynamic>{'worldbooks': <dynamic>[]}),
      );
      unawaitedCliMain(<String>['--binding', bindingPath, ...args]);
      // Give the bind + publish a moment; the CLI is otherwise idle.
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }

    test('--publish-discovery=false leaves the real file untouched', () async {
      // The important guarantee: a test-port instance must never repoint hosts
      // at itself. Asserting on a temp path proves the flag is honoured; the
      // production file is never written because it is never named.
      final discoveryPath = p.join(temp.path, 'endpoint.json');
      await runBriefly(<String>[
        '--port',
        '0',
        '--publish-discovery=false',
        '--discovery-file',
        discoveryPath,
      ]);
      expect(File(discoveryPath).existsSync(), isFalse);
    });

    test('publishing is off unless asked for', () async {
      // The default carries the safety property, not just the explicit flag:
      // forgetting to pass anything must not publish.
      final discoveryPath = p.join(temp.path, 'default-endpoint.json');
      await runBriefly(<String>[
        '--port',
        '0',
        '--discovery-file',
        discoveryPath,
      ]);
      expect(File(discoveryPath).existsSync(), isFalse);
    });

    test('publishing writes port and key to the named file', () async {
      final discoveryPath = p.join(temp.path, 'endpoint.json');
      await runBriefly(<String>[
        '--port',
        '0',
        '--publish-discovery=true',
        '--api-key',
        'sk-starry-clitest',
        '--discovery-file',
        discoveryPath,
      ]);

      final file = File(discoveryPath);
      expect(file.existsSync(), isTrue);
      final decoded = jsonDecode(file.readAsStringSync()) as Map;
      expect(decoded['apiKey'], 'sk-starry-clitest');
      expect(decoded['port'], isA<int>());
      expect(decoded['port'], greaterThan(0));
    });

    test('a missing binding file exits with a diagnostic code', () async {
      final code = await cli.main(<String>[
        '--binding',
        p.join(temp.path, 'nope.json'),
        '--port',
        '0',
        '--publish-discovery=false',
      ]);
      expect(code, 66);
    });

    test(
      'an invalid binding file is distinguished from a missing one',
      () async {
        final bindingPath = p.join(temp.path, 'bad.json');
        File(bindingPath).writeAsStringSync('{not json');
        final code = await cli.main(<String>[
          '--binding',
          bindingPath,
          '--port',
          '0',
          '--publish-discovery=false',
        ]);
        expect(code, 65);
      },
    );

    test('--help exits successfully without binding a port', () async {
      expect(await cli.main(const <String>['--help']), 0);
    });

    test('a bad argument exits 64 rather than starting', () async {
      expect(await cli.main(const <String>['--fault=nonsense']), 64);
    });

    test('health reports the binding inventory, not zero', () async {
      // Regression: the library's fallback health source answers `ready` with
      // zero counts, so a carrier that forgot to pass its own would have hosts
      // render "connected, library empty" over a fully populated binding — and
      // tell the user to import assets they already have. Caught in smoke
      // testing precisely because nothing asserted it.
      final bindingPath = p.join(temp.path, 'stocked.json');
      File(bindingPath).writeAsStringSync(
        jsonEncode(<String, dynamic>{
          'cards': <dynamic>[
            <String, String>{'id': 'a', 'file': 'a.card.json'},
            <String, String>{'id': 'b', 'file': 'b.card.json'},
          ],
          'worldbooks': <dynamic>[
            <String, String>{'id': 'w', 'file': 'w.worldbook.json'},
          ],
        }),
      );

      unawaitedCliMain(<String>[
        '--binding',
        bindingPath,
        '--port',
        '44779',
        '--api-key',
        'sk-starry-healthtest',
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 400));

      final client = HttpClient();
      addTearDown(client.close);
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:44779/v1/health'),
      );
      request.headers.set('Authorization', 'Bearer sk-starry-healthtest');
      request.headers.set('X-Starry-Api-Version', '1');
      final response = await request.close();
      final body =
          jsonDecode(await response.transform(utf8.decoder).join()) as Map;

      expect(response.statusCode, 200);
      expect(body['status'], 'ready');
      expect((body['assets'] as Map)['characterCards'], 2);
      expect((body['assets'] as Map)['worldbooks'], 1);
    });
  });
}

/// Starts the CLI without awaiting it; it only returns on shutdown.
void unawaitedCliMain(List<String> args) {
  cli.main(args).ignore();
}
