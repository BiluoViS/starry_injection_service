/// Expected FFI contract pinned by this service build.
const String promptCompilerFfiAbiVersion = '1';

/// Schema digest carried by the native compiler metadata envelope.
const String promptCompilerFfiSchemaDigest = 'starry-prompt-compiler-ffi-v1';

/// Exports the service calls on native paths.
const List<String> promptCompilerFfiRequiredSymbols = <String>[
  'starry_prompt_compiler_build_id',
  'starry_prompt_compiler_metadata',
  'starry_prompt_compiler_match',
  'starry_prompt_compiler_admit_flat',
  'starry_prompt_compiler_expand_macros',
  'starry_prompt_compiler_apply_regex',
  'starry_prompt_compiler_free',
];

/// Additive capability of a paired Workspace Host, not an ordinary service
/// dependency. ABI v1 alone does not imply support for this operation.
const String promptCompilerFfiFixedEditionSymbol =
    'starry_prompt_compiler_compile_fixed_edition';
const List<String> promptCompilerFfiFixedEditionSymbols = <String>[
  ...promptCompilerFfiRequiredSymbols,
  promptCompilerFfiFixedEditionSymbol,
];
