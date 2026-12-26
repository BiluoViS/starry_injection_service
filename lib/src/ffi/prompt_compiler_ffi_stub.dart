export 'prompt_compiler_ffi_contract.dart';

/// Thrown when the native compiler library cannot be used on this platform.
class PromptCompilerFfiException implements Exception {
  const PromptCompilerFfiException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'PromptCompilerFfiException($code): $message';
}

/// Web does not host the local Rust compiler service.
///
/// This implementation keeps shared service APIs compilable while preserving
/// the native compiler as the only implementation of matching and admission.
class PromptCompilerFfi {
  PromptCompilerFfi._();

  static final PromptCompilerFfi _instance = PromptCompilerFfi._();

  static PromptCompilerFfi instance() => _instance;

  static PromptCompilerFfi bindVerifiedRelease({
    required String absolutePath,
    required String expectedBuildId,
  }) => _instance._unsupported();

  String buildId() => _unsupported();

  Map<String, dynamic> metadata() => _unsupported();

  void ensureReady({String? expectedBuildId, bool fixedEdition = false}) =>
      _unsupported();

  Map<String, dynamic> call(String functionName, Object request) =>
      _unsupported();

  Object? callAny(String functionName, Object request) => _unsupported();

  Never _unsupported() => throw const PromptCompilerFfiException(
    'unsupported_platform',
    'The local Rust prompt compiler is unavailable on Web.',
  );
}
