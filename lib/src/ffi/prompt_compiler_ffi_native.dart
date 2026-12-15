import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Thrown when the native compiler library cannot be loaded or returns an error.
class PromptCompilerFfiException implements Exception {
  const PromptCompilerFfiException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'PromptCompilerFfiException($code): $message';
}

/// Thin `dart:ffi` binding to `starry_prompt_compiler_ffi`.
///
/// All requests and responses are JSON envelopes. HTTP, asset codecs and
/// response shaping stay in Dart; matching, compilation and admission are Rust.
class PromptCompilerFfi {
  PromptCompilerFfi._(this._library);

  static PromptCompilerFfi? _instance;

  static PromptCompilerFfi instance() {
    if (_instance != null) return _instance!;
    try {
      return _instance = PromptCompilerFfi._(_openLibrary());
    } on Object catch (error) {
      throw PromptCompilerFfiException(
        'native_unavailable',
        'The local Rust prompt compiler could not be loaded (${error.runtimeType}).',
      );
    }
  }

  final DynamicLibrary _library;

  static DynamicLibrary _openLibrary() {
    final override = Platform.environment['STARRY_PROMPT_COMPILER_LIB'];
    if (override != null && override.trim().isNotEmpty) {
      return DynamicLibrary.open(override);
    }
    final name = switch (Platform.operatingSystem) {
      'windows' => 'starry_prompt_compiler_ffi.dll',
      'macos' => 'libstarry_prompt_compiler_ffi.dylib',
      _ => 'libstarry_prompt_compiler_ffi.so',
    };
    return DynamicLibrary.open(name);
  }

  String buildId() {
    final function = _library
        .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
          'starry_prompt_compiler_build_id',
        );
    final pointer = function();
    if (pointer.address == 0) {
      throw const PromptCompilerFfiException(
        'native_unavailable',
        'The native compiler returned no build id.',
      );
    }
    try {
      return pointer.toDartString();
    } finally {
      _free(pointer);
    }
  }

  Map<String, dynamic> metadata() {
    final function = _library
        .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
          'starry_prompt_compiler_metadata',
        );
    final pointer = function();
    if (pointer.address == 0) {
      throw const PromptCompilerFfiException(
        'native_unavailable',
        'The native compiler returned no metadata.',
      );
    }
    try {
      final value = jsonDecode(pointer.toDartString());
      if (value is! Map<String, dynamic>) {
        throw const PromptCompilerFfiException(
          'invalid_response',
          'Native compiler metadata is not an object.',
        );
      }
      return value;
    } finally {
      _free(pointer);
    }
  }

  void ensureReady({String? expectedBuildId}) {
    final value = metadata();
    if (value['ffi_abi_version'] != '1' ||
        value['schema_digest'] != 'starry-prompt-compiler-ffi-v1' ||
        value['core_build_id'] is! String ||
        (value['core_build_id'] as String).isEmpty) {
      throw const PromptCompilerFfiException(
        'native_unavailable',
        'Native compiler metadata is incompatible.',
      );
    }
    final expected =
        expectedBuildId ??
        Platform.environment['STARRY_PROMPT_COMPILER_EXPECTED_BUILD_ID'];
    if (expected != null &&
        expected.trim().isNotEmpty &&
        value['core_build_id'] != expected.trim()) {
      throw const PromptCompilerFfiException(
        'native_unavailable',
        'Native compiler build does not match the service.',
      );
    }
  }

  Map<String, dynamic> call(String functionName, Object request) {
    final result = callAny(functionName, request);
    if (result is! Map<String, dynamic>) {
      throw const PromptCompilerFfiException(
        'invalid_response',
        'native compiler result is not an object',
      );
    }
    return result;
  }

  /// Same envelope handling as [call], but returns array results too.
  ///
  /// `starry_prompt_compiler_match` returns a JSON array; compile/prepare/admit
  /// return objects. Keeping one envelope avoids a second native ABI.
  Object? callAny(String functionName, Object request) {
    final function = _library
        .lookupFunction<
          Pointer<Utf8> Function(Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Utf8>)
        >(functionName);
    final requestPointer = jsonEncode(request).toNativeUtf8();
    try {
      final responsePointer = function(requestPointer);
      if (responsePointer.address == 0) {
        throw const PromptCompilerFfiException(
          'native_unavailable',
          'Native compiler returned no response.',
        );
      }
      try {
        final response = jsonDecode(responsePointer.toDartString());
        if (response is! Map<String, dynamic>) {
          throw const PromptCompilerFfiException(
            'invalid_response',
            'native compiler returned a non-object response',
          );
        }
        if (response['ok'] != true) {
          final error = response['error'];
          throw PromptCompilerFfiException(
            error is Map ? '${error['code']}' : 'unknown',
            error is Map ? '${error['message']}' : 'native compiler failed',
          );
        }
        return response['result'];
      } finally {
        _free(responsePointer);
      }
    } finally {
      malloc.free(requestPointer);
    }
  }

  void _free(Pointer<Utf8> pointer) {
    final free = _library
        .lookupFunction<
          Void Function(Pointer<Utf8>),
          void Function(Pointer<Utf8>)
        >('starry_prompt_compiler_free');
    free(pointer);
  }
}
