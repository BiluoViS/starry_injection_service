import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:test/test.dart';

import 'support/test_entries.dart';

class _LocatorSource implements LocatorInjectionAssetSource {
  List<String>? received;

  @override
  Future<InjectionBinding> loadLocators(List<String> locators) async {
    received = locators;
    if (locators.first.startsWith('account:closed#')) {
      throw const InjectionLibraryUnavailableException(
        library: 'account:closed',
      );
    }
    return InjectionBinding(
      card: testCard(
        name: locators.first.startsWith('local#') ? 'Local Ada' : 'Cloud Ada',
        description: 'Selected persona',
        now: DateTime.utc(2026),
      ),
      worldbooks: [],
    );
  }

  @override
  Future<InjectionBinding> load({
    required String characterCardId,
    required List<String> worldbookIds,
  }) => throw StateError('must not resolve a scoped selection by bare ID');
}

void main() {
  test(
    'same ID in local and account libraries selects its named library',
    () async {
      final source = _LocatorSource();
      final resolver = InjectionResolver(assetSource: source);
      for (final library in ['local', 'account:alice']) {
        final locator = '$library#character/same-id';
        final reply = await handleResolve({
          'assetLocators': [locator],
        }, resolver);
        expect(reply.statusCode, 200);
        expect(source.received, [locator]);
        expect(
          (reply.body['card'] as Map)['name'],
          library == 'local' ? 'Local Ada' : 'Cloud Ada',
        );
      }
    },
  );

  test('closed selected account never substitutes the local default', () async {
    final reply = await handleResolve({
      'assetLocators': ['account:closed#character/same-id'],
      'alreadyInjectedContent': <String>[],
    }, InjectionResolver(assetSource: _LocatorSource()));
    expect(reply.statusCode, 409);
    expect(reply.body['error'], 'library_unavailable');
  });

  test('mixed selectors and malformed addresses are rejected', () async {
    for (final request in [
      {
        'assetLocators': ['local#character/a'],
        'workspacePath': '/workspace',
      },
      {
        'assetLocators': ['local#character/a'],
        'characterCardId': 'b',
      },
      {
        'assetLocators': ['local#character/a', 'local#character/b'],
      },
      {
        'assetLocators': ['a'],
      },
    ]) {
      final reply = await handleResolve(
        request,
        InjectionResolver(assetSource: _LocatorSource()),
      );
      expect(reply.statusCode, 400);
    }
  });
}
