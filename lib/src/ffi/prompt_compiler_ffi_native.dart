import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'prompt_compiler_ffi_contract.dart';

export 'prompt_compiler_ffi_contract.dart';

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

  static bool _releaseBindingRequested = false;
  String? _releaseBuildId;

  /// Only the release host calls this after independently validating the
  /// installed library's path, architecture and bytes. Never fall back to
  /// environment lookup after a failed binding or a pre-existing instance.
  static PromptCompilerFfi bindVerifiedRelease({
    required String absolutePath,
    required String expectedBuildId,
  }) {
    if (_releaseBindingRequested || _instance != null) {
      throw const PromptCompilerFfiException(
        'native_unavailable',
        'Compiler binding was already initialized.',
      );
    }
    _releaseBindingRequested = true;
    try {
      if (!p.isAbsolute(absolutePath) ||
          !RegExp(r'^[0-9a-f]{16}$').hasMatch(expectedBuildId)) {
        throw const FormatException('Invalid release identity');
      }
      final binding = PromptCompilerFfi._(DynamicLibrary.open(absolutePath))
        .._releaseBuildId = expectedBuildId
        ..ensureReady(fixedEdition: true);
      return _instance = binding;
    } on Object {
      throw const PromptCompilerFfiException(
        'native_unavailable',
        'The verified compiler is unavailable.',
      );
    }
  }

  static PromptCompilerFfi instance() {
    if (_instance != null) return _instance!;
    // Each AOT isolate has its own statics. A second isolate must not
    // silently fall back to the development search path in a pinned build.
    if (_releaseBindingRequested ||
        const bool.hasEnvironment(
          'STARRY_WORKSPACE_COMPILER_FFI_MANIFEST_SHA256',
        )) {
      throw const PromptCompilerFfiException(
        'native_unavailable',
        'Release compiler binding failed.',
      );
    }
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
      final Object? value;
      try {
        value = jsonDecode(pointer.toDartString());
      } on FormatException {
        throw const PromptCompilerFfiException(
          'invalid_response',
          'Native compiler metadata is not JSON.',
        );
      }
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

  void ensureReady({String? expectedBuildId, bool fixedEdition = false}) {
    try {
      final requiredSymbols = fixedEdition
          ? promptCompilerFfiFixedEditionSymbols
          : promptCompilerFfiRequiredSymbols;
      for (final symbol in requiredSymbols) {
        if (!_library.providesSymbol(symbol)) {
          throw const PromptCompilerFfiException(
            'native_unavailable',
            'Native compiler is missing a required export.',
          );
        }
      }
      final value = metadata();
      if (value['ffi_abi_version'] != promptCompilerFfiAbiVersion ||
          value['schema_digest'] != promptCompilerFfiSchemaDigest ||
          value['core_build_id'] is! String ||
          (value['core_build_id'] as String).isEmpty) {
        throw const PromptCompilerFfiException(
          'native_unavailable',
          'Native compiler metadata is incompatible.',
        );
      }
      if (value['core_build_id'] != buildId()) {
        throw const PromptCompilerFfiException(
          'native_unavailable',
          'Native compiler identity exports disagree.',
        );
      }
      final expected =
          _releaseBuildId ??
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
    } on PromptCompilerFfiException {
      rethrow;
    } on Object {
      throw const PromptCompilerFfiException(
        'native_unavailable',
        'Native compiler metadata is unavailable.',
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
    final Pointer<Utf8> Function(Pointer<Utf8>) function;
    try {
      function = _library
          .lookupFunction<
            Pointer<Utf8> Function(Pointer<Utf8>),
            Pointer<Utf8> Function(Pointer<Utf8>)
          >(functionName);
    } on Object {
      throw const PromptCompilerFfiException(
        'native_unavailable',
        'Native compiler export is unavailable.',
      );
    }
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
        final Object? response;
        try {
          response = jsonDecode(responsePointer.toDartString());
        } on FormatException {
          throw const PromptCompilerFfiException(
            'invalid_response',
            'native compiler returned invalid JSON',
          );
        }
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
