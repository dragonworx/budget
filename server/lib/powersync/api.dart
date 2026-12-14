import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../api/json_helpers.dart';
import '../auth/middleware.dart';
import '../config.dart';
import 'keys.dart';

/// Public path of the JWKS (the PowerSync Service fetches it, signed out).
const powersyncJwksPath = '/api/powersync/jwks';

/// `/api/powersync/*`:
/// - `GET /token`: a short-lived token for the signed-in user, and where to
///   sync (`endpoint`); `{enabled: false}` when sync isn't configured (200,
///   not 404: the client reads a 404 as "this page is outdated").
/// - `GET /jwks`: the public keys the PowerSync Service verifies tokens with
///   (404 when sync isn't configured).
Router buildPowerSyncApi(Config config, PowerSyncKeys? keys) {
  final router = Router();

  router.get('/token', (Request request) {
    final auth = requireAuth(request);
    if (keys == null) return jsonOk({'enabled': false});
    final t = keys.sign(auth.user.id);
    return jsonOk({
      'enabled': true,
      'token': t.token,
      'expiresAt': t.expiresAt.toIso8601String(),
      'endpoint': config.powersyncEndpoint,
      'userId': auth.user.id,
    });
  });

  router.get('/jwks', (Request request) {
    if (keys == null) {
      return jsonError(404, 'device sync is not enabled',
          details: {'code': 'sync_disabled'});
    }
    return Response.ok(
      jsonEncode(keys.jwks()),
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  });

  return router;
}
