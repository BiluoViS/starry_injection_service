// Test doubles for the asset seam.
//
// A fake rather than the file adapter, so resolver tests stay independent of
// disk layout and codec parsing. Its only contract obligations are the ones the
// resolver depends on: preserve requested order, and raise not-found instead of
// substituting a default.

import 'package:starry_injection_service/starry_injection_service.dart';
import 'package:starry_prompt_compiler/starry_prompt_compiler.dart';

class FakeAssetSource implements InjectionAssetSource {
  FakeAssetSource({
    Map<String, Character>? cards,
    Map<String, Worldbook>? books,
    Map<String, Worldbook>? embeddedBooks,
    this.signedIn = true,
  }) : _cards = cards ?? const <String, Character>{},
       _books = books ?? const <String, Worldbook>{},
       _embeddedBooks = embeddedBooks ?? const <String, Worldbook>{};

  final Map<String, Character> _cards;
  final Map<String, Worldbook> _books;

  /// Books that travel inside a card, keyed by the same card id.
  final Map<String, Worldbook> _embeddedBooks;

  /// Whether an account is bound, mirroring the Flutter source's behaviour.
  final bool signedIn;

  /// How many times [load] ran, so tests can assert the empty-binding
  /// short-circuit never reaches storage.
  int loadCount = 0;

  @override
  Future<InjectionBinding> load({
    required String characterCardId,
    required List<String> worldbookIds,
  }) async {
    loadCount++;
    if (!signedIn) throw const InjectionNotSignedInException();

    Character? card;
    final cardId = characterCardId.trim();
    if (cardId.isNotEmpty) {
      card = _cards[cardId];
      if (card == null) {
        throw InjectionAssetNotFoundException(
          kind: 'characterCard',
          id: cardId,
        );
      }
    }

    final resolved = <ResolvedWorldbook>[];
    for (final id in worldbookIds) {
      final book = _books[id];
      if (book == null) {
        throw InjectionAssetNotFoundException(kind: 'worldbook', id: id);
      }
      resolved.add(ResolvedWorldbook(id: id, book: book));
    }

    final embedded = cardId.isEmpty ? null : _embeddedBooks[cardId];
    return InjectionBinding(
      card: card,
      worldbooks: resolved,
      embeddedWorldbook: embedded == null
          ? null
          : ResolvedWorldbook(id: embeddedWorldbookId, book: embedded),
    );
  }
}

/// A [InjectionHealthSource] whose answer the test controls.
class FakeHealthSource implements InjectionHealthSource {
  FakeHealthSource(this.answer);

  InjectionHealth answer;
  int calls = 0;

  @override
  Future<InjectionHealth> health() async {
    calls++;
    return answer;
  }
}
