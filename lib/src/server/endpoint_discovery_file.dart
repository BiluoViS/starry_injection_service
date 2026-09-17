// The discovery file: how a host finds this service without user configuration.
//
// `%APPDATA%\Starry\endpoint.json` (or the XDG-ish equivalent) holds
// `{port, apiKey}`. The host reads it instead of asking the user for a host,
// port and key.
//
// Two rules exist to protect a *running* instance from a *failing* one:
//   * only write after the socket is bound, so a failed start never points hosts
//     at a dead port;
//   * only delete on shutdown if the file still describes us, so restarting on a
//     new port cannot erase the healthy instance's file.

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

/// Reads and writes the endpoint discovery file.
class EndpointDiscoveryFile {
  EndpointDiscoveryFile({String? path}) : path = path ?? defaultPath();

  final String path;

  /// Platform location of the discovery file.
  static String defaultPath() {
    final env = Platform.environment;
    if (Platform.isWindows) {
      final appData = env['APPDATA'];
      if (appData != null && appData.trim().isNotEmpty) {
        return p.join(appData, 'Starry', 'endpoint.json');
      }
      return p.join(
        env['USERPROFILE'] ?? Directory.current.path,
        'AppData',
        'Roaming',
        'Starry',
        'endpoint.json',
      );
    }
    if (Platform.isMacOS) {
      return p.join(
        env['HOME'] ?? Directory.current.path,
        'Library',
        'Application Support',
        'Starry',
        'endpoint.json',
      );
    }
    final configHome = env['XDG_CONFIG_HOME'];
    if (configHome != null && configHome.trim().isNotEmpty) {
      return p.join(configHome, 'Starry', 'endpoint.json');
    }
    return p.join(
      env['HOME'] ?? Directory.current.path,
      '.config',
      'Starry',
      'endpoint.json',
    );
  }

  /// Existing contents, or null when absent/unreadable/invalid.
  ({int port, String apiKey})? read() {
    final file = File(path);
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return null;
      final port = decoded['port'];
      final apiKey = decoded['apiKey'];
      if (port is! int || apiKey is! String || apiKey.trim().isEmpty) {
        return null;
      }
      return (port: port, apiKey: apiKey);
    } catch (_) {
      return null;
    }
  }

  /// Writes atomically: a reader never sees a half-written file.
  ///
  /// The file carries a bearer token, so on POSIX it is narrowed to 0600 before
  /// the rename -- narrowing after would leave a window in which any local user
  /// could read the key, and the rename is what publishes it. CONTRACT.md 4 has
  /// always specified 0600 and the plugin already writes its pending-auth marker
  /// that way; this side was relying on whatever the process umask happened to
  /// be, which on a common 022 umask means world-readable.
  ///
  /// chmod is skipped on Windows, where the mode bits are meaningless and the
  /// file is protected by inherited ACLs on %APPDATA% instead.
  void write({required int port, required String apiKey}) {
    final file = File(path);
    file.parent.createSync(recursive: true);
    final temp = File('$path.tmp');
    temp.writeAsStringSync(
      '${jsonEncode(<String, dynamic>{'port': port, 'apiKey': apiKey})}\n',
    );
    _restrictToOwner(temp);
    temp.renameSync(path);
  }

  /// Best-effort 0600 on POSIX; a no-op on Windows.
  ///
  /// Failure is swallowed on purpose: a discovery file with loose permissions is
  /// worse than one with tight permissions, but far better than a service that
  /// refuses to start because `chmod` was unavailable. The plugin cannot find
  /// the app at all without this file.
  static void _restrictToOwner(File file) {
    if (Platform.isWindows) return;
    try {
      Process.runSync('chmod', <String>['600', file.path]);
    } catch (_) {
      // See above: unreachable chmod must not take the service down.
    }
  }

  /// Deletes the file only when it still points at this instance.
  void clearIfOwnedBy({required int port, required String apiKey}) {
    final current = read();
    if (current == null) return;
    if (current.port != port || current.apiKey != apiKey) return;
    try {
      File(path).deleteSync();
    } catch (_) {
      // Losing the race with another writer is harmless: they own it now.
    }
  }

  /// Mints a key in the documented `sk-starry-<hex>` shape.
  ///
  /// 32 hex chars = 128 bits from `Random.secure()`. This is a local-loopback
  /// bearer token, so the goal is unguessability by other processes on the box.
  static String generateApiKey() {
    final random = Random.secure();
    final buffer = StringBuffer('sk-starry-');
    for (var i = 0; i < 32; i++) {
      buffer.write(random.nextInt(16).toRadixString(16));
    }
    return buffer.toString();
  }
}
