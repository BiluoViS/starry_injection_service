import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:test/test.dart';

void main() {
  test('failed release binding permanently disables diagnostic lookup', () {
    final unavailable = isA<PromptCompilerFfiException>().having(
      (e) => e.code,
      'code',
      'native_unavailable',
    );
    // The non-absolute input must fail before the platform loader is called.
    expect(
      () => PromptCompilerFfi.bindVerifiedRelease(
        absolutePath: 'relative-compiler',
        expectedBuildId: '0123456789abcdef',
      ),
      throwsA(unavailable),
    );
    expect(
      PromptCompilerFfi.instance,
      throwsA(
        unavailable.having(
          (e) => e.message,
          'message',
          'Release compiler binding failed.',
        ),
      ),
    );
  });
}
