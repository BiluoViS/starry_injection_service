import 'dart:js_interop';

import 'package:starry_injection_service/src/application/resolve_snapshot_json.dart';

@JS('globalThis.starryResolveSnapshot')
external set _resolve(JSFunction value);

void main() {
  _resolve = ((JSString input) => resolveSnapshotJson(
    input.toDart,
  ).then((value) => value.toJS).toJS).toJS;
}
