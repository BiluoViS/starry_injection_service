// Where the service gets its assets from.
//
// The type on this boundary is the compiler's **runtime** model (`Character`,
// `Worldbook`), not the codec's editor draft (`CharacterDraft`,
// `WorldBookDraft`). That distinction is the whole point of this layer, so it is
// worth stating why:
//
//   * `WorldBookDraft` is an *editing working copy* — `DraftField` wrappers,
//     `copyWith`, `fromStorageJson`. It exists because the codec's first
//     consumer was the import-and-edit flow: user imports a card, tweaks it,
//     saves. Perfectly right for that.
//   * `Worldbook` / `WorldbookEntry` is what the **runtime** speaks:
//     `WorldInfoEntry.fromCanonicalEntry` takes a `WorldbookEntry` directly, and
//     the Flutter app's `_mapWorldbookEntry` / `_mapCharacter` already produce
//     exactly these types, column by column, from its Drift rows.
//
// Signing this interface on drafts forced the read path for runtime injection to
// detour through the editor model, and the resolver had to hand-copy 42 fields
// back — including a `model.toJson()` call whose only purpose was to obtain
// `position` as a string, because that conversion lives in the serialization
// layer. Needing a representation the layer shouldn't care about is the tell
// that the boundary was drawn on the wrong type.
//
// So: implementations differ in *storage*, never in *translation*. The file
// adapter parses dialects via `starry_character_card_codec` and projects the
// resulting drafts; the Flutter app will read its repositories and hand these
// types over untouched. Both arrive at the same runtime shape.
//
// One consequence worth noting: `Worldbook` and `Character` carry
// `ownerUserId` / `visibilityScope`, which the drafts do not. Those are what a
// future MCP retrieval path needs in order to honor session authorization
// scope — on drafts there would have been nothing to check.

import 'package:starry_domain_entities/starry_domain_entities.dart';

/// The canonical assets one resolve pass needs.
class InjectionBinding {
  const InjectionBinding({
    required this.card,
    required this.worldbooks,
    this.embeddedWorldbook,
  });

  /// The bound character card, or `null` when the session has none.
  final Character? card;

  /// Bound worldbooks **in host-requested order**.
  final List<ResolvedWorldbook> worldbooks;

  /// The book embedded in the card itself, when it carries one.
  ///
  /// Kept separate from [worldbooks] because the host never asks for it by id: it
  /// travels inside the card file (SillyTavern's `character_book`) and is bound
  /// implicitly by binding the card. Dropping it would silently lose a card's
  /// personal lore — the entries an author considered inseparable from the
  /// character.
  ///
  /// Only the file-backed source ever populates this, and that asymmetry is
  /// correct rather than a gap in the database one. Import promotes an embedded
  /// book into a standalone worldbook row and writes the card→book binding, so by
  /// the time anything is read back from the database that book is an ordinary
  /// member of [worldbooks]. Populating this field there too would inject it
  /// twice. The file source has no import step to do that promotion, which is
  /// exactly why it still needs the separate slot.
  final ResolvedWorldbook? embeddedWorldbook;
}

/// One worldbook, paired with its host-facing identity.
///
/// Locator sources retain the full library-qualified locator. Explicit/file
/// sources retain the requested ID, since a file-backed book's canonical ID is
/// minted on every parse. This identity is returned as `book` and echoed by the
/// host in `alreadyInjected` tokens.
class ResolvedWorldbook {
  const ResolvedWorldbook({required this.id, required this.book});

  final String id;
  final Worldbook book;
}

/// Book id reported for entries that came embedded in a character card.
///
/// A fixed literal rather than the card id: it is what `alreadyInjected` tokens
/// are built from, so it must stay stable, and the contract documents this exact
/// spelling (CONTRACT.md §6).
const String embeddedWorldbookId = 'card:embedded';

/// Resolves host-facing asset ids into the compiler's runtime models.
///
/// Contract for every implementation:
/// * worldbooks are returned in the exact order requested;
/// * an unknown id raises [InjectionAssetNotFoundException] — never fall back to
///   a default card or book;
/// * no matching, ordering or budget logic lives here.
abstract class InjectionAssetSource {
  Future<InjectionBinding> load({
    required String characterCardId,
    required List<String> worldbookIds,
  });
}

/// A library-backed source must retain the complete addresses selected by the
/// bindings authority. Bare IDs remain the explicit-request/file-source API.
abstract interface class LocatorInjectionAssetSource
    implements InjectionAssetSource {
  Future<InjectionBinding> loadLocators(List<String> locators);
}
