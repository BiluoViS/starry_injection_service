// Native compiler binding contract: readiness, metadata identity, error
// envelopes and repeated-call memory ownership.
//
// The real-library cases run only when STARRY_PROMPT_COMPILER_LIB points at a
// built library; the missing-library startup gate runs in a child process so it
// is independent of the parent's environment and the cached singleton.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:test/test.dart';

void main() {
  final library = Platform.environment['STARRY_PROMPT_COMPILER_LIB'];
  final hasLibrary = library != null && library.trim().isNotEmpty;

  group('native compiler binding', () {
    test('paired readiness alone requires the additive compile export', () {
      expect(
        promptCompilerFfiRequiredSymbols,
        isNot(contains(promptCompilerFfiFixedEditionSymbol)),
      );
      expect(
        promptCompilerFfiFixedEditionSymbols,
        containsAll([
          ...promptCompilerFfiRequiredSymbols,
          'starry_prompt_compiler_compile_fixed_edition',
        ]),
      );
    });

    test(
      'fixed readiness distinguishes a compatible legacy service library',
      () {
        final compiler = PromptCompilerFfi.instance();
        compiler.ensureReady();
        if (Platform.environment['STARRY_TEST_LEGACY_COMPILER'] == '1') {
          expect(
            () => compiler.ensureReady(fixedEdition: true),
            throwsA(
              isA<PromptCompilerFfiException>().having(
                (error) => error.code,
                'code',
                'native_unavailable',
              ),
            ),
          );
          compiler.ensureReady();
        } else {
          compiler.ensureReady(fixedEdition: true);
        }
      },
      skip: hasLibrary ? false : 'STARRY_PROMPT_COMPILER_LIB is not set',
    );
    test(
      'reads metadata and validates the pinned ABI and schema',
      () {
        final compiler = PromptCompilerFfi.instance();
        compiler.ensureReady();
        final metadata = compiler.metadata();
        expect(metadata['ffi_abi_version'], promptCompilerFfiAbiVersion);
        expect(metadata['schema_digest'], promptCompilerFfiSchemaDigest);
        expect(metadata['core_build_id'], compiler.buildId());
        expect((metadata['core_build_id'] as String).length, 16);
      },
      skip: hasLibrary ? false : 'STARRY_PROMPT_COMPILER_LIB is not set',
    );

    test(
      'rejects a mismatched expected core build id',
      () {
        expect(
          () => PromptCompilerFfi.instance().ensureReady(
            expectedBuildId: '0000000000000000',
          ),
          throwsA(
            isA<PromptCompilerFfiException>().having(
              (error) => error.code,
              'code',
              'native_unavailable',
            ),
          ),
        );
      },
      skip: hasLibrary ? false : 'STARRY_PROMPT_COMPILER_LIB is not set',
    );

    test(
      'returns structured errors and survives repeated calls',
      () {
        final compiler = PromptCompilerFfi.instance();
        for (var index = 0; index < 64; index++) {
          expect(
            () => compiler.callAny(
              'starry_prompt_compiler_match',
              <String, dynamic>{'not': 'a match request'},
            ),
            throwsA(
              isA<PromptCompilerFfiException>().having(
                (error) => error.code,
                'code',
                'invalid_input',
              ),
            ),
          );
        }
        final expanded = compiler.call(
          'starry_prompt_compiler_expand_macros',
          <String, dynamic>{
            'texts': <String>['hello {{user}}'],
            'environment': <String, String>{},
            'context': <String, String>{'user_name': 'Ada'},
          },
        );
        expect(expanded['texts'], ['hello Ada']);
      },
      skip: hasLibrary ? false : 'STARRY_PROMPT_COMPILER_LIB is not set',
    );
  });

  group('missing native library', () {
    test(
      'require-native startup exits with the native diagnostic',
      () async {
        final temp = Directory.systemTemp.createTempSync('starry-ffi-missing-');
        addTearDown(() {
          if (temp.existsSync()) temp.deleteSync(recursive: true);
        });
        final binding = File(p.join(temp.path, 'binding.json'))
          ..writeAsStringSync(
            jsonEncode(<String, Object>{'worldbooks': <Object>[]}),
          );
        final result = await Process.run(
          Platform.resolvedExecutable,
          <String>[
            'bin/serve.dart',
            '--require-native',
            '--binding',
            binding.path,
            '--port',
            '0',
            '--publish-discovery=false',
          ],
          workingDirectory: Directory.current.path,
          environment: <String, String>{
            if (Platform.environment['SystemRoot'] case final root?)
              'SystemRoot': root,
            if (Platform.environment['WINDIR'] case final root?) 'WINDIR': root,
            'STARRY_PROMPT_COMPILER_LIB': p.join(
              temp.path,
              'missing-compiler-library',
            ),
          },
          includeParentEnvironment: false,
        );
        expect(
          result.exitCode,
          70,
          reason: '${result.stdout}\n${result.stderr}',
        );
        expect(
          result.stderr,
          contains('native compiler unavailable: native_unavailable'),
        );
      },
      skip: Platform.isWindows || Platform.isLinux ? false : 'POSIX layout',
    );
  });
}
