import 'dart:async';

import 'package:powersync/powersync.dart';

import '../data/api_client.dart';

/// The server has no PowerSync configured (`{enabled: false}`, or a 404 from
/// a server without the route): the app runs on the API alone.
class SyncDisabledException implements Exception {
  const SyncDisabledException();
  @override
  String toString() => 'device sync is not enabled on this server';
}

/// `GET /api/powersync/token`: a short-lived token for the signed-in user and
/// the absolute endpoint to sync from.
class SyncCredentials {
  const SyncCredentials({
    required this.token,
    required this.expiresAt,
    required this.endpoint,
    required this.userId,
  });

  /// Parses the response; a relative `endpoint` resolves against [apiBase].
  factory SyncCredentials.fromJson(Map<String, dynamic> json, Uri apiBase) {
    final token = json['token'];
    final expires = DateTime.tryParse('${json['expiresAt']}');
    final endpoint = json['endpoint'];
    final userId = json['userId'];
    if (token is! String ||
        token.isEmpty ||
        expires == null ||
        endpoint is! String ||
        userId is! String) {
      throw const FormatException('malformed sync token response');
    }
    return SyncCredentials(
      token: token,
      expiresAt: expires.toUtc(),
      endpoint: resolveSyncEndpoint(endpoint, apiBase),
      userId: userId,
    );
  }

  final String token;
  final DateTime expiresAt;

  /// Absolute, ending in `/` (the SDK resolves `sync/stream` against it).
  final String endpoint;
  final String userId;
}

/// [endpoint] (absolute, or a path such as `/powersync/`) as an absolute
/// http(s) URL ending in `/`, resolved against [apiBase].
String resolveSyncEndpoint(String endpoint, Uri apiBase) {
  final r = apiBase.resolve(endpoint.trim());
  if (!(r.isScheme('http') || r.isScheme('https')) || r.host.isEmpty) {
    throw FormatException('sync endpoint is not an http(s) URL: $r');
  }
  return Uri(
    scheme: r.scheme,
    host: r.host,
    port: r.hasPort ? r.port : null,
    path: r.path.endsWith('/') ? r.path : '${r.path}/',
  ).toString();
}

/// The API's origin as an absolute URI: [baseUrl] itself, or (when the app
/// and API share an origin and [baseUrl] is empty) the page's.
Uri apiBaseUri(String baseUrl, Uri page) =>
    page.resolve(baseUrl.isEmpty ? '/' : '$baseUrl/');

/// Fetches sync tokens.
abstract interface class SyncTokenSource {
  /// Throws [SyncDisabledException] when the server has no sync.
  Future<SyncCredentials> fetch();
}

class ApiSyncTokenSource implements SyncTokenSource {
  ApiSyncTokenSource(this._api, {Uri? pageUri})
    : _apiBase = apiBaseUri(_api.baseUrl, pageUri ?? Uri.base);

  final ApiClient _api;
  final Uri _apiBase;

  @override
  Future<SyncCredentials> fetch() async {
    try {
      final data = await _api.get('/api/powersync/token');
      if (data is! Map<String, dynamic>) {
        throw const FormatException('malformed sync token response');
      }
      if (data['enabled'] == false) throw const SyncDisabledException();
      return SyncCredentials.fromJson(data, _apiBase);
    } on ApiException catch (e) {
      if (e.statusCode == 404) throw const SyncDisabledException();
      rethrow;
    }
  }
}

/// Hands the SDK a cached token, fetching a new one when it is close to
/// expiring or the service has rejected it.
class CachedSyncAuthenticator implements Authenticator {
  CachedSyncAuthenticator(
    this._source, {
    SyncCredentials? initial,
    DateTime Function()? clock,
    this.refreshBefore = const Duration(seconds: 60),
  }) : _cached = initial,
       _clock = clock ?? DateTime.now;

  final SyncTokenSource _source;
  final DateTime Function() _clock;

  /// A token this close to expiry is replaced rather than handed out.
  final Duration refreshBefore;

  SyncCredentials? _cached;
  Future<SyncCredentials>? _inflight;

  /// Fetches made so far (for tests and diagnostics).
  int fetchCount = 0;

  @override
  Future<String> resolveCredentials(Future<void> abortSignal) async {
    final cached = _cached;
    if (cached != null &&
        cached.expiresAt.isAfter(_clock().toUtc().add(refreshBefore))) {
      return cached.token;
    }
    final fresh = await (_inflight ??= _fetch());
    return fresh.token;
  }

  Future<SyncCredentials> _fetch() async {
    try {
      fetchCount++;
      final c = await _source.fetch();
      _cached = c;
      return c;
    } finally {
      _inflight = null;
    }
  }

  @override
  void invalidateCredentials() => _cached = null;
}
