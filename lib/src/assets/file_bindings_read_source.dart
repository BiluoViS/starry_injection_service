// A bindings view read from a JSON file.
//
// The production source of bindings is the Flutter control plane's
// installation-global database. This adapter exists for the development carrier
// and for tests: `bin/serve.dart` has no database, so without it a workspace-form
// request always resolves to `noBinding` and the whole workspace path -- the one
// the DSH host now uses exclusively -- cannot be exercised outside the app.
//
// Why this is a dev adapter rather than a library feature: it reaches into the
// machine (a file path) and it would be a SECOND source of bindings if an
// embedding app could reach it. `bindings_read_source.dart` documents at length
// why exactly one writer may own bindings, and the failure it warns about --
// two sources disagreeing, showing up as the wrong character card rather than as
// an error -- is the failure this file would cause if the Flutter app could
// import it. It lives beside `FileInjectionAssetSource` for the same reason and
// with the same consequence: a host importing only `starry_injection_service.dart`
// cannot acquire it.
//
// Read-only, like the interface it implements: the file is loaded once when the
// carrier starts. There is no watch, no reload and no write. A carrier that needs
// different bindings is restarted, which is cheaper than reasoning about a view
// that changes underneath an in-flight resolve.

import 'dart:convert';
import 'dart:io';

import '../server/bindings_read_source.dart';

/// The library every bare-id binding is attributed to.
///
/// The carrier serves files, and a file has no account behind it, so the device
/// library is the only honest answer. It also has to be listed in
/// `openLibraries`: a locator naming a library absent from that list is the
/// `library_unavailable` case, so a bare id silently attributed to a library
/// nobody declared open would be reported as a configuration problem rather than
/// resolved.
const String deviceLibraryWire = 'local';

/// Reads a bindings view from a JSON file.
///
/// The file may be written in two shapes. The full shape mirrors the wire view:
///
/// ```json
/// {
///   "profiles": [
///     {"id": "p1", "name": "Default", "isDefault": true,
///      "assets": [{"locator": "local#character/michele-lee", "role": "card"}]}
///   ],
///   "workspaces": [{"normalizedPath": "d:\\proj", "profileId": "p1"}],
///   "openLibraries": ["local"]
/// }
/// ```
///
/// The short shape is what a test usually wants and expands to the same thing:
///
/// ```json
/// {
///   "default": {"card": "michele-lee", "worldbooks": ["klbq-collapse"]},
///   "workspaces": {"d:\\proj": {"card": "michele-lee", "worldbooks": []}}
/// }
/// ```
///
/// Bare ids in the short shape are expanded to `local#<type>/<id>` and `local` is
/// added to `openLibraries`, because a bare id that resolved to no library at all
/// would come back as `library_unavailable` -- a diagnostic about the file rather
/// than about the binding the author meant to express.
class FileBindingsReadSource implements BindingsReadSource {
  FileBindingsReadSource(this._view);

  final BindingsView _view;

  /// Loads and validates [path].
  ///
  /// Throws [FormatException] on a malformed file rather than degrading to an
  /// empty view: an empty view means "nothing bound", which the resolver answers
  /// with `noBinding` and a host reports as "no card configured". A typo would
  /// then be indistinguishable from a deliberately unbound workspace -- exactly
  /// the confusion `outcome: noBinding` was introduced to remove.
  static Future<FileBindingsReadSource> fromFile(String path) async {
    final file = File(path);
    final text = await file.readAsString();
    final dynamic decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('bindings file must contain a JSON object');
    }
    return FileBindingsReadSource(_viewFromJson(decoded));
  }

  @override
  Future<BindingsView> read() async => _view;

  /// The view this source will serve, exposed so the carrier can report it.
  BindingsView get view => _view;
}

BindingsView _viewFromJson(Map<String, dynamic> json) {
  // The full shape wins when present, so a file that spells out profiles is
  // never silently reinterpreted by the shorthand branch. `workspaces` appears in
  // both shapes and is told apart by its type: a list of rows is the wire view, a
  // map of path -> binding is the shorthand.
  if (json.containsKey('profiles') || json['workspaces'] is List) {
    return _fullViewFromJson(json);
  }
  return _shortViewFromJson(json);
}

BindingsView _fullViewFromJson(Map<String, dynamic> json) {
  final profiles = <BindingProfile>[];
  for (final dynamic raw in _listOf(json, 'profiles')) {
    if (raw is! Map<String, dynamic>) {
      throw const FormatException('each profile must be a JSON object');
    }
    final id = _stringOf(raw, 'id');
    final assets = <BindingAsset>[];
    for (final dynamic rawAsset in _listOf(raw, 'assets')) {
      if (rawAsset is! Map<String, dynamic>) {
        throw const FormatException('each asset must be a JSON object');
      }
      final locator = _stringOf(rawAsset, 'locator');
      assets.add(
        BindingAsset(
          locator: locator,
          role: _stringOf(rawAsset, 'role'),
        ),
      );
    }
    profiles.add(
      BindingProfile(
        id: id,
        name: raw['name'] is String ? raw['name'] as String : id,
        isDefault: raw['isDefault'] == true,
        assets: assets,
      ),
    );
  }

  final workspaces = <WorkspaceBinding>[];
  for (final dynamic raw in _listOf(json, 'workspaces')) {
    if (raw is! Map<String, dynamic>) {
      throw const FormatException('each workspace must be a JSON object');
    }
    workspaces.add(
      WorkspaceBinding(
        normalizedPath: _stringOf(raw, 'normalizedPath'),
        profileId: _stringOf(raw, 'profileId'),
        displayPath: raw['displayPath'] as String?,
        workspaceId: raw['workspaceId'] as String?,
      ),
    );
  }

  // Declared libraries are honoured as written, but every library a binding
  // actually names is added if missing. Omitting one turns a correct binding into
  // `library_unavailable`, which reads as "your library is closed" -- a message
  // about the app's state, for what is really a missing line in this file.
  final libraries = <String>{
    ...(_listOf(json, 'openLibraries').whereType<String>()),
  };
  for (final profile in profiles) {
    for (final asset in profile.assets) {
      final library = _libraryOf(asset.locator);
      if (library != null) libraries.add(library);
    }
  }

  return BindingsView(
    profiles: profiles,
    workspaces: workspaces,
    openLibraries: libraries.toList(growable: false),
  );
}

BindingsView _shortViewFromJson(Map<String, dynamic> json) {
  final profiles = <BindingProfile>[];
  final workspaces = <WorkspaceBinding>[];

  final dynamic fallback = json['default'];
  if (fallback != null) {
    if (fallback is! Map<String, dynamic>) {
      throw const FormatException('"default" must be a JSON object');
    }
    profiles.add(
      BindingProfile(
        id: 'default',
        name: 'Default',
        isDefault: true,
        assets: _assetsFromShort(fallback),
      ),
    );
  }

  final dynamic perPath = json['workspaces'];
  if (perPath != null) {
    if (perPath is! Map<String, dynamic>) {
      throw const FormatException(
        '"workspaces" must be a JSON object of path -> binding in the short shape',
      );
    }
    var index = 0;
    for (final entry in perPath.entries) {
      if (entry.value is! Map<String, dynamic>) {
        throw FormatException('binding for "${entry.key}" must be an object');
      }
      final profileId = 'ws$index';
      index += 1;
      profiles.add(
        BindingProfile(
          id: profileId,
          name: entry.key,
          isDefault: false,
          assets: _assetsFromShort(entry.value as Map<String, dynamic>),
        ),
      );
      workspaces.add(
        WorkspaceBinding(
          normalizedPath: entry.key,
          profileId: profileId,
          displayPath: entry.key,
        ),
      );
    }
  }

  if (profiles.isEmpty) {
    throw const FormatException(
      'bindings file declares neither "default" nor "workspaces"',
    );
  }

  return BindingsView(
    profiles: profiles,
    workspaces: workspaces,
    openLibraries: const <String>[deviceLibraryWire],
  );
}

List<BindingAsset> _assetsFromShort(Map<String, dynamic> json) {
  final assets = <BindingAsset>[];
  final dynamic card = json['card'];
  if (card != null) {
    if (card is! String || card.isEmpty) {
      throw const FormatException('"card" must be a non-empty string');
    }
    assets.add(
      BindingAsset(locator: _expandLocator(card, 'character'), role: 'card'),
    );
  }
  for (final dynamic book in _listOf(json, 'worldbooks')) {
    if (book is! String || book.isEmpty) {
      throw const FormatException('each worldbook must be a non-empty string');
    }
    assets.add(
      BindingAsset(
        locator: _expandLocator(book, 'worldbook'),
        role: 'worldbook',
      ),
    );
  }
  if (assets.isEmpty) {
    throw const FormatException(
      'a binding must name a card or at least one worldbook',
    );
  }
  return assets;
}

/// Expands a bare id into a device-library locator, leaving full ones alone.
String _expandLocator(String value, String type) =>
    value.contains('/') ? value : '$deviceLibraryWire#$type/$value';

/// The library portion of a locator, mirroring `libraryOfLocator`.
String? _libraryOf(String locator) {
  final slash = locator.lastIndexOf('/');
  if (slash <= 0) return null;
  final head = locator.substring(0, slash);
  final hash = head.lastIndexOf('#');
  if (hash <= 0) return null;
  return head.substring(0, hash);
}

List<dynamic> _listOf(Map<String, dynamic> json, String key) {
  final dynamic value = json[key];
  if (value == null) return const <dynamic>[];
  if (value is! List) throw FormatException('"$key" must be a JSON array');
  return value;
}

String _stringOf(Map<String, dynamic> json, String key) {
  final dynamic value = json[key];
  if (value is! String || value.isEmpty) {
    throw FormatException('"$key" must be a non-empty string');
  }
  return value;
}
