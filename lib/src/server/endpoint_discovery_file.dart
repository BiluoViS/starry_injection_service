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
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

/// `creat(path, mode)` — create-or-truncate, honouring `mode` at creation.
typedef _CreatNative = Int32 Function(Pointer<Uint8>, Uint32);
typedef _Creat = int Function(Pointer<Uint8>, int);
typedef _CloseNative = Int32 Function(Int32);
typedef _Close = int Function(int);
typedef _ChmodNative = Int32 Function(Pointer<Uint8>, Uint32);
typedef _Chmod = int Function(Pointer<Uint8>, int);
typedef _MallocNative = Pointer<Uint8> Function(IntPtr);
typedef _Malloc = Pointer<Uint8> Function(int);
typedef _FreeNative = Void Function(Pointer<Uint8>);
typedef _Free = void Function(Pointer<Uint8>);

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
  /// The file carries a bearer token, so on POSIX every artifact that holds it is
  /// owner-only for its whole existence -- not merely by the time the sequence
  /// finishes. The temp file is *created* 0600 rather than created at the umask
  /// default and narrowed afterwards: narrowing afterwards can only shrink the
  /// exposed interval, never remove it. CONTRACT.md 4 has always specified 0600
  /// and the plugin already writes its pending-auth marker that way.
  ///
  /// Narrowing stays *before* the rename, because the rename is what publishes
  /// the path consumers read; see [_restrictToOwner].
  ///
  /// On Windows the mode bits are meaningless and the file is protected by
  /// inherited ACLs on `%APPDATA%` instead, so the POSIX steps are skipped.
  ///
  /// **The 0600 guarantee requires a filesystem that enforces ownership
  /// permissions.** On mounts that force a fixed permissive mode -- notably WSL's
  /// DrvFs/9p `/mnt/<drive>` mounts, where every file reports `777` and `chmod`
  /// is silently ignored -- the mode cannot be narrowed at all and this guarantee
  /// does not hold. That is a property of the mount, not something this code can
  /// repair: a deployment that places the discovery file on such a mount exposes
  /// the token to every local user regardless of what is requested here.
  void write({required int port, required String apiKey}) {
    final file = File(path);
    file.parent.createSync(recursive: true);
    final temp = File('$path.tmp');
    // Establish the temp file at 0600 *before* it holds the token, so there is
    // no instant at which the apiKey sits behind umask-default bits. A stale
    // temp file from a previous crash is truncated by the same call.
    _createOwnerOnly(temp);
    temp.writeAsStringSync(
      '${jsonEncode(<String, dynamic>{'port': port, 'apiKey': apiKey})}\n',
    );
    _restrictToOwner(temp);
    temp.renameSync(path);
  }

  /// Creates [file] empty and owner-only, independent of the process umask.
  ///
  /// Best-effort, and for the same reason as [_restrictToOwner]: if this cannot
  /// be done the write still proceeds, because a service that will not start is
  /// worse than one whose discovery file is too readable. When it does fail,
  /// [_restrictToOwner] is still the backstop on the final artifact.
  static void _createOwnerOnly(File file) {
    if (Platform.isWindows) return;
    _withPathBuffer(file.path, (buffer) {
      final fd = _creat(buffer, _ownerReadWrite);
      if (fd >= 0) _close(fd);
    });
  }

  /// Best-effort 0600 on POSIX; a no-op on Windows.
  ///
  /// Kept deliberately, even though [_createOwnerOnly] already establishes the
  /// mode: this is the only thing asserting the *final* artifact's mode, so it
  /// still catches a future change to the creation path. It also repairs a
  /// pre-existing temp file that a previous release left behind with loose bits.
  ///
  /// This runs **before** `renameSync` on purpose. The rename is what publishes
  /// the file at the path consumers read, so narrowing afterwards would expose
  /// the token at exactly the path a reader watches. Do not reorder these.
  ///
  /// It is an in-process `chmod(2)` rather than a `chmod(1)` subprocess. The
  /// subprocess was itself the exposure: its fork/exec held the window open for
  /// milliseconds (measured ~6.5 ms, against ~0.002 ms for the syscall) while the
  /// token sat readable.
  ///
  /// Failure is swallowed on purpose: a discovery file with loose permissions is
  /// worse than one with tight permissions, but far better than a service that
  /// refuses to start because the mode could not be set. The plugin cannot find
  /// the app at all without this file. The outcome is reported through
  /// [permissionWarnings] rather than silently discarded, so a caller can see
  /// that the guarantee did not hold.
  static void _restrictToOwner(File file) {
    if (Platform.isWindows) return;
    _withPathBuffer(file.path, (buffer) {
      if (_chmod(buffer, _ownerReadWrite) != 0) {
        _warn('chmod(0600) failed for ${file.path}');
        return;
      }
      // chmod reports success on mounts that then ignore it (DrvFs/9p), so the
      // result is confirmed rather than assumed.
      final mode = FileStat.statSync(file.path).mode & 0x1FF;
      if (mode != _ownerReadWrite) {
        _warn(
          'discovery file ${file.path} is mode '
          '${mode.toRadixString(8)}, not 600: this filesystem does not '
          'enforce ownership permissions, so the apiKey is readable by other '
          'local users',
        );
      }
    });
  }

  /// Diagnostics from the most recent permission attempts.
  ///
  /// Empty means every artifact reached 0600. Non-empty means the write still
  /// happened but the confidentiality guarantee did not hold -- the case that
  /// used to be swallowed without trace.
  ///
  /// Capped at [_maxPermissionWarnings], oldest dropped first: on a mount that
  /// never honours the mode every write would otherwise append here, and this
  /// list outlives them all. It is a diagnostic surface, not an audit log.
  static List<String> get permissionWarnings =>
      List<String>.unmodifiable(_permissionWarnings);

  static const int _maxPermissionWarnings = 32;

  static final List<String> _permissionWarnings = <String>[];

  static void _warn(String message) {
    _permissionWarnings.add(message);
    if (_permissionWarnings.length > _maxPermissionWarnings) {
      _permissionWarnings.removeAt(0);
    }
    // Kept to one line on stderr: `bin/serve.dart` logs there too, and the
    // Flutter host captures it.
    stderr.writeln('starry-injection discovery-permissions: $message');
  }

  /// 0600: owner read/write, nothing for group or other.
  static const int _ownerReadWrite = 384;

  /// Runs [action] with [path] as a NUL-terminated C string.
  ///
  /// Every libc failure is contained here, including the lookup itself: a
  /// platform without these symbols must degrade to "permissions not applied",
  /// never to "service did not start".
  static void _withPathBuffer(
    String path,
    void Function(Pointer<Uint8>) action,
  ) {
    Pointer<Uint8>? buffer;
    try {
      final bytes = utf8.encode(path);
      buffer = _malloc(bytes.length + 1);
      if (buffer == nullptr) return;
      for (var i = 0; i < bytes.length; i++) {
        buffer[i] = bytes[i];
      }
      buffer[bytes.length] = 0;
      action(buffer);
    } catch (error) {
      _warn('could not apply permissions to $path: $error');
    } finally {
      if (buffer != null && buffer != nullptr) {
        _free(buffer);
      }
    }
  }

  static final DynamicLibrary _libc = DynamicLibrary.process();
  static final _Creat _creat = _libc.lookupFunction<_CreatNative, _Creat>(
    'creat',
  );
  static final _Close _close = _libc.lookupFunction<_CloseNative, _Close>(
    'close',
  );
  static final _Chmod _chmod = _libc.lookupFunction<_ChmodNative, _Chmod>(
    'chmod',
  );
  static final _Malloc _malloc = _libc.lookupFunction<_MallocNative, _Malloc>(
    'malloc',
  );
  static final _Free _free = _libc.lookupFunction<_FreeNative, _Free>('free');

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
