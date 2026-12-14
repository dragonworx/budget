import 'dart:async';
import 'dart:convert';

import 'package:budget_client/data/api_client.dart';
import 'package:budget_client/sync/sync_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

SyncCredentials creds(String token, DateTime expiresAt, {String user = 'u1'}) =>
    SyncCredentials(
      token: token,
      expiresAt: expiresAt,
      endpoint: 'https://app.example/powersync/',
      userId: user,
    );

class FakeSource implements SyncTokenSource {
  FakeSource(this.next);
  Future<SyncCredentials> Function() next;
  int calls = 0;

  @override
  Future<SyncCredentials> fetch() {
    calls++;
    return next();
  }
}

void main() {
  group('resolveSyncEndpoint', () {
    final api = Uri.parse('https://app.example/');

    test('a path resolves against the API origin, with a trailing slash', () {
      expect(
        resolveSyncEndpoint('/powersync/', api),
        'https://app.example/powersync/',
      );
      // Without the slash the SDK would resolve sync/stream beside it.
      expect(
        resolveSyncEndpoint('/powersync', api),
        'https://app.example/powersync/',
      );
    });

    test('keeps an explicit port and drops query and fragment', () {
      expect(
        resolveSyncEndpoint('/powersync/', Uri.parse('http://localhost:8080/')),
        'http://localhost:8080/powersync/',
      );
      expect(
        resolveSyncEndpoint('https://sync.example/x?a=1#f', api),
        'https://sync.example/x/',
      );
    });

    test('an absolute endpoint wins over the API origin', () {
      expect(
        resolveSyncEndpoint('http://127.0.0.1:8090', api),
        'http://127.0.0.1:8090/',
      );
    });

    test('rejects anything that is not http(s)', () {
      expect(
        () => resolveSyncEndpoint('ws://x.example/', api),
        throwsFormatException,
      );
    });
  });

  group('apiBaseUri', () {
    final page = Uri.parse('https://app.example/streams/abc/timeline?x=1');

    test('same origin (empty base): the page origin root', () {
      expect(apiBaseUri('', page).toString(), 'https://app.example/');
    });

    test('a separate API origin', () {
      expect(
        apiBaseUri('http://localhost:8080', page).toString(),
        'http://localhost:8080/',
      );
    });
  });

  group('SyncCredentials.fromJson', () {
    final base = Uri.parse('https://app.example/');

    test('parses a token response', () {
      final c = SyncCredentials.fromJson({
        'enabled': true,
        'token': 'jwt',
        'expiresAt': '2026-12-14T01:00:00.000Z',
        'endpoint': '/powersync/',
        'userId': 'u1',
      }, base);
      expect(c.token, 'jwt');
      expect(c.expiresAt, DateTime.utc(2026, 12, 14, 1));
      expect(c.expiresAt.isUtc, isTrue);
      expect(c.endpoint, 'https://app.example/powersync/');
      expect(c.userId, 'u1');
    });

    test('rejects a malformed response', () {
      for (final bad in <Map<String, dynamic>>[
        {},
        {
          'token': '',
          'expiresAt': '2026-12-14T01:00:00Z',
          'endpoint': '/p/',
          'userId': 'u',
        },
        {'token': 't', 'expiresAt': 'soon', 'endpoint': '/p/', 'userId': 'u'},
        {'token': 't', 'expiresAt': '2026-12-14T01:00:00Z', 'userId': 'u'},
        {'token': 't', 'expiresAt': '2026-12-14T01:00:00Z', 'endpoint': '/p/'},
      ]) {
        expect(
          () => SyncCredentials.fromJson(bad, base),
          throwsFormatException,
          reason: '$bad',
        );
      }
    });
  });

  group('ApiSyncTokenSource', () {
    ApiSyncTokenSource source(http.Response Function(http.Request) reply) =>
        ApiSyncTokenSource(
          ApiClient(httpClient: MockClient((r) async => reply(r)), baseUrl: ''),
          pageUri: Uri.parse('https://app.example/streams'),
        );

    test('fetches a token from /api/powersync/token', () async {
      late Uri asked;
      final c = await source((r) {
        asked = r.url;
        return http.Response(
          jsonEncode({
            'enabled': true,
            'token': 'jwt',
            'expiresAt': '2026-12-14T01:00:00Z',
            'endpoint': '/powersync/',
            'userId': 'u1',
          }),
          200,
        );
      }).fetch();
      expect(asked.path, '/api/powersync/token');
      expect(c.endpoint, 'https://app.example/powersync/');
    });

    test('a server with sync off says so', () async {
      expect(
        source((_) => http.Response('{"enabled":false}', 200)).fetch(),
        throwsA(isA<SyncDisabledException>()),
      );
    });

    test('a server without the route (404) has no sync', () async {
      expect(
        source((_) => http.Response('{"error":"not found"}', 404)).fetch(),
        throwsA(isA<SyncDisabledException>()),
      );
    });

    test('other failures are errors (retried by the caller)', () async {
      expect(
        source((_) => http.Response('{"error":"boom"}', 500)).fetch(),
        throwsA(isA<ApiException>()),
      );
    });
  });

  group('CachedSyncAuthenticator', () {
    final now = DateTime.utc(2026, 12, 14, 12);
    final never = Completer<void>().future;

    test('hands out the initial token while it is fresh', () async {
      final src = FakeSource(() async => creds('new', now));
      final auth = CachedSyncAuthenticator(
        src,
        initial: creds('first', now.add(const Duration(minutes: 10))),
        clock: () => now,
      );
      expect(await auth.resolveCredentials(never), 'first');
      expect(src.calls, 0);
    });

    test('fetches a new token close to expiry', () async {
      final src = FakeSource(
        () async => creds('new', now.add(const Duration(minutes: 15))),
      );
      final auth = CachedSyncAuthenticator(
        src,
        initial: creds('old', now.add(const Duration(seconds: 30))),
        clock: () => now,
      );
      expect(await auth.resolveCredentials(never), 'new');
      expect(await auth.resolveCredentials(never), 'new');
      expect(src.calls, 1);
    });

    test('a rejected token is not handed out again', () async {
      var n = 0;
      final src = FakeSource(
        () async => creds('t${++n}', now.add(const Duration(minutes: 15))),
      );
      final auth = CachedSyncAuthenticator(src, clock: () => now);
      expect(await auth.resolveCredentials(never), 't1');
      auth.invalidateCredentials();
      expect(await auth.resolveCredentials(never), 't2');
    });

    test('concurrent callers share one fetch', () async {
      final gate = Completer<SyncCredentials>();
      final src = FakeSource(() => gate.future);
      final auth = CachedSyncAuthenticator(src, clock: () => now);
      final a = auth.resolveCredentials(never);
      final b = auth.resolveCredentials(never);
      gate.complete(creds('one', now.add(const Duration(minutes: 15))));
      expect(await a, 'one');
      expect(await b, 'one');
      expect(src.calls, 1);
    });

    test('a failed fetch is retried on the next call', () async {
      var fail = true;
      final src = FakeSource(() async {
        if (fail) throw StateError('offline');
        return creds('ok', now.add(const Duration(minutes: 15)));
      });
      final auth = CachedSyncAuthenticator(src, clock: () => now);
      await expectLater(auth.resolveCredentials(never), throwsStateError);
      fail = false;
      expect(await auth.resolveCredentials(never), 'ok');
    });
  });
}
