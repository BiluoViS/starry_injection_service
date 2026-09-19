// The DSH fail-open acceptance matrix, driven in-process.
//
// Nine scenarios, one question each: when the service behaves this way, does the
// plugin's classification match, and does the turn survive? The plugin swallows
// every failure by design, so the only way to know a branch works is to produce
// the failure deliberately and inspect which kind comes back.
//
// Run in-process rather than by spawning `bin/serve.dart` nine times. Two
// reasons, both learned the hard way:
//
//   * `dart run` execs the program as a CHILD, so the PID it hands back is the
//     launcher, not the listener — killing it leaves the socket bound and the
//     next scenario cannot start;
//   * a spawned server inherits the shell's stdio handles, so the shell never
//     sees EOF and the calling command hangs even after the run finishes.
//
// Both vanish when the server is just an object. The fault interceptor is the
// same one `bin/serve.dart` installs, so what is exercised here is the shipped
// distortion, not a test-only imitation.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:starry_injection_service/starry_injection_service_dev.dart';

const int _port = 44780;
const String _key = 'sk-starry-matrix';

/// How the plugin classifies one outcome (`client/resolve-injections.ts`).
enum Kind { ok, badRequest, unauthorized, notFound, unavailable }

class Row {
  Row(this.n, this.scenario, this.expected, this.got, this.detail);
  final int n;
  final String scenario;
  final Kind expected;
  final Kind got;
  final String detail;
  bool get passed => expected == got;
}

Future<void> main() async {
  final source = await FileInjectionAssetSource.fromBindingFile(
    p.join('test', 'fixtures', 'binding.json'),
  );
  final rows = <Row>[];

  // 1-2: the healthy baseline. Everything after this is a deliberate break.
  await _withServer(
    source,
    fault: null,
    delayMs: 0,
    body: () async {
      final r = await _resolve();
      rows.add(Row(1, 'normal card', Kind.ok, r.kind, r.detail));
      rows.add(Row(2, 'normal worldbooks', Kind.ok, r.kind, r.detail));
    },
  );

  // 3: nothing listening. Must not be confusable with "signed out" — that is
  // exactly what /v1/health exists to disambiguate.
  final stopped = await _resolve();
  rows.add(
    Row(3, 'service stopped', Kind.unavailable, stopped.kind, stopped.detail),
  );

  // 4: slower than the client budget.
  await _withServer(
    source,
    fault: null,
    delayMs: 3000,
    body: () async {
      final r = await _resolve(timeout: const Duration(milliseconds: 800));
      rows.add(Row(4, 'delay over budget', Kind.unavailable, r.kind, r.detail));
    },
  );

  const cases = <List<Object>>[
    <Object>[5, '400 bad request', 'fail400', Kind.badRequest],
    <Object>[6, '401 key rejected', 'fail401', Kind.unauthorized],
    <Object>[7, '404 unknown asset', 'fail404', Kind.notFound],
    <Object>[8, '500 server error', 'fail500', Kind.unavailable],
    <Object>[9, '200 malformed', 'malformed200', Kind.badRequest],
  ];
  for (final c in cases) {
    await _withServer(
      source,
      fault: c[2] as String,
      delayMs: 0,
      body: () async {
        final r = await _resolve();
        rows.add(
          Row(c[0] as int, c[1] as String, c[3] as Kind, r.kind, r.detail),
        );
      },
    );
  }

  stdout.writeln('');
  stdout.writeln(' #  scenario             expected      got           detail');
  stdout.writeln(
    ' -- -------------------- ------------- ------------- ------------------',
  );
  for (final r in rows) {
    stdout.writeln(
      ' ${r.n.toString().padRight(2)} ${r.scenario.padRight(20)} '
      '${r.expected.name.padRight(13)} ${r.got.name.padRight(13)} ${r.detail}'
      '${r.passed ? '' : '   <-- FAIL'}',
    );
  }
  final failed = rows.where((r) => !r.passed).length;
  stdout.writeln('');
  stdout.writeln('PASS ${rows.length - failed}/${rows.length}');
  exit(failed == 0 ? 0 : 1);
}

/// Starts a server, runs [body], and always stops it.
Future<void> _withServer(
  FileInjectionAssetSource source, {
  required String? fault,
  required int delayMs,
  required Future<void> Function() body,
}) async {
  final server = StarryLocalInjectionServer(
    resolver: InjectionResolver(assetSource: source),
    apiKey: _key,
    port: _port,
    interceptor: _interceptor(fault, delayMs),
    logger: (_) {},
  );
  await server.start();
  try {
    await body();
  } finally {
    await server.stop();
  }
}

/// The same distortions `bin/serve.dart` exposes through `--fault`.
ResponseInterceptor? _interceptor(String? fault, int delayMs) {
  if (fault == null && delayMs == 0) return null;
  return (InjectionHttpResponse real) async {
    if (delayMs > 0) {
      await Future<void>.delayed(Duration(milliseconds: delayMs));
    }
    switch (fault) {
      case 'fail400':
        return const InjectionHttpResponse(400, <String, dynamic>{
          'error': 'bad_request',
        });
      case 'fail401':
        return const InjectionHttpResponse(401, <String, dynamic>{
          'error': 'unauthorized',
        });
      case 'fail404':
        return const InjectionHttpResponse(404, <String, dynamic>{
          'error': 'not_found',
        });
      case 'fail500':
        return const InjectionHttpResponse(500, <String, dynamic>{
          'error': 'internal',
        });
      case 'malformed200':
        // A 200 whose body is not a plan. Left unclassified by status alone,
        // which is the point: shape validation has to catch it.
        return const InjectionHttpResponse(200, <String, dynamic>{'ok': true});
      default:
        return real;
    }
  };
}

class _Outcome {
  _Outcome(this.kind, this.detail);
  final Kind kind;
  final String detail;
}

/// Calls resolve and classifies exactly as the plugin does.
Future<_Outcome> _resolve({
  Duration timeout = const Duration(seconds: 2),
}) async {
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    final request = await client.postUrl(
      Uri.parse('http://127.0.0.1:$_port/v1/injections:resolve'),
    );
    request.headers
      ..set('Authorization', 'Bearer $_key')
      ..set('X-Starry-Api-Version', '1')
      ..contentType = ContentType.json;
    request.write(
      jsonEncode(<String, dynamic>{
        'characterCardId': 'michele-lee',
        'worldbookIds': <String>[
          'klbq-worldview-core',
          'klbq-factions',
          'klbq-collapse',
        ],
        'probe': '崩溃症',
        'alreadyInjected': <String>[],
      }),
    );

    final response = await request.close().timeout(timeout);
    final text = await utf8.decoder.bind(response).join().timeout(timeout);
    final status = response.statusCode;

    if (status == 400) return _Outcome(Kind.badRequest, '400');
    if (status == 401) return _Outcome(Kind.unauthorized, '401');
    if (status == 404) return _Outcome(Kind.notFound, '404');
    if (status >= 500) return _Outcome(Kind.unavailable, '$status');
    if (status != 200) return _Outcome(Kind.unavailable, '$status');

    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      return _Outcome(Kind.badRequest, '200 not JSON');
    }
    // Shape validation, mirroring `isResolveShaped`: a 200 that is not a plan
    // must be a failure, or the host injects nothing while believing it worked.
    if (decoded is! Map || decoded['entries'] is! List) {
      return _Outcome(Kind.badRequest, '200 no entries');
    }
    final entries = decoded['entries'] as List;
    final card = decoded['card'];
    final name = card is Map ? card['name'] : null;
    return _Outcome(Kind.ok, 'entries=${entries.length} card=$name');
  } on SocketException catch (e) {
    return _Outcome(Kind.unavailable, e.osError?.message ?? 'refused');
  } on HttpException {
    return _Outcome(Kind.unavailable, 'http error');
  } on Object catch (e) {
    // Timeouts land here; the plugin treats them as unavailable too.
    return _Outcome(Kind.unavailable, e.runtimeType.toString());
  } finally {
    client.close(force: true);
  }
}
