<p align="center">
  <img src=".github/assets/starry-logo.png" alt="Starry 标志" width="120" height="120">
</p>
<h1 align="center">Starry Injection Service</h1>
<p align="center"><a href="README.md">English</a> · <strong>简体中文</strong></p>

面向对话应用的本地 Dart 服务。根据会话上下文和预算，为调用方返回角色设定和命中的世界书条目。

## 快速开始

使用 Dart 3.9.2 或更新版本。将本仓库与 [Starry Character Card Codec](https://github.com/allenvissong-source/starry_character_card_codec)、[Starry Domain Entities](https://github.com/allenvissong-source/starry_domain_entities)、[Starry Prompt Compiler](https://github.com/allenvissong-source/starry_prompt_compiler) 克隆到同一父目录，保留仓库名。

在本仓库使用空绑定启动本地示例：

```sh
dart pub get
binding_file="$(mktemp)"
printf '{}\n' > "$binding_file"
dart run bin/serve.dart --binding "$binding_file" --port 0 --api-key example-key
```

把 `PORT` 换成终端显示的端口，在另一个终端检查服务状态：

```sh
curl -H 'X-Starry-Api-Version: 1' -H 'Authorization: Bearer example-key' \
  'http://127.0.0.1:PORT/v1/health'
```

嵌入 Dart 应用时，使用 [`starry_injection_service.dart`](lib/starry_injection_service.dart)。

## 许可证

[Apache 2.0](LICENSE)
