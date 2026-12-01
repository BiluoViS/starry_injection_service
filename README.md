<p align="center">
  <img src=".github/assets/starry-logo.png" alt="Starry logo" width="120" height="120">
</p>
<h1 align="center">Starry Injection Service</h1>
<p align="center"><strong>English</strong> · <a href="README.zh-CN.md">简体中文</a></p>

A local Dart service for chat applications. It returns character settings and matching worldbook entries based on the conversation context and budget.

## Quick start

Use Dart 3.9.2 or later. Clone this repository. Dependencies use fixed Git commits recorded in `pubspec.yaml`.

From this repository, start a local demo with an empty binding:

```sh
dart pub get
binding_file="$(mktemp)"
printf '{}\n' > "$binding_file"
dart run bin/serve.dart --binding "$binding_file" --port 0 --api-key example-key
```

In another terminal, replace `PORT` with the port printed by the service and check its status:

```sh
curl -H 'X-Starry-Api-Version: 1' -H 'Authorization: Bearer example-key' \
  'http://127.0.0.1:PORT/v1/health'
```

To embed the service in a Dart app, use [`starry_injection_service.dart`](lib/starry_injection_service.dart).

File and catalog adapters preserve group greetings, lore conditions, entry qualification, budget priorities and projection identities. Conditional lore stays closed without trusted host access state.

For local development, clone the dependencies alongside this repository, copy [`pubspec_overrides.yaml.example`](pubspec_overrides.yaml.example) to `pubspec_overrides.yaml`, and run `dart pub get`. The override file is ignored by Git.

When publishing dependency changes, publish compiler → entities → codec → service in order and update each downstream Git ref to the published dependency commit. Then update the plugin's `core-source.json`.

## License

[Apache 2.0](LICENSE)
