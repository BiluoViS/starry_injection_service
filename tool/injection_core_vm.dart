import 'dart:convert';
import 'dart:io';

import 'package:starry_injection_service/src/application/resolve_snapshot_json.dart';

Future<void> main() async {
  final input = await stdin.transform(utf8.decoder).join();
  stdout.write(await resolveSnapshotJson(input));
}
