import 'dart:io';

import 'package:starry_character_card_codec/starry_character_card_codec.dart';
import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:starry_injection_service/starry_injection_service_dev.dart';
import 'package:test/test.dart';

/// Builds a binding file and returns a resolver over it.
Future<InjectionResolver> _resolverFor(
  Directory dir,
  String label,
  String bindingJson, {
  CardParseService? parser,
}) async {
  final file = File('${dir.path}/binding_$label.json');
  await file.writeAsString(bindingJson);
  final source = await FileInjectionAssetSource.fromBindingFile(
    file.path,
    parser: parser,
  );
  return InjectionResolver(assetSource: source);
}

/// Synthetic parser that throws a `FormatException` embedding the raw file
/// contents in `FormatException.source`, guaranteeing `error.toString()` leaks
/// file prose regardless of Dart SDK / codec error wording changes.
class _SourceLeakingCardParseService extends CardParseService {
  @override
  Future<ParsedCharacterPackage> parseCharacterFile(String filePath) async {
    final source = await File(filePath).readAsString();
    throw FormatException('Unexpected end of input', source, source.length - 1);
  }
}

String _escape(String path) => path.replaceAll(r'\', r'\\');

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('starry_diag');
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  group('resolve diagnostics', () {
    test('no binding is distinguishable from resolved-but-empty', () async {
      // These two used to produce byte-identical bodies, so a host could not
      // tell "never configured" from "configured and nothing matched". The
      // first belongs in a diagnostics row; the second is normal operation.
      final card = File('${dir.path}/card.json');
      await card.writeAsString(
        '{"name":"Ann","description":"a quiet archivist"}',
      );

      final unbound = await _resolverFor(
        dir,
        'none',
        '{"cards":[],"worldbooks":[]}',
      );
      final nothingBound = await handleResolve(<String, dynamic>{
        'probe': 'hello',
      }, unbound);

      final bound = await _resolverFor(
        dir,
        'card',
        '{"cards":[{"id":"c1","file":"${_escape(card.path)}"}],"worldbooks":[]}',
      );
      final boundNoMatch = await handleResolve(<String, dynamic>{
        'characterCardId': 'c1',
        'probe': 'hello',
      }, bound);

      expect(nothingBound.statusCode, 200);
      expect(boundNoMatch.statusCode, 200);
      expect(nothingBound.body['outcome'], 'noBinding');
      expect(boundNoMatch.body['outcome'], 'resolved');
      expect(
        nothingBound.body['outcome'],
        isNot(boundNoMatch.body['outcome']),
        reason: 'the two 200s must not be indistinguishable',
      );
      // Both have no entries, which is why `outcome` is the only signal.
      expect(nothingBound.body['entries'], isEmpty);
      expect(boundNoMatch.body['entries'], isEmpty);
    });

    test(
      'an unbound id reports the binding table, not the filesystem',
      () async {
        final resolver = await _resolverFor(
          dir,
          'ghost',
          '{"cards":[],"worldbooks":[]}',
        );
        final response = await handleResolve(<String, dynamic>{
          'characterCardId': 'ghost',
          'probe': 'hi',
        }, resolver);

        expect(response.statusCode, 404);
        expect(response.body['error'], 'not_found');
        expect(response.body['assetId'], 'ghost');
        expect(response.body['assetKind'], 'characterCard');
      },
    );

    test('a missing file is not reported as an unknown id', () async {
      // The binding declares the id, so telling the user the card is unknown
      // would send them to the wrong place: the row is fine, the file is gone.
      final resolver = await _resolverFor(
        dir,
        'gone',
        '{"cards":[{"id":"c1","file":"absent.json"}],"worldbooks":[]}',
      );
      final response = await handleResolve(<String, dynamic>{
        'characterCardId': 'c1',
        'probe': 'hi',
      }, resolver);

      expect(response.statusCode, 404);
      expect(response.body['error'], 'asset_file_missing');
      expect(response.body['error'], isNot('not_found'));
      expect(response.body['message'], contains('missing'));
      // The path is worth reporting here: it is what the user has to go look at.
      expect(response.body['message'], contains('absent.json'));
    });

    test('an undecodable asset is neither a 404 nor a 500', () async {
      // The observed defect this fixes: a corrupt card surfaced as
      // `unknown characterCard`, which reads as "it was deleted", while an
      // untyped FormatException would have reached the carrier as a 500,
      // reading as "the service is broken". The asset exists and the service
      // is fine; one file is not.
      final broken = File('${dir.path}/broken.card.json');
      await broken.writeAsString('{ this is not valid json ');

      final resolver = await _resolverFor(
        dir,
        'broken',
        '{"cards":[{"id":"c1","file":"${_escape(broken.path)}"}],"worldbooks":[]}',
      );
      final response = await handleResolve(<String, dynamic>{
        'characterCardId': 'c1',
        'probe': 'hi',
      }, resolver);

      expect(response.statusCode, 422);
      expect(response.statusCode, isNot(404));
      expect(response.statusCode, isNot(500));
      expect(response.body['error'], 'asset_undecodable');
      expect(response.body['message'], contains('could not be decoded'));
      expect(response.body['assetId'], 'c1');
    });

    test(
      'a corrupt worldbook is reported as the worldbook, not the card',
      () async {
        final card = File('${dir.path}/ok.card.json');
        await card.writeAsString('{"name":"Ann","description":"fine"}');
        final broken = File('${dir.path}/broken.book.json');
        await broken.writeAsString('not json at all');

        final resolver = await _resolverFor(
          dir,
          'badbook',
          '{"cards":[{"id":"c1","file":"${_escape(card.path)}"}],'
              '"worldbooks":[{"id":"w1","file":"${_escape(broken.path)}"}]}',
        );
        final response = await handleResolve(<String, dynamic>{
          'characterCardId': 'c1',
          'worldbookIds': <String>['w1'],
          'probe': 'hi',
        }, resolver);

        expect(response.statusCode, 422);
        expect(response.body['assetKind'], 'worldbook');
        expect(response.body['assetId'], 'w1');
      },
    );

    test('the four outcomes produce four distinct signals', () async {
      // The point of the task: none of these may collapse into another.
      final good = File('${dir.path}/good.json');
      await good.writeAsString('{"name":"Ann","description":"fine"}');
      final broken = File('${dir.path}/bad.json');
      await broken.writeAsString('{{{');

      final signals = <String>{};

      final none = await handleResolve(<String, dynamic>{
        'probe': 'hi',
      }, await _resolverFor(dir, 'q1', '{"cards":[],"worldbooks":[]}'));
      signals.add('${none.statusCode}:${none.body['outcome']}');

      final unbound = await handleResolve(<String, dynamic>{
        'characterCardId': 'x',
        'probe': 'hi',
      }, await _resolverFor(dir, 'q2', '{"cards":[],"worldbooks":[]}'));
      signals.add('${unbound.statusCode}:${unbound.body['error']}');

      final missing = await handleResolve(
        <String, dynamic>{'characterCardId': 'c1', 'probe': 'hi'},
        await _resolverFor(
          dir,
          'q3',
          '{"cards":[{"id":"c1","file":"nope.json"}],"worldbooks":[]}',
        ),
      );
      signals.add('${missing.statusCode}:${missing.body['error']}');

      final undecodable = await handleResolve(
        <String, dynamic>{'characterCardId': 'c1', 'probe': 'hi'},
        await _resolverFor(
          dir,
          'q4',
          '{"cards":[{"id":"c1","file":"${_escape(broken.path)}"}],'
              '"worldbooks":[]}',
        ),
      );
      signals.add('${undecodable.statusCode}:${undecodable.body['error']}');

      expect(
        signals,
        hasLength(4),
        reason: 'each outcome needs its own observable signal, got $signals',
      );
    });

    test('a decode detail is reported without leaking file contents', () async {
      // Not a theoretical concern. Dart's FormatException.toString() appends a
      // SNIPPET OF THE SOURCE TEXT when `source` is attached, so handing the
      // raw exception to the host would publish part of the file -- which for
      // a character card is the user's own prose.
      const secret = 'CONFIDENTIAL-DRAFT-TEXT';
      final broken = File('${dir.path}/secret.card.json');
      await broken.writeAsString('{"name":"Ann","description":"$secret" ');

      void assertRedacted422(InjectionHttpResponse response) {
        expect(response.statusCode, 422);
        final message = response.body['message'] as String;

        // Whole-body check, not just the message: no field may carry the text.
        expect(response.body.toString(), isNot(contains(secret)));

        // And nothing from the file's payload at all -- checking one keyword
        // would pass for a detail that happened to cut the secret off mid-line.
        expect(message, isNot(contains('description')));
        expect(message, isNot(contains('Ann')));
        expect(message, isNot(contains('{')));

        // Single line and bounded, so it stays usable in a per-row diagnostic.
        expect(message.contains('\n'), isFalse);
        expect(message.contains('\r'), isFalse);
        expect(message.length, lessThan(260));
      }

      // 1) Controlled synthetic exception: guarantees the raw FormatException
      //    really carries the sensitive file text in `toString()` independent
      //    of Dart SDK / codec wording, proving FileInjectionAssetSource strips
      //    the source snippet and preserves only the safe complaint.
      final leakingParser = _SourceLeakingCardParseService();
      Object? raw;
      try {
        await leakingParser.parseCharacterFile(broken.path);
      } on Object catch (error) {
        raw = error;
      }
      expect(
        raw.toString(),
        contains(secret),
        reason:
            'premise: the synthetic decoder error leaks file text in toString()',
      );

      final syntheticResponse = await handleResolve(
        <String, dynamic>{'characterCardId': 'c1', 'probe': 'hi'},
        await _resolverFor(
          dir,
          'leak_synthetic',
          '{"cards":[{"id":"c1","file":"${_escape(broken.path)}"}],'
              '"worldbooks":[]}',
          parser: leakingParser,
        ),
      );
      assertRedacted422(syntheticResponse);
      expect(
        syntheticResponse.body['message'] as String,
        contains('Unexpected end of input'),
      );

      // 2) Real CardParseService path on the same malformed file: must still
      //    return a clean 422 diagnostic without leaking file contents.
      final realResponse = await handleResolve(
        <String, dynamic>{'characterCardId': 'c1', 'probe': 'hi'},
        await _resolverFor(
          dir,
          'leak_real',
          '{"cards":[{"id":"c1","file":"${_escape(broken.path)}"}],'
              '"worldbooks":[]}',
        ),
      );
      assertRedacted422(realResponse);
    });

    test('a long decoder complaint is truncated', () async {
      // A detail is a diagnostic row, not a log dump; an unbounded one would
      // also widen the leak surface.
      final broken = File('${dir.path}/long.card.json');
      await broken.writeAsString('{"name":"${'x' * 5000}');

      final response = await handleResolve(
        <String, dynamic>{'characterCardId': 'c1', 'probe': 'hi'},
        await _resolverFor(
          dir,
          'long',
          '{"cards":[{"id":"c1","file":"${_escape(broken.path)}"}],'
              '"worldbooks":[]}',
        ),
      );

      expect(response.statusCode, 422);
      final message = response.body['message'] as String;
      expect(message.length, lessThan(260));
      expect(message, isNot(contains('xxxxxxxxxxxxxxxxxxxx')));
    });

    test('a fixed file resolves on the next call', () async {
      // A diagnostic must not be sticky: the cache is keyed on mtime and size,
      // so repairing the file has to be enough.
      final asset = File('${dir.path}/fixable.card.json');
      await asset.writeAsString('{ broken ');
      final resolver = await _resolverFor(
        dir,
        'fix',
        '{"cards":[{"id":"c1","file":"${_escape(asset.path)}"}],'
            '"worldbooks":[]}',
      );

      final before = await handleResolve(<String, dynamic>{
        'characterCardId': 'c1',
        'probe': 'hi',
      }, resolver);
      expect(before.statusCode, 422);

      await asset.writeAsString('{"name":"Ann","description":"repaired"}');
      final after = await handleResolve(<String, dynamic>{
        'characterCardId': 'c1',
        'probe': 'hi',
      }, resolver);

      expect(after.statusCode, 200);
      expect((after.body['card'] as Map?)?['name'], 'Ann');
    });
  });
}
