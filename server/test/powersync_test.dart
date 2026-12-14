// Device sync through PowerSync (docs/powersync.md).
//
// - Proxy and config: no database.
// - Keys, routes, migration 040 and provisioning: DB-backed
//   (TEST_DATABASE_URL, default local budget_test); skipped without Postgres.
// - Live: who downloads what, through a running API and PowerSync Service
//   that share TEST_DATABASE_URL's database. Skipped unless
//   POWERSYNC_E2E_API is that API's URL (see docs/powersync.md, Testing).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:budget_server/auth/jwks_cache.dart';
import 'package:budget_server/auth/session_store.dart';
import 'package:budget_server/config.dart';
import 'package:budget_server/db.dart';
import 'package:budget_server/powersync/keys.dart';
import 'package:budget_server/powersync/provision.dart';
import 'package:budget_server/powersync/proxy.dart';
import 'package:budget_server/repo/user_repo.dart';
import 'package:pointycastle/export.dart';
import 'package:postgres/postgres.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'authz/harness.dart';

final testDbUrl = Platform.environment['TEST_DATABASE_URL'] ??
    'postgres://budget:budget@127.0.0.1:5432/budget_test';

Future<Connection?> openTestDb() async {
  try {
    final c =
        await openConnection(Config(databaseUrl: testDbUrl, host: '', port: 0));
    await applyMigrations(c, migrationsDir: 'migrations');
    return c;
  } catch (_) {
    return null;
  }
}

/// Verifies [token] against [jwks] (RS256) and returns its claims.
Map<String, dynamic> verifiedClaims(String token, Map<String, Object?> jwks) {
  final parts = token.split('.');
  expect(parts, hasLength(3));
  final header = jsonDecode(utf8.decode(b64uDecode(parts[0])));
  expect(header['alg'], 'RS256');
  expect(header['typ'], 'JWT');
  final key = parseJwks(jsonEncode(jwks))[header['kid']];
  expect(key, isNotNull, reason: 'kid ${header['kid']} is not published');
  final verifier = Signer('SHA-256/RSA')
    ..init(false, PublicKeyParameter<RSAPublicKey>(key!));
  final ok = verifier.verifySignature(
      Uint8List.fromList(ascii.encode('${parts[0]}.${parts[1]}')),
      RSASignature(Uint8List.fromList(b64uDecode(parts[2]))));
  expect(ok, isTrue, reason: 'signature');
  return jsonDecode(utf8.decode(b64uDecode(parts[1]))) as Map<String, dynamic>;
}

void main() {
  group('PowerSyncProxy', () {
    late HttpServer upstream;
    late List<HttpRequest> seen;
    late PowerSyncProxy proxy;

    setUp(() async {
      seen = [];
      upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        seen.add(req);
        final res = req.response;
        switch (req.uri.path) {
          case '/sync/stream':
            await utf8.decoder.bind(req).join();
            res.headers.contentType =
                ContentType('application', 'x-ndjson', charset: 'utf-8');
            res.headers.set('x-internal', 'secret');
            res.bufferOutput = false;
            // Lines until the proxy hangs up (or 'end' was asked for).
            final end = req.uri.queryParameters['end'] == '1';
            try {
              for (var i = 0; i < (end ? 3 : 1000); i++) {
                res.write('{"line":$i}\n');
                await res.flush();
                await Future<void>.delayed(const Duration(milliseconds: 10));
              }
              await res.close();
            } catch (_) {
              // The proxy hung up.
            }
          case '/write-checkpoint2.json':
            res.statusCode = 401;
            res.headers.set('www-authenticate', 'Token');
            res.write('{"error":"expired"}');
            await res.close();
          default:
            res.statusCode = 500;
            await res.close();
        }
      });
      proxy = PowerSyncProxy('http://127.0.0.1:${upstream.port}/');
    });

    tearDown(() async {
      proxy.closeAll();
      await upstream.close(force: true);
    });

    Request req(String method, String path,
            {Map<String, String> headers = const {}, Object? body}) =>
        Request(method, Uri.parse('http://app.example$path'),
            headers: headers, body: body);

    test('streams the service response through, line by line', () async {
      final res = await proxy.handle(req('POST', '/powersync/sync/stream?end=1',
          headers: {
            'authorization': 'Token abc',
            'content-type': 'application/json',
            'accept': 'application/x-ndjson',
            'x-user-agent': 'powersync-dart/2',
            'cookie': 'budget_session=SECRET',
            'x-forwarded-for': '203.0.113.9',
          },
          body: '{"buckets":[]}'));
      expect(res.statusCode, 200);
      expect(res.headers['content-type'], startsWith('application/x-ndjson'));
      expect(res.headers['cache-control'], 'no-store, no-transform');
      expect(res.headers['x-internal'], isNull);
      expect(res.context['shelf.io.buffer_output'], isFalse);
      final lines = await res
          .read()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .toList();
      expect(lines, ['{"line":0}', '{"line":1}', '{"line":2}']);

      // Only what the service needs is forwarded: never the session cookie.
      final h = seen.single.headers;
      expect(h.value('authorization'), 'Token abc');
      expect(h.value('x-user-agent'), 'powersync-dart/2');
      expect(h.value('accept-encoding'), 'identity');
      expect(h.value('cookie'), isNull);
      expect(h.value('x-forwarded-for'), isNull);
      expect(proxy.openCount, 0);
    });

    test('passes status and auth challenge through (GET with query)', () async {
      final res = await proxy
          .handle(req('GET', '/powersync/write-checkpoint2.json?client_id=c1'));
      expect(res.statusCode, 401);
      expect(res.headers['www-authenticate'], 'Token');
      expect(await res.readAsString(), '{"error":"expired"}');
      expect(seen.single.uri.query, 'client_id=c1');
    });

    test('a device hanging up closes the upstream connection', () async {
      // dart:io's HttpServer does not notice a peer closing mid-response, so
      // this upstream is a raw socket that speaks just enough HTTP/1.1 to
      // stream chunks until the proxy closes the TCP connection.
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final peerClosed = Completer<void>();
      server.listen((sock) {
        var answered = false;
        Timer? ticker;
        void closed() {
          ticker?.cancel();
          if (!peerClosed.isCompleted) peerClosed.complete();
        }

        sock.listen((data) {
          if (answered ||
              !latin1.decode(data, allowInvalid: true).contains('\r\n\r\n')) {
            return;
          }
          answered = true;
          sock.write('HTTP/1.1 200 OK\r\n'
              'content-type: application/x-ndjson\r\n'
              'transfer-encoding: chunked\r\n\r\n');
          var i = 0;
          ticker = Timer.periodic(const Duration(milliseconds: 10), (_) {
            final line = '{"line":${i++}}\n';
            sock.write('${line.length.toRadixString(16)}\r\n$line\r\n');
          });
        }, onDone: closed, onError: (Object _) => closed());
      });

      final raw = PowerSyncProxy('http://127.0.0.1:${server.port}');
      addTearDown(raw.closeAll);
      final res = await raw.handle(
          req('POST', '/powersync/sync/stream', body: '{"buckets":[]}'));
      final first = Completer<void>();
      final sub = res.read().listen((_) {
        if (!first.isCompleted) first.complete();
      });
      await first.future;
      expect(raw.openCount, 1);
      await sub.cancel();
      expect(raw.openCount, 0);
      await peerClosed.future.timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the upstream connection stayed open'));
    });

    test('closeAll ends open streams and refuses new requests', () async {
      final res = await proxy.handle(
          req('POST', '/powersync/sync/stream', body: '{"buckets":[]}'));
      final done = res.read().drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      proxy.closeAll();
      await done.timeout(const Duration(seconds: 5));
      final after = await proxy.handle(
          req('POST', '/powersync/sync/stream', body: '{"buckets":[]}'));
      expect(after.statusCode, 502);
    });

    test('only the SDK paths and methods are forwarded', () async {
      expect(
          (await proxy
                  .handle(req('GET', '/powersync/api/admin/v1/diagnostics')))
              .statusCode,
          404);
      expect((await proxy.handle(req('GET', '/powersync/'))).statusCode, 404);
      expect(
          (await proxy.handle(req('DELETE', '/powersync/sync/stream')))
              .statusCode,
          405);
      expect(seen, isEmpty);
    });

    test('an oversized body is refused before it is forwarded', () async {
      final big = 'x' * (PowerSyncProxy.maxBodyBytes + 1);
      final res =
          await proxy.handle(req('POST', '/powersync/sync/stream', body: big));
      expect(res.statusCode, 413);
      expect(seen, isEmpty);
    });

    test('the service down: 502 with retry-after', () async {
      await upstream.close(force: true);
      final res = await proxy.handle(
          req('POST', '/powersync/sync/stream', body: '{"buckets":[]}'));
      expect(res.statusCode, 502);
      expect(res.headers['retry-after'], '5');
      expect(await res.readAsString(), contains('sync_unavailable'));
      expect(proxy.openCount, 0);
    });

    test('as middleware: only /powersync/* is taken', () async {
      final h = proxy.middleware()((r) => Response.ok('api'));
      expect(await (await h(req('GET', '/api/streams'))).readAsString(), 'api');
      expect(await (await h(req('GET', '/powersyncx'))).readAsString(), 'api');
      expect((await h(req('GET', '/powersync/nope'))).statusCode, 404);
    });
  });

  group('Config', () {
    test('sync is off unless the service URL is set', () {
      final off = Config.fromEnvironment({});
      expect(off.powersyncEnabled, isFalse);
      expect(off.powersyncProvisioning, isFalse);
      expect(off.powersyncEndpoint, '/powersync/');
      expect(off.powersyncAudience, 'budget-powersync');
      expect(off.powersyncTokenTtl, const Duration(minutes: 15));
      off.validate();

      final on = Config.fromEnvironment({
        'POWERSYNC_SERVICE_URL': 'http://powersync:8080/',
        'POWERSYNC_SOURCE_PASSWORD': 'a',
        'POWERSYNC_STORAGE_PASSWORD': 'b',
        'POWERSYNC_TOKEN_TTL_SECONDS': '600',
      });
      expect(on.powersyncServiceUrl, 'http://powersync:8080');
      expect(on.powersyncEnabled, isTrue);
      expect(on.powersyncProvisioning, isTrue);
      expect(on.powersyncTokenTtl, const Duration(minutes: 10));
      on.validate();
    });

    test('passwords alone never provision (sync must be on)', () {
      final c = Config.fromEnvironment({
        'POWERSYNC_SOURCE_PASSWORD': 'a',
        'POWERSYNC_STORAGE_PASSWORD': 'b',
      });
      expect(c.powersyncProvisioning, isFalse);
    });

    test('refuses a bad service URL or token lifetime', () {
      Config cfg(String url, int ttl) => Config(
          databaseUrl: '',
          host: '',
          port: 0,
          powersyncServiceUrl: url,
          powersyncTokenTtl: Duration(seconds: ttl));
      expect(() => cfg('powersync:8080', 900).validate(), throwsStateError);
      expect(() => cfg('http://p:8080', 30).validate(), throwsStateError);
      expect(() => cfg('http://p:8080', 86401).validate(), throwsStateError);
      cfg('https://p.example', 86400).validate();
    });
  });

  group('DB-backed', () {
    Connection? conn;
    setUpAll(() async => conn = await openTestDb());
    tearDownAll(() async => conn?.close());

    test('migration 040 publishes exactly the synced tables', () async {
      if (conn == null) return markTestSkipped('no test DB');
      final tables = await PowerSyncProvisioning(conn!).publishedTables();
      expect(tables, [
        'public.categories',
        'public.events',
        'public.occurrence_overrides',
        'public.scenarios',
        'public.skipped_occurrences',
        'public.stream_shares',
        'public.stream_views',
        'public.streams',
        'public.variables',
      ]);
    });

    group('PowerSyncKeys', () {
      PowerSyncKeys keys({DateTime Function()? clock}) => PowerSyncKeys(conn!,
          audience: 'budget-powersync',
          ttl: const Duration(minutes: 15),
          clock: clock);

      test('one active key, shared by every replica', () async {
        if (conn == null) return markTestSkipped('no test DB');
        final replicas = [keys(), keys(), keys()];
        await Future.wait(replicas.map((k) => k.init()));
        final active = await conn!
            .execute('SELECT kid FROM powersync_keys WHERE retired_at IS NULL');
        expect(active, hasLength(1));
        for (final k in replicas) {
          expect(k.activeKid, active.first[0]);
        }
        // Public halves only.
        for (final jwk in (replicas.first.jwks()['keys'] as List)
            .cast<Map<String, Object?>>()) {
          expect(jwk.keys, containsAll(['kty', 'n', 'e', 'kid', 'alg', 'use']));
          expect(jwk.keys, isNot(contains('d')));
          expect(jwk.keys, isNot(contains('p')));
          expect(jwk['alg'], 'RS256');
        }
      });

      test('signs RS256 tokens the JWKS verifies', () async {
        if (conn == null) return markTestSkipped('no test DB');
        final now = DateTime.utc(2026, 12, 14, 1, 2, 3);
        final k = keys(clock: () => now);
        await k.init();
        final t = k.sign('user-1');
        final claims = verifiedClaims(t.token, k.jwks());
        expect(claims['sub'], 'user-1');
        expect(claims['aud'], 'budget-powersync');
        expect(claims['iss'], 'budget-api');
        expect(claims['iat'], now.millisecondsSinceEpoch ~/ 1000);
        expect(claims['exp'], claims['iat'] + 900);
        expect(t.expiresAt, now.add(const Duration(minutes: 15)));
        // Another replica (fresh load from the DB) verifies it too.
        final other = keys();
        await other.init();
        verifiedClaims(t.token, other.jwks());
      });

      test('a retired key stays published for two days, then goes', () async {
        if (conn == null) return markTestSkipped('no test DB');
        final k = keys();
        await k.init();
        final old = k.activeKid!;
        final token = k.sign('user-1').token;
        await conn!.execute(
            Sql.named(
                "UPDATE powersync_keys SET retired_at = now() WHERE kid = @k"),
            parameters: {'k': old});
        final next = keys();
        await next.init();
        expect(next.activeKid, isNot(old));
        verifiedClaims(token, next.jwks());
        verifiedClaims(next.sign('user-1').token, next.jwks());

        await conn!.execute(
            Sql.named(
                "UPDATE powersync_keys SET retired_at = now() - interval '3 days' "
                'WHERE kid = @k'),
            parameters: {'k': old});
        await next.reload();
        final kids =
            (next.jwks()['keys'] as List).map((j) => (j as Map)['kid']);
        expect(kids, isNot(contains(old)));
      });
    });

    group('routes', () {
      final h = Harness('ps.authtest.example', powersync: true);
      final off = Harness('psoff.authtest.example');
      setUpAll(() async {
        await h.open();
        await off.open();
      });
      tearDownAll(() async {
        await h.close();
        await off.close();
      });

      test('GET /api/powersync/token: signed in only; a token for me',
          () async {
        if (!h.ok) return markTestSkipped('no test DB');
        expect((await h.call('GET', '/api/powersync/token')).status, 401);
        final r = await h.call('GET', '/api/powersync/token', as: 'me');
        expect(r.status, 200, reason: '${r.json}');
        expect(r.json['enabled'], isTrue);
        expect(r.json['endpoint'], '/powersync/');
        final me = await h.userId('me');
        expect(r.json['userId'], me);
        expect(DateTime.parse(r.json['expiresAt'] as String).isUtc, isTrue);
        final claims =
            verifiedClaims(r.json['token'] as String, h.syncKeys!.jwks());
        expect(claims['sub'], me);
        expect(r.headers['cache-control'], contains('no-store'));
      });

      test('GET /api/powersync/jwks: public', () async {
        if (!h.ok) return markTestSkipped('no test DB');
        final r = await h.call('GET', '/api/powersync/jwks');
        expect(r.status, 200);
        expect((r.json['keys'] as List), isNotEmpty);
        // Signed in works too (a browser with a cookie).
        expect(
            (await h.call('GET', '/api/powersync/jwks', as: 'me')).status, 200);
      });

      test('sync off: the token route says so, no keys are published',
          () async {
        if (!off.ok) return markTestSkipped('no test DB');
        final r = await off.call('GET', '/api/powersync/token', as: 'me');
        expect(r.status, 200);
        expect(r.json, {'enabled': false});
        expect((await off.call('GET', '/api/powersync/jwks')).status, 404);
      });

      test('CORS lets a separate web origin send the SDK headers', () async {
        if (!h.ok) return markTestSkipped('no test DB');
        final r = await h.call('OPTIONS', '/powersync/sync/stream',
            headers: {'access-control-request-method': 'POST'});
        expect(r.headers['access-control-allow-headers'],
            allOf(contains('Authorization'), contains('X-User-Agent')));
      });
    });

    group('provisioning', () {
      // Test-only names: roles are shared by every database on the server.
      PowerSyncProvisioning provision() => PowerSyncProvisioning(conn!,
          sourceRole: 'powersync_role_t',
          storageRole: 'powersync_storage_t',
          storageDatabase: 'powersync_storage_t');

      tearDownAll(() async {
        if (conn == null) return;
        await conn!.execute('DROP DATABASE IF EXISTS powersync_storage_t',
            queryMode: QueryMode.simple);
        for (final r in ['powersync_role_t', 'powersync_storage_t']) {
          final exists = await conn!.execute(
              Sql.named('SELECT 1 FROM pg_roles WHERE rolname = @r'),
              parameters: {'r': r});
          if (exists.isEmpty) continue;
          await conn!.execute('DROP OWNED BY $r');
          await conn!.execute('DROP ROLE $r');
        }
      });

      Future<Connection> connectAs(String role, String password,
          [String? database]) {
        final base = Uri.parse(testDbUrl);
        return Connection.open(
          Endpoint(
            host: base.host,
            port: base.hasPort ? base.port : 5432,
            database: database ?? base.path.replaceFirst('/', ''),
            username: role,
            password: password,
          ),
          settings: const ConnectionSettings(sslMode: SslMode.disable),
        );
      }

      test('roles, read-only grants and storage database; idempotent',
          () async {
        if (conn == null) return markTestSkipped('no test DB');
        final super_ = await conn!.execute(
            'SELECT rolsuper FROM pg_roles WHERE rolname = current_user');
        if (super_.first[0] != true) {
          return markTestSkipped('test DB user is not a superuser');
        }
        await provision().run(sourcePassword: 'src-1', storagePassword: 'st-1');
        // Again, with new passwords: the new ones apply.
        final warnings = await provision()
            .run(sourcePassword: 'src-2', storagePassword: 'st-2');
        final wal = (await conn!.execute('SHOW wal_level')).first[0];
        expect(warnings.isEmpty, wal == 'logical');

        final roles = await conn!.execute(
            "SELECT rolname, rolreplication, rolcanlogin, rolsuper FROM pg_roles "
            "WHERE rolname IN ('powersync_role_t', 'powersync_storage_t') "
            'ORDER BY 1');
        expect(roles.map((r) => r.toList()).toList(), [
          ['powersync_role_t', true, true, false],
          ['powersync_storage_t', false, true, false],
        ]);

        final src = await connectAs('powersync_role_t', 'src-2');
        try {
          // The published tables: readable. Anything else: not.
          await src.execute('SELECT count(*) FROM events');
          await src.execute('SELECT count(*) FROM stream_shares');
          for (final t in ['sessions', 'users', 'invites', 'audit_log']) {
            await expectLater(src.execute('SELECT 1 FROM $t LIMIT 1'),
                throwsA(isA<ServerException>()),
                reason: '$t must not be readable');
          }
          await expectLater(
              src.execute("DELETE FROM events WHERE id = gen_random_uuid()"),
              throwsA(isA<ServerException>()));
        } finally {
          await src.close();
        }
        await expectLater(
            connectAs('powersync_role_t', 'src-1'), throwsA(anything),
            reason: 'the old password no longer works');

        final st = await connectAs(
            'powersync_storage_t', 'st-2', 'powersync_storage_t');
        try {
          final owner = await st
              .execute('SELECT pg_get_userbyid(datdba) FROM pg_database '
                  'WHERE datname = current_database()');
          expect(owner.first[0], 'powersync_storage_t');
          await st.execute('CREATE TABLE t (x int)');
        } finally {
          await st.close();
        }
      });

      test('names must be plain identifiers', () {
        if (conn == null) return markTestSkipped('no test DB');
        expect(() => PowerSyncProvisioning(conn!, sourceRole: 'x; DROP'),
            throwsArgumentError);
      });

      test('refuses empty passwords', () async {
        if (conn == null) return markTestSkipped('no test DB');
        expect(provision().run(sourcePassword: '', storagePassword: 'x'),
            throwsArgumentError);
      });
    });
  });

  group('live PowerSync', () {
    final api = Platform.environment['POWERSYNC_E2E_API'];
    const domain = 'pse2e.example';
    Connection? conn;
    final sessions = <String, String>{};
    final ids = <String, String>{};

    setUpAll(() async {
      if (api == null) return;
      conn = await openTestDb();
      if (conn == null) return;
      await conn!.execute(Sql.named('DELETE FROM users WHERE email LIKE @d'),
          parameters: {'d': '%@$domain'});
      final store = SessionStore(conn!,
          secret: Platform.environment['SESSION_SECRET'] ??
              Config.devSessionSecret);
      for (final who in ['owner', 'viewer', 'editor']) {
        final u = await UserRepo(conn!).ensure('$who@$domain', isAdmin: false);
        ids[who] = u.id;
        sessions[who] = await store.create(u.id);
      }
    });

    tearDownAll(() async {
      await conn?.execute(Sql.named('DELETE FROM users WHERE email LIKE @d'),
          parameters: {'d': '%@$domain'});
      await conn?.close();
    });

    String? skip() => api == null
        ? 'set POWERSYNC_E2E_API (docs/powersync.md, Testing)'
        : (conn == null ? 'no test DB' : null);

    Future<({int status, dynamic json})> call(
        String method, String path, String who,
        [Object? body]) async {
      final client = HttpClient();
      try {
        final req = await client.openUrl(method, Uri.parse('$api$path'));
        req.headers.set('cookie', 'budget_session=${sessions[who]}');
        req.headers.set('x-requested-with', 'budget');
        if (body != null) {
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode(body));
        }
        final res = await req.close();
        final text = await utf8.decodeStream(res);
        return (
          status: res.statusCode,
          json: text.isEmpty ? null : jsonDecode(text)
        );
      } finally {
        client.close(force: true);
      }
    }

    Future<String> token(String who) async {
      final r = await call('GET', '/api/powersync/token', who);
      expect(r.status, 200, reason: '${r.json}');
      expect(r.json['enabled'], isTrue, reason: 'is sync on in that API?');
      return r.json['token'] as String;
    }

    /// Everything [token] may download right now: table -> id -> row.
    Future<Map<String, Map<String, Map<String, dynamic>>>> download(
        String? token) async {
      final client = HttpClient();
      try {
        final req =
            await client.postUrl(Uri.parse('$api/powersync/sync/stream'));
        if (token != null) req.headers.set('authorization', 'Token $token');
        req.headers.contentType = ContentType.json;
        req.headers.set('accept', 'application/x-ndjson');
        req.write(jsonEncode({
          'buckets': [],
          'include_checksum': true,
          'raw_data': true,
          'client_id': 'server-e2e',
          'streams': {'include_defaults': true, 'subscriptions': []},
        }));
        final res = await req.close();
        if (res.statusCode != 200) {
          throw HttpException(
              '${res.statusCode} ${await utf8.decodeStream(res)}');
        }
        // Per bucket (a row can leave one bucket and enter another).
        final buckets = <String, Map<String, Map<String, dynamic>>>{};
        await for (final line in res
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 20))) {
          if (line.isEmpty) continue;
          final m = jsonDecode(line) as Map<String, dynamic>;
          if (m['data'] case final Map<String, dynamic> data) {
            final b = buckets.putIfAbsent(data['bucket'] as String, () => {});
            for (final op in (data['data'] as List).cast<Map>()) {
              final key = '${op['object_type']}/${op['object_id']}';
              switch (op['op']) {
                case 'PUT':
                  b[key] =
                      jsonDecode(op['data'] as String) as Map<String, dynamic>;
                case 'REMOVE':
                  b.remove(key);
                case 'CLEAR':
                  b.clear();
              }
            }
          }
          if (m.containsKey('checkpoint_complete')) break;
        }
        final out = <String, Map<String, Map<String, dynamic>>>{};
        for (final b in buckets.values) {
          for (final e in b.entries) {
            final [table, id] = e.key.split('/');
            out.putIfAbsent(table, () => {})[id] = e.value;
          }
        }
        return out;
      } finally {
        client.close(force: true);
      }
    }

    // The service caches the API's JWKS and refetches it when a token names
    // a key it has not seen (a new or rotated key, as the keys tests above
    // leave behind): wait for that, as a device's SDK does by retrying.
    setUpAll(() async {
      if (skip() != null) return;
      final end = DateTime.now().add(const Duration(seconds: 20));
      while (true) {
        try {
          await download(await token('owner'));
          return;
        } on HttpException catch (e) {
          if (!e.message.startsWith('401') || DateTime.now().isAfter(end)) {
            rethrow;
          }
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
      }
    });

    /// Downloads until [ok] holds (replication takes a moment).
    Future<Map<String, Map<String, Map<String, dynamic>>>> eventually(
        String who,
        bool Function(Map<String, Map<String, Map<String, dynamic>>>) ok,
        {String reason = ''}) async {
      final end = DateTime.now().add(const Duration(seconds: 30));
      while (true) {
        final rows = await download(await token(who));
        if (ok(rows)) return rows;
        if (DateTime.now().isAfter(end)) {
          fail('$who never saw: $reason\nlast: ${jsonEncode(rows)}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
    }

    bool has(Map<String, Map<String, Map<String, dynamic>>> rows, String table,
            String id) =>
        rows[table]?.containsKey(id) ?? false;

    test('each person downloads only what they may see, until unshared',
        () async {
      final why = skip();
      if (why != null) return markTestSkipped(why);
      final s = await call('POST', '/api/streams', 'owner',
          {'name': 'Synced', 'seedDate': '2026-12-01', 'seedBalance': '12.30'});
      expect(s.status, 201, reason: '${s.json}');
      final sid = s.json['id'] as String;
      final e = await call(
          'POST', '/api/streams/$sid/events', 'owner', Harness.tx('Rent'));
      expect(e.status, 201, reason: '${e.json}');
      final eid = e.json['id'] as String;
      final skip_ = await call('PUT', '/api/events/$eid/skips/2026-01-01',
          'owner', {'skipped': true});
      expect(skip_.status, 200, reason: '${skip_.json}');
      final ov = await call('PUT', '/api/events/$eid/overrides/2026-01-01',
          'owner', {'amount': '15', 'direction': 'credit'});
      expect(ov.status, 200, reason: '${ov.json}');
      final v = await call('POST', '/api/variables', 'owner',
          {'name': 'rent', 'value': '1200', 'unit': 'money'});
      expect(v.status, 201, reason: '${v.json}');

      final mine = await eventually(
          'owner',
          (r) =>
              has(r, 'streams', sid) &&
              has(r, 'events', eid) &&
              has(r, 'skipped_occurrences', '$eid:2026-01-01') &&
              has(r, 'occurrence_overrides', '$eid:2026-01-01') &&
              has(r, 'variables', v.json['id'] as String),
          reason: 'own stream, event, skip, override and variable');
      expect(mine['occurrence_overrides']!['$eid:2026-01-01']!['direction'],
          'credit');
      expect(mine['streams']![sid]!['seed_balance'], '12.3');
      expect(mine['events']![eid]!['stream_id'], sid);
      expect(mine['categories']?.values.map((c) => c['stream_id']),
          everyElement(sid));

      // Not shared yet: the others get none of it.
      final before = await download(await token('viewer'));
      expect(has(before, 'streams', sid), isFalse);
      expect(has(before, 'events', eid), isFalse);
      expect(before['variables'] ?? {}, isEmpty);

      for (final (who, role) in [('viewer', 'viewer'), ('editor', 'editor')]) {
        final inv = await call('POST', '/api/streams/$sid/invites', 'owner',
            {'email': '$who@$domain', 'role': role});
        expect(inv.json['status'], 'added', reason: '${inv.json}');
      }
      final viewerShare = '$sid:${ids['viewer']}';
      final editorShare = '$sid:${ids['editor']}';
      final shared = await eventually(
          'viewer',
          (r) =>
              has(r, 'streams', sid) &&
              has(r, 'events', eid) &&
              has(r, 'skipped_occurrences', '$eid:2026-01-01') &&
              has(r, 'occurrence_overrides', '$eid:2026-01-01') &&
              has(r, 'stream_shares', viewerShare),
          reason: 'the shared stream');
      expect(shared['stream_shares']![viewerShare]!['role'], 'viewer');
      // Not the other members' rows, nor the owner's variables.
      expect(has(shared, 'stream_shares', editorShare), isFalse);
      expect(shared['variables'] ?? {}, isEmpty);
      // The owner sees every member.
      await eventually(
          'owner',
          (r) =>
              has(r, 'stream_shares', viewerShare) &&
              has(r, 'stream_shares', editorShare),
          reason: 'members of my stream');

      final revoke = await call(
          'DELETE', '/api/streams/$sid/shares/${ids['viewer']}', 'owner');
      expect(revoke.status, anyOf(200, 204), reason: '${revoke.json}');
      await eventually(
          'viewer',
          (r) =>
              !has(r, 'streams', sid) &&
              !has(r, 'events', eid) &&
              !has(r, 'skipped_occurrences', '$eid:2026-01-01') &&
              !has(r, 'occurrence_overrides', '$eid:2026-01-01') &&
              !has(r, 'stream_shares', viewerShare),
          reason: 'nothing of the stream once unshared');
      // The editor still has it.
      await eventually('editor', (r) => has(r, 'events', eid),
          reason: 'still shared');
    });

    test('the sync service refuses missing or forged tokens', () async {
      final why = skip();
      if (why != null) return markTestSkipped(why);
      await expectLater(download(null), throwsA(isA<HttpException>()));
      // Right shape, unknown key.
      final real = await token('owner');
      final parts = real.split('.');
      final forged =
          '${parts[0]}.${parts[1]}.${parts[2].split('').reversed.join()}';
      await expectLater(download(forged), throwsA(isA<HttpException>()));
    });
  });
}
