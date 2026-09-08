// The health endpoint's shape.
//
// Separate from `resolve_injections.dart` because it answers a different
// question. Resolve asks "what should I inject for this turn?" and fails loudly
// when it cannot: a 401 there means this request will not be served. Health asks
// "can you serve me at all, and as whom?" — and the useful answers include
// several flavours of *no*.
//
// Hence the rule this file encodes: **health always succeeds at the transport
// layer**. A reachable service returns 200 even when nobody is signed in;
// "signed out" is a business state carried in the body, not a transport error.
// Returning 401 for it would land in the plugin's existing failure taxonomy as
// `unauthorized`, whose operator hint reads "key revoked? re-authorize in the
// Starry app" — precisely the wrong instruction for a user who simply has not
// logged in yet. The four states a host must tell apart are:
//
//   * connection refused  -> Starry is not running        (no HTTP at all)
//   * 200 not-signed-in   -> Starry is running, log in
//   * 401                 -> the key does not match, re-authorize
//   * 200 ready           -> serving, as this account
//
// Only the first and third are transport-level; the middle one is exactly the
// state a process-lifetime service exists to report, and it is unreachable if
// the service starts and stops with the session.

/// Path of the health endpoint.
const String healthPath = '/v1/health';

/// Whether the service can serve resolve calls right now.
enum InjectionHealthStatus {
  /// Serving. An account may or may not be signed in.
  ///
  /// Readiness is about assets, not identity: the device library is opened
  /// during startup and holds cards that were imported without ever signing
  /// in, so a signed-out app with a card is genuinely able to serve. Tying
  /// this to a session would report `not-signed-in` to a user whose next
  /// resolve call would have succeeded.
  ready('ready'),

  /// Running, but nothing is bound to serve from: resolve would fail.
  ///
  /// After the device library became permanent this is no longer the resting
  /// state of a signed-out app -- it means startup has not opened a library
  /// yet, which is a transient window rather than a state the user can fix by
  /// logging in.
  notSignedIn('not-signed-in');

  const InjectionHealthStatus(this.wireName);

  /// The literal placed in the response body.
  final String wireName;
}

/// Who the service is serving, for a host to display and to key caches on.
class InjectionHealthAccount {
  const InjectionHealthAccount({
    required this.displayName,
    required this.accountRef,
  });

  /// Shown to the user so they can confirm *which* account is connected.
  ///
  /// Worth carrying: with several accounts, a card that resolves 404 is either
  /// deleted or simply owned by the other account, and nothing else in the
  /// protocol distinguishes those two.
  final String displayName;

  /// Opaque, stable-per-account handle for cache invalidation.
  ///
  /// A digest rather than the account id: a host needs to notice "this is a
  /// different account, drop the cached cards", which equality answers, and
  /// nothing here needs the real identifier.
  final String accountRef;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'displayName': displayName,
    'accountRef': accountRef,
  };
}

/// How much is available to inject, so "connected but empty" is visible.
class InjectionHealthAssets {
  const InjectionHealthAssets({
    required this.characterCards,
    required this.worldbooks,
  });

  final int characterCards;
  final int worldbooks;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'characterCards': characterCards,
    'worldbooks': worldbooks,
  };
}

/// A health answer.
///
/// [assets] is present exactly when the status is
/// [InjectionHealthStatus.ready]; omitting it when nothing is bound keeps a
/// host from rendering a misleading zero count.
///
/// [account] is independent of readiness. It is present when an account is
/// signed in and absent when the app is serving from the device library alone,
/// so a host must treat it as identifying *who* is served rather than whether
/// anyone is: requiring it would make a signed-out app with cards look broken.
class InjectionHealth {
  const InjectionHealth.ready({
    required InjectionHealthAssets this.assets,
    this.account,
  }) : status = InjectionHealthStatus.ready;

  const InjectionHealth.notSignedIn()
    : status = InjectionHealthStatus.notSignedIn,
      account = null,
      assets = null;

  final InjectionHealthStatus status;
  final InjectionHealthAccount? account;
  final InjectionHealthAssets? assets;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'status': status.wireName,
    if (account != null) 'account': account!.toJson(),
    if (assets != null) 'assets': assets!.toJson(),
  };
}

/// Supplies the health answer, so the HTTP layer stays free of app state.
///
/// The Flutter app implements this over its account runtime; `bin/serve.dart`
/// reports a fixed `ready`, since a filesystem-backed service has no session to
/// lose.
abstract class InjectionHealthSource {
  Future<InjectionHealth> health();
}

/// Resolve was called with no account bound. Surfaces as HTTP 401.
///
/// Distinct from [InjectionAssetNotFoundException]: the asset was never looked
/// up. Reporting it as 404 would say "that card is gone" about a card that may
/// well exist, and send the user hunting for a deleted asset instead of logging
/// in.
class InjectionNotSignedInException implements Exception {
  const InjectionNotSignedInException();

  String get message => 'no account is signed in';

  @override
  String toString() => 'InjectionNotSignedInException: $message';
}
