<p align="center">
  <img src=".github/assets/starry-logo.png" alt="Starry 标志" width="120" height="120">
</p>
<h1 align="center">Starry Injection Service</h1>
<p align="center"><a href="README.md">English</a> · <strong>简体中文</strong></p>

面向对话应用的本地 Dart 服务。根据会话上下文和预算，为调用方返回角色设定和命中的世界书条目。

## 快速开始

使用 Dart 3.9.2 或更新版本。克隆本仓库。依赖固定到 `pubspec.yaml` 中记录的 Git 提交。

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

文件和目录快照适配器保留群聊开场白、条件定义、条目资格、预算优先级和投射身份。缺少宿主可信访问状态时，条件世界书保持关闭。

本地联调时，将依赖仓库克隆到同级目录，把 [`pubspec_overrides.yaml.example`](pubspec_overrides.yaml.example) 复制为 `pubspec_overrides.yaml`，再运行 `dart pub get`。覆盖文件不会提交到 Git。

发布依赖变更时，按 compiler → entities → codec → service 的顺序发布，并将下游 Git ref 更新到已发布的依赖提交，最后更新插件的 `core-source.json`。

## 许可证

[Apache 2.0](LICENSE)
