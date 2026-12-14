import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';

import '../api/json_helpers.dart';

/// Same-origin access to the PowerSync Service: devices call
/// `/powersync/<path>` on the app's own origin and this forwards the request
/// (streaming the response) to the service. One origin keeps CORS, TLS,
/// cookies and firewalls simple; the service still checks every request's
/// token itself.
class PowerSyncProxy {
  PowerSyncProxy(String serviceUrl, {http.Client Function()? clientFactory})
      : _upstream = serviceUrl.replaceAll(RegExp(r'/+$'), ''),
        _clientFactory = clientFactory ?? http.Client.new;

  final String _upstream;
  final http.Client Function() _clientFactory;

  /// First path segment this proxy answers.
  static const prefix = 'powersync';

  /// The service paths the PowerSync SDK calls; anything else is 404.
  static const paths = {
    'sync/stream',
    'sync/checkpoint-request',
    'write-checkpoint2.json',
  };

  static const _requestHeaders = [
    'authorization',
    'content-type',
    'accept',
    'user-agent',
    'x-user-agent',
  ];
  static const _responseHeaders = [
    'content-type',
    'www-authenticate',
    'retry-after'
  ];

  /// Largest request body forwarded (the SDK sends small JSON documents).
  static const maxBodyBytes = 1 << 20;

  /// Time allowed for the service to answer with headers.
  static const headersTimeout = Duration(seconds: 30);

  final _open = <http.Client>{};
  bool _closed = false;

  /// Requests (streams included) currently being forwarded.
  int get openCount => _open.length;

  /// Handles `/powersync/*`; passes every other request to the next handler.
  Middleware middleware() => (inner) => (request) {
        final seg = request.url.pathSegments;
        if (seg.isEmpty || seg.first != prefix) return inner(request);
        return handle(request);
      };

  Future<Response> handle(Request request) async {
    final rest = request.url.pathSegments.skip(1).join('/');
    if (!paths.contains(rest)) return jsonError(404, 'not found');
    // The SDK only GETs and POSTs (a HEAD's body would never be read, so its
    // upstream connection would never be released).
    if (request.method != 'GET' && request.method != 'POST') {
      return jsonError(405, 'method not allowed');
    }
    if (_closed) return _unavailable();

    final Uint8List? body;
    if (request.method == 'GET') {
      body = null;
    } else {
      body = await _readBody(request);
      if (body == null) return jsonError(413, 'request body too large');
    }

    final query = request.url.hasQuery ? '?${request.url.query}' : '';
    final out =
        http.Request(request.method, Uri.parse('$_upstream/$rest$query'))
          ..followRedirects = false;
    for (final h in _requestHeaders) {
      final v = request.headers[h];
      if (v != null) out.headers[h] = v;
    }
    // Bodies pass through untouched, so ask for them uncompressed.
    out.headers['accept-encoding'] = 'identity';
    if (body != null) out.bodyBytes = body;

    final client = _clientFactory();
    _open.add(client);
    final http.StreamedResponse res;
    try {
      res = await client.send(out).timeout(headersTimeout);
    } catch (_) {
      _release(client);
      return _unavailable();
    }

    // Forward the body chunk by chunk; when the device goes away (or the
    // service ends the stream) the upstream connection closes with it.
    late final StreamController<List<int>> body$;
    StreamSubscription<List<int>>? sub;
    body$ = StreamController<List<int>>(
      onListen: () {
        sub = res.stream.listen(
          body$.add,
          onError: (Object _) => body$.close(),
          onDone: body$.close,
        );
      },
      onPause: () => sub?.pause(),
      onResume: () => sub?.resume(),
      onCancel: () async {
        await sub?.cancel();
        _release(client);
      },
    );
    unawaited(body$.done.whenComplete(() => _release(client)));

    return Response(
      res.statusCode,
      body: body$.stream,
      headers: {
        for (final h in _responseHeaders)
          if (res.headers[h] != null) h: res.headers[h]!,
        // Never cache, compress or buffer a sync stream on the way out.
        'cache-control': 'no-store, no-transform',
        'x-accel-buffering': 'no',
      },
      context: {'shelf.io.buffer_output': false},
    );
  }

  /// Ends every forwarded request (server shutdown: devices reconnect to
  /// another replica) and refuses new ones.
  void closeAll() {
    _closed = true;
    for (final c in _open.toList()) {
      c.close();
    }
    _open.clear();
  }

  void _release(http.Client client) {
    if (_open.remove(client)) client.close();
  }

  static Future<Uint8List?> _readBody(Request request) async {
    final declared = request.contentLength;
    if (declared != null && declared > maxBodyBytes) return null;
    final buf = BytesBuilder(copy: false);
    await for (final chunk in request.read()) {
      buf.add(chunk);
      if (buf.length > maxBodyBytes) return null;
    }
    return buf.takeBytes();
  }

  static Response _unavailable() => jsonError(
        502,
        'The sync service is unreachable right now',
        details: {'code': 'sync_unavailable'},
      ).change(headers: {'retry-after': '5', 'cache-control': 'no-store'});
}
