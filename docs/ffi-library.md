# FFI 动态库部署

`starry_injection_service` 通过 `dart:ffi` 加载 Rust 编译器。服务本身不打包
`.dll` / `.so` / `.dylib`，部署时必须单独提供并保证版本匹配。

## 构件

| 平台 | 文件 | 默认名 |
|---|---|---|
| Windows | `starry_prompt_compiler_ffi.dll` | `starry_prompt_compiler_ffi.dll` |
| Linux | `libstarry_prompt_compiler_ffi.so` | `libstarry_prompt_compiler_ffi.so` |
| macOS | `libstarry_prompt_compiler_ffi.dylib` | `libstarry_prompt_compiler_ffi.dylib` |

构建：

```sh
cargo build -p starry-prompt-compiler-ffi --release --locked
```

## 路径

优先读取环境变量 `STARRY_PROMPT_COMPILER_LIB` 的绝对路径；未设置时按平台
默认名交给系统加载器。生产部署建议显式设置绝对路径，避免工作目录变化导致
加载到旧库。

```sh
export STARRY_PROMPT_COMPILER_LIB=/opt/starry/lib/libstarry_prompt_compiler_ffi.so
```

## 权限

- 运行服务的账号只需对动态库有读权限；不要给写权限。
- Linux 下确保库的架构与 Dart 进程一致（x86_64 / arm64），并满足 `ldd` 的
  系统库依赖。
- Windows 下避免同目录存在多个同名 DLL；加载器按搜索顺序选择。

## 启动校验

`PromptCompilerFfi.ensureReady()` 在服务启动前校验动态库元数据。元数据必须同时
包含有效的 `core_build_id`、`ffi_abi_version=1` 和
`schema_digest=starry-prompt-compiler-ffi-v1`。服务启动时应记录 `core_build_id`，
并与构建清单中的编译器 revision 对照。设置
`STARRY_PROMPT_COMPILER_EXPECTED_BUILD_ID` 后还会强制要求构建 ID 完全一致，
任何校验失败都会拒绝启动。

命令行 carrier 使用 `--require-native` 开启这个启动门禁。Flutter app 的
`InjectionServiceHost` 默认在启动阶段执行同一个校验。没有 Rust 动态库时，CLI
返回退出码 70；没有启用该选项的开发 carrier 仍可运行协议和故障注入测试。

`/v1/core`、`/v1/injections:resolve` 和 bindings 请求的最大 UTF-8 请求体为
32 MiB。服务在读取前检查 `Content-Length`，流式读取也会在超过上限时停止，
并返回 413。调用方应在发送前使用相同的字节上限。

## 故障

- `DynamicLibrary.open` 失败：路径错误、架构不匹配或依赖缺失。
- `invalid_input`：请求 JSON 与 Rust schema 不一致。
- `template_failed` / `regex_failed`：DSH local-prompt 辅助参数非法。
- `panic`：Rust 侧捕获到 panic；保留请求摘要，不要记录用户正文。
