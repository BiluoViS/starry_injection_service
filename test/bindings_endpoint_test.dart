// The bindings endpoint is read-only, and that is verified structurally.
//
// Read-only by convention is only as strong as the least careful future caller.
// These tests drive a real loopback socket, because the rules under test (verb
// rejection, absence of sibling write routes, auth ordering) exist only at the
// carrier boundary.

import 'dart:convert';
import 'dart:io';

import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:test/test.dart';

import 'support/fake_asset_source.dart';

class _StubBindingsSource implements BindingsReadSource {
  _StubBindingsSource(this._view);

  final BindingsView _view;
  int reads = 0;

  @override
  Future<BindingsView> read() async {
    reads++;
    return _view;
  }
}

class _ExplodingBindingsSource implements BindingsReadSource {
  const _ExplodingBindingsSource();

  @override
  Future<BindingsView> read() async => throw StateError('database is gone');
}

const _view = BindingsView(
  profiles: <BindingProfile>[
    BindingProfile(
      id: 'p-default',
      name: 'Default',
      isDefault: true,
      assets: <BindingAsset>[
        BindingAsset(
          locator: 'local#character/card-1',
          role: 'card',
          resourceType: 'character',
          resourceId: 'card-1',
        ),
      ],
    ),
    BindingProfile(
      id: 'p-work',
      name: 'Work',
      isDefault: false,
      assets: <BindingAsset>[
        BindingAsset(locator: 'account#abc123#character/card-9', role: 'card'),
      ],
    ),
  ],
  workspaces: <WorkspaceBinding>[
    WorkspaceBinding(
      normalizedPath: r'd:\proj',
      profileId: 'p-work',
      displayPath: r'D:\Proj\',
      workspaceId: 'ws-7',
    ),
  ],
  openLibraries: <String>['local'],
);

/// Issues one request, returning status plus decoded body.
///
/// Uses `openUrl` like the existing contract suite; the split-argument form of
/// `HttpClient.open` does not carry the path the same way.
Future<({int status, Map<String, dynamic> json})> _send(
  StarryLocalInjectionServer server,
  String method,
  String path, {
  String? body,
  bool withAuth = true,
  bool withVersion = true,
}) async {
  final client = HttpClient();
  try {
    final uri = Uri.parse('http://127.0.0.1:${server.boundPort}$path');
    final request = await client.openUrl(method, uri);
    if (withVersion) {
      request.headers.set('X-Starry-Api-Version', starryApiVersion);
    }
    if (withAuth) {
      request.headers.set('Authorization', 'Bearer test-key');
    }
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(body);
    }
    final response = await request.close();
    final raw = await response.transform(utf8.decoder).join();
    final decoded = raw.isEmpty
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(jsonDecode(raw) as Map);
    return (status: response.statusCode, json: decoded);
  } finally {
    client.close(force: true);
  }
}

StarryLocalInjectionServer _server(BindingsReadSource source) =>
    StarryLocalInjectionServer(
      resolver: InjectionResolver(assetSource: FakeAssetSource()),
      apiKey: 'test-key',
      port: 0,
      bindingsSource: source,
    );

void main() {
  group('bindings endpoint is read-only', () {
    late _StubBindingsSource source;
    late StarryLocalInjectionServer server;

    setUp(() async {
      source = _StubBindingsSource(_view);
      server = _server(source);
      await server.start();
    });

    tearDown(() async {
      await server.stop();
    });

    test('GET returns profiles, workspaces and open libraries', () async {
      final response = await _send(server, 'GET', bindingsPath);

      expect(response.status, 200);
      expect(source.reads, 1);

      final profiles = response.json['profiles'] as List<dynamic>;
      expect(profiles, hasLength(2));
      expect((profiles.first as Map)['isDefault'], isTrue);

      // The full locator, not a bare id: the same card id can exist in both
      // libraries, so a bare id would let a reader pick the wrong one.
      final assets = (profiles.first as Map)['assets'] as List<dynamic>;
      expect((assets.first as Map)['locator'], 'local#character/card-1');

      final workspaces = response.json['workspaces'] as List<dynamic>;
      expect((workspaces.first as Map)['normalizedPath'], r'd:\proj');
      // Display path is served separately; echoing the folded key back at the
      // user would look like the app had mangled their path.
      expect((workspaces.first as Map)['displayPath'], r'D:\Proj\');

      expect(response.json['openLibraries'], <String>['local']);
    });

    test('a binding into a closed library is reported, not hidden', () async {
      // p-work names account#abc123, which is not open. It must still appear:
      // dropping it would make a correctly configured binding look like it was
      // never created, and one stale row must not hide the working ones.
      final response = await _send(server, 'GET', bindingsPath);

      final profiles = response.json['profiles'] as List<dynamic>;
      final work = profiles.firstWhere((p) => (p as Map)['id'] == 'p-work');
      final locator =
          (((work as Map)['assets'] as List).first as Map)['locator'] as String;

      expect(locator, contains('account#abc123'));
      // And the caller can tell it is unusable right now without probing.
      expect(response.json['openLibraries'], isNot(contains('account#abc123')));
    });

    test('every write verb is rejected with 405', () async {
      // Not "ignored": answering a POST with 200 would suggest the write was
      // accepted, which is the failure mode this endpoint exists to avoid.
      for (final method in <String>['POST', 'PUT', 'PATCH', 'DELETE']) {
        final response = await _send(
          server,
          method,
          bindingsPath,
          body: '{"profiles":[]}',
        );

        expect(response.status, 405, reason: '$method must be rejected');
        expect(response.json['error'], 'method_not_allowed');
        expect(response.json['allow'], 'GET');
      }
      // And none of them reached the source at all.
      expect(source.reads, 0);
    });

    test('a rejected write does not change a later read', () async {
      final before = await _send(server, 'GET', bindingsPath);

      await _send(
        server,
        'POST',
        bindingsPath,
        body: '{"profiles":[],"workspaces":[]}',
      );
      await _send(server, 'DELETE', bindingsPath);

      final after = await _send(server, 'GET', bindingsPath);

      expect(jsonEncode(after.json), jsonEncode(before.json));
    });

    test('there is no write path alongside the read path', () async {
      // A sibling write route would be the second writer this design forbids.
      for (final path in <String>[
        '/v1/bindings:update',
        '/v1/bindings:set',
        '/v1/bindings/write',
        '/v1/bindings/p-default',
      ]) {
        final response = await _send(server, 'POST', path);

        expect(response.status, 404, reason: '$path must not exist');
        expect(response.json['error'], 'not_found');
      }
    });

    test('the endpoint still requires auth and a version', () async {
      final noAuth = await _send(server, 'GET', bindingsPath, withAuth: false);
      expect(noAuth.status, 401);

      final noVersion = await _send(
        server,
        'GET',
        bindingsPath,
        withVersion: false,
      );
      expect(noVersion.status, 400);

      // Neither reached the source.
      expect(source.reads, 0);
    });

    test('resolve is still POST-only after the verb change', () async {
      // The router now derives the method from the path rather than special-
      // casing health, so this is the regression that change could cause.
      final get = await _send(server, 'GET', resolveInjectionsPath);
      expect(get.status, 405);
      expect(get.json['allow'], 'POST');

      final post = await _send(
        server,
        'POST',
        resolveInjectionsPath,
        body: '{"probe":"hi"}',
      );
      expect(post.status, 200);
    });

    test('health is unaffected', () async {
      final response = await _send(server, 'GET', healthPath);
      expect(response.status, 200);
    });
  });

  group('bindings endpoint failure reporting', () {
    test('a source that cannot be read is a 500, not an empty view', () async {
      // An empty 200 here would render as "no bindings configured", sending the
      // user to create bindings they already have.
      final server = _server(const _ExplodingBindingsSource());
      await server.start();
      addTearDown(server.stop);

      final response = await _send(server, 'GET', bindingsPath);
      expect(response.status, 500);
    });

    test('the default source reports an empty view, not an error', () async {
      // A host that resolves its own bindings still needs the resolve endpoint;
      // for it, an empty list is the truthful answer.
      final server = StarryLocalInjectionServer(
        resolver: InjectionResolver(assetSource: FakeAssetSource()),
        apiKey: 'test-key',
        port: 0,
      );
      await server.start();
      addTearDown(server.stop);

      final response = await _send(server, 'GET', bindingsPath);
      expect(response.status, 200);
      expect(response.json['profiles'], isEmpty);
      expect(response.json['workspaces'], isEmpty);
    });
  });

  group('the view carries what a diagnostics row needs', () {
    test('it round-trips through JSON', () {
      final encoded =
          jsonDecode(jsonEncode(_view.toJson())) as Map<String, dynamic>;
      expect(encoded['profiles'], hasLength(2));
      expect(encoded['workspaces'], hasLength(1));
      expect(encoded['openLibraries'], <String>['local']);
    });

    test('an empty view is still a well-formed answer', () {
      final json = BindingsView.empty.toJson();
      expect(json['profiles'], isEmpty);
      expect(json['workspaces'], isEmpty);
      expect(json['openLibraries'], isEmpty);
    });
  });

  group('ignored broken bindings on the wire', () {
    test('a clean view reports an empty ignoredBrokenBindings block', () async {
      final src = _StubBindingsSource(_view);
      final srv = _server(src);
      await srv.start();
      addTearDown(srv.stop);

      final response = await _send(srv, 'GET', bindingsPath);
      final block =
          response.json['ignoredBrokenBindings'] as Map<String, dynamic>;
      expect(block['count'], 0);
      expect(block['entries'], isEmpty);
    });

    test(
      'a garbage row appears with reason, safeId and profileId only',
      () async {
        const secretPath = r'D:\Secret\Private\Stuff';
        final brokenView = BindingsView(
          profiles: const <BindingProfile>[
            BindingProfile(id: 'p-good', name: 'Good', isDefault: true),
          ],
          workspaces: <WorkspaceBinding>[
            const WorkspaceBinding(
              normalizedPath: 'not-an-absolute-path',
              profileId: 'p-ghost',
              displayPath: secretPath,
            ),
            const WorkspaceBinding(
              normalizedPath: r'd:\proj',
              profileId: 'p-good',
            ),
          ],
          openLibraries: const <String>['local'],
        );
        final src = _StubBindingsSource(brokenView);
        final srv = _server(src);
        await srv.start();
        addTearDown(srv.stop);

        final response = await _send(srv, 'GET', bindingsPath);
        expect(response.status, 200);

        final block =
            response.json['ignoredBrokenBindings'] as Map<String, dynamic>;
        expect(block['count'], 1);
        final entry = (block['entries'] as List).single as Map<String, dynamic>;
        expect(entry['reason'], 'un-normalizable-path');
        expect(entry['profileId'], 'p-ghost');
        expect(entry['safeId'], isA<String>());
        // The ignoredBrokenBindings block itself carries no path, no displayPath,
        // no stored key. (The workspaces array above retains its existing wire
        // contract; this block must not add a second echo of the path.)
        final blockEncoded = jsonEncode(block);
        expect(blockEncoded, isNot(contains(secretPath)));
        expect(blockEncoded, isNot(contains('not-an-absolute-path')));
        expect(blockEncoded, isNot(contains('displayPath')));
      },
    );

    test('multiple broken rows count and list separately', () async {
      final brokenView = BindingsView(
        profiles: const <BindingProfile>[
          BindingProfile(id: 'p-good', name: 'Good', isDefault: true),
        ],
        workspaces: const <WorkspaceBinding>[
          WorkspaceBinding(normalizedPath: ';;;', profileId: 'a'),
          WorkspaceBinding(normalizedPath: 'relative', profileId: 'b'),
          WorkspaceBinding(normalizedPath: '', profileId: 'c'),
          WorkspaceBinding(normalizedPath: r'd:\proj', profileId: 'p-good'),
        ],
        openLibraries: <String>['local'],
      );
      final src = _StubBindingsSource(brokenView);
      final srv = _server(src);
      await srv.start();
      addTearDown(srv.stop);

      final response = await _send(srv, 'GET', bindingsPath);
      final block =
          response.json['ignoredBrokenBindings'] as Map<String, dynamic>;
      expect(block['count'], 3);
      final entries = block['entries'] as List;
      expect(entries, hasLength(3));
      expect(
        entries.map((e) => (e as Map)['profileId']),
        containsAll(['a', 'b', 'c']),
      );
      // Every entry has a safeId that is a short hex token.
      for (final e in entries) {
        expect(
          RegExp(r'^[0-9a-f]+$').hasMatch((e as Map)['safeId'] as String),
          isTrue,
        );
      }
    });
  });
}
