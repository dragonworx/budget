import 'package:postgres/postgres.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../auth/google_verifier.dart';
import '../auth/jwks_cache.dart';
import '../auth/middleware.dart';
import '../auth/session_store.dart';
import '../config.dart';
import '../auth/authz_middleware.dart';
import '../db_scope.dart';
import '../realtime/event_bus.dart';
import 'live.dart';
import '../hardening/client_ip.dart';
import '../hardening/lifecycle.dart';
import '../hardening/logging.dart';
import '../hardening/rate_limit.dart';
import '../hardening/security_headers.dart';
import 'streams.dart';
import 'admin.dart';
import 'sharing.dart';
import 'auth.dart';
import 'json_helpers.dart';
import 'events.dart';
import 'legacy_aliases.dart';
import 'variables.dart';
import 'prefs.dart';
import '../domain/formulas.dart';
import '../domain/variable_service.dart';
import '../powersync/api.dart';
import '../powersync/keys.dart';
import '../powersync/proxy.dart';

Handler buildHandler(Session base, Config config,
    {GoogleIdTokenVerifier? verifier,
    EventBus? bus,
    LiveSettings liveSettings = const LiveSettings(),
    SessionStore? sessions,
    Log? log,
    Lifecycle? lifecycle,
    Future<Map<String, Object?>> Function()? readiness,
    PowerSyncKeys? powersyncKeys,
    PowerSyncProxy? powersyncProxy}) {
  final conn = base is ScopedDb ? base : ScopedDb(base);
  final root = Router();
  log ??= Log();
  lifecycle ??= Lifecycle();
  sessions ??= SessionStore(conn,
      secret: config.sessionSecret,
      ttl: Duration(days: config.sessionTtlDays),
      cacheTtl: config.sessionCacheTtl);
  final lc = lifecycle;

  // Readiness: DB reachable, realtime listener up, not draining. Used by
  // Compose healthchecks and Caddy's active health checks.
  root.get('/ready', (Request request) async {
    if (lc.draining) return jsonError(503, 'draining', details: {'ok': false});
    final Map<String, Object?> status;
    try {
      status = readiness != null
          ? await readiness().timeout(const Duration(seconds: 3))
          : (await conn
              .execute('SELECT 1')
              .then((_) => {'ok': true, 'db': true}));
    } catch (e) {
      return jsonError(503, 'not ready', details: {'ok': false, 'db': false});
    }
    return status['ok'] == true
        ? jsonOk(status)
        : jsonError(503, 'not ready', details: status);
  });

  root.get('/health', (Request request) async {
    try {
      await conn.execute('SELECT 1');
      return jsonOk({'ok': true});
    } catch (_) {
      return jsonError(503, 'database unavailable');
    }
  });
  root.mount(
      '/api/auth',
      buildAuthApi(
        config: config,
        db: conn,
        sessions: sessions,
        verifier: verifier ??
            GoogleIdTokenVerifier(
              clientId: config.googleClientId,
              jwks: JwksCache(httpJwksFetcher()),
            ),
      ).call);
  final streamsApi = buildStreamsApi(conn);
  attachStreamSharingRoutes(streamsApi, conn, config);
  root.mount('/api/streams', streamsApi.call);
  root.mount('/api/invites', buildInvitesApi(conn, config).call);
  root.mount('/api/admin', buildAdminApi(conn, config, sessions).call);
  root.mount('/api/events', eventsRouter(conn).call);
  root.mount('/api/variables', buildVariablesApi(conn).call);
  root.mount('/api/prefs', buildPrefsApi(conn).call);
  // Device sync (docs/powersync.md): tokens and the keys that verify them.
  root.mount('/api/powersync', buildPowerSyncApi(config, powersyncKeys).call);
  final liveApi = buildLiveApi(conn, sessions, bus, settings: liveSettings);
  root.mount('/api/live', liveApi.call);
  // Deprecated: SSE lived at GET /api/events before the Streams/Events
  // rename; tabs still running an older build reconnect here.
  root.mount('/api/events', liveApi.call);

  return const Pipeline()
      .addMiddleware(requestLogging(
          log, ClientIpResolver(config.trustedProxies),
          quiet: (r) => r.url.path == 'health' || r.url.path == 'ready'))
      .addMiddleware(securityHeaders(hsts: config.secureCookies))
      .addMiddleware(corsMiddleware(config))
      .addMiddleware(lc.middleware())
      // /powersync/* goes straight to the PowerSync Service (it checks the
      // token itself); everything after this is the API's own pipeline.
      .addMiddleware(powersyncProxy?.middleware() ?? _passThrough)
      .addMiddleware(noStoreApi())
      .addMiddleware(_errorMiddleware(log))
      .addMiddleware(rateLimitMiddleware(
          auth: RateLimiter(config.rateLimitAuthPerMinute),
          general: RateLimiter(config.rateLimitPerMinute)))
      .addMiddleware(csrfMiddleware(config))
      .addMiddleware(removedApi(removedApiPrefixes))
      .addMiddleware(legacyApiAliases())
      .addMiddleware(authMiddleware(sessions))
      .addMiddleware(
          authzMiddleware(conn, featureVariables: config.featureVariables))
      .addHandler(root.call);
}

Handler _passThrough(Handler inner) => inner;

Middleware _errorMiddleware(Log log) {
  return (Handler inner) {
    return (Request request) async {
      try {
        return await inner(request);
      } on FormatException catch (e) {
        return jsonError(400, e.message);
      } on FormulaFieldException catch (e) {
        // Spec 010: a formula field that doesn't resolve (also from a
        // re-resolution inside a write's transaction).
        return jsonError(400, e.error.message, details: e.details);
      } on VariableException catch (e) {
        return jsonError(e.status, e.message, details: e.details);
      } catch (e, st) {
        final id = requestInfoOf(request)?.id;
        log.error('unhandled', {
          'reqId': id,
          'method': request.method,
          'path': '/${request.url.path}',
          'error': e.toString(),
          'stack': st.toString().split('\n').take(8).join('\n'),
        });
        return jsonError(500, 'internal server error',
            details: {'requestId': id});
      }
    };
  };
}

/// API route families that no longer exist. A browser tab still running an
/// older client build calls them; it gets 410 with a "please reload" message
/// (which old builds show as is) instead of a bare 404.
const removedApiPrefixes = ['/api/projects', '/api/accounts'];

Middleware removedApi(List<String> prefixes) {
  return (Handler inner) {
    return (Request request) {
      final path = '/${request.url.path}';
      final gone = prefixes.any((p) => path == p || path.startsWith('$p/'));
      if (!gone) return inner(request);
      return jsonError(410, 'Budgie was updated. Please reload the page.',
          details: {'code': 'client_outdated'});
    };
  };
}

/// API responses are live data: never let a browser, proxy or CDN cache them
/// (a cached GET after a delete makes the deleted item reappear on reload).
/// No `no-transform`: the front proxy (Caddy `encode`) may compress them
/// (a 35-year /balance is megabytes of repetitive JSON); compression doesn't
/// change the decoded body. The SSE stream (/api/live) keeps `no-transform`
/// (Caddy's `encode` passes such responses through) so it stays unbuffered.
Middleware noStoreApi() {
  return (Handler inner) {
    return (Request request) async {
      final response = await inner(request);
      final path = '/${request.url.path}';
      if (!path.startsWith('/api') && path != '/health' && path != '/ready') {
        return response;
      }
      return response.change(headers: {
        'cache-control': path == '/api/live'
            ? 'no-store, no-cache, must-revalidate, max-age=0, no-transform'
            : 'no-store, no-cache, must-revalidate, max-age=0',
        'pragma': 'no-cache',
        'expires': '0',
      });
    };
  };
}
