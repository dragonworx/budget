import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';
import 'package:postgres/postgres.dart';

import '../auth/jwks_cache.dart' show b64uEncodeInt, b64uInt;

/// A token that lets one user's device sync through the PowerSync Service.
class SyncToken {
  const SyncToken(this.token, this.expiresAt);
  final String token;
  final DateTime expiresAt;
}

/// The RS256 keys that sign PowerSync tokens.
///
/// One key signs; it is created on first start and kept in Postgres
/// (`powersync_keys`, migration 040), so every API replica signs with the
/// same key and publishes the same JWKS. Retired keys stay published for
/// [retiredKeyGrace] so tokens they signed keep working until they expire.
///
/// To rotate: `UPDATE powersync_keys SET retired_at = now() WHERE retired_at
/// IS NULL`, then restart the API (the first replica up creates a new key).
class PowerSyncKeys {
  PowerSyncKeys(
    this._db, {
    required this.audience,
    required this.ttl,
    this.issuer = 'budget-api',
    DateTime Function()? clock,
    Random? random,
  })  : _clock = clock ?? DateTime.now,
        _random = random ?? Random.secure();

  final SessionExecutor _db;
  final String audience;
  final Duration ttl;
  final String issuer;
  final DateTime Function() _clock;
  final Random _random;

  static const retiredKeyGrace = Duration(days: 2);
  static const keyBits = 2048;

  /// Advisory lock so concurrently starting replicas create one key.
  static const _lockId = 4040040040;

  String? _kid;
  RSAPrivateKey? _signingKey;
  List<Map<String, Object?>> _published = const [];

  /// The active key's id (after [init]).
  String? get activeKid => _kid;

  /// Loads the keys, creating the first one when there is none.
  Future<void> init() async {
    await _db.runTx((tx) async {
      await tx.execute(
        Sql.named('SELECT pg_advisory_xact_lock(@id)'),
        parameters: {'id': _lockId},
      );
      final active = await tx
          .execute('SELECT 1 FROM powersync_keys WHERE retired_at IS NULL');
      if (active.isNotEmpty) return;
      final pair = _generate();
      final kid = _newKid();
      await tx.execute(
        Sql.named(
          "INSERT INTO powersync_keys (kid, alg, private_jwk, public_jwk) "
          "VALUES (@kid, 'RS256', @priv::jsonb, @pub::jsonb)",
        ),
        parameters: {
          'kid': kid,
          'priv': jsonEncode(_privateJwk(pair.privateKey)),
          'pub': jsonEncode(_publicJwk(pair.publicKey)),
        },
      );
    });
    await reload();
  }

  /// Re-reads the keys from the database.
  Future<void> reload() async {
    final rows = await _db.run((s) => s.execute(
          Sql.named(
            'SELECT kid, private_jwk::text, public_jwk::text, '
            'retired_at IS NOT NULL AS retired FROM powersync_keys '
            'WHERE retired_at IS NULL OR retired_at > now() - @grace::interval '
            'ORDER BY created_at DESC',
          ),
          parameters: {'grace': '${retiredKeyGrace.inSeconds} seconds'},
        ));
    final active = rows.where((r) => r[3] != true).firstOrNull;
    if (active == null) {
      throw StateError('no active PowerSync signing key (run init first)');
    }
    _kid = active[0] as String;
    _signingKey = _privateKeyFrom(
        jsonDecode(active[1] as String) as Map<String, dynamic>);
    _published = [
      for (final r in rows)
        {
          ...(jsonDecode(r[2] as String) as Map<String, dynamic>),
          'kid': r[0] as String,
          'alg': 'RS256',
          'use': 'sig',
        },
    ];
  }

  /// The public keys, as served at `/api/powersync/jwks`.
  Map<String, Object?> jwks() => {'keys': _published};

  /// A token for [userId]: `sub` is what the sync config reads as
  /// `auth.user_id()`.
  SyncToken sign(String userId) {
    final key = _signingKey;
    final kid = _kid;
    if (key == null || kid == null) {
      throw StateError('PowerSync signing keys are not loaded');
    }
    final now = _clock().toUtc();
    final iat = now.millisecondsSinceEpoch ~/ 1000;
    final exp = iat + ttl.inSeconds;
    String part(Map<String, Object?> json) =>
        _b64u(utf8.encode(jsonEncode(json)));
    final input = '${part({'alg': 'RS256', 'kid': kid, 'typ': 'JWT'})}.${part({
          'sub': userId,
          'aud': audience,
          'iss': issuer,
          'iat': iat,
          'exp': exp,
        })}';
    final signer = Signer('SHA-256/RSA')
      ..init(true, PrivateKeyParameter<RSAPrivateKey>(key));
    final sig =
        signer.generateSignature(Uint8List.fromList(ascii.encode(input)))
            as RSASignature;
    return SyncToken(
      '$input.${_b64u(sig.bytes)}',
      DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true),
    );
  }

  AsymmetricKeyPair<RSAPublicKey, RSAPrivateKey> _generate() {
    final seed =
        Uint8List.fromList(List<int>.generate(32, (_) => _random.nextInt(256)));
    final rnd = FortunaRandom()..seed(KeyParameter(seed));
    final gen = RSAKeyGenerator()
      ..init(ParametersWithRandom(
        RSAKeyGeneratorParameters(BigInt.from(65537), keyBits, 64),
        rnd,
      ));
    return gen.generateKeyPair();
  }

  String _newKid() {
    final d = _clock().toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    final suffix = List<String>.generate(
            4, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'))
        .join();
    return 'budget-${d.year}${two(d.month)}${two(d.day)}-$suffix';
  }
}

Map<String, Object?> _publicJwk(RSAPublicKey k) => {
      'kty': 'RSA',
      'n': b64uEncodeInt(k.modulus!),
      'e': b64uEncodeInt(k.publicExponent!),
    };

Map<String, Object?> _privateJwk(RSAPrivateKey k) => {
      'kty': 'RSA',
      'n': b64uEncodeInt(k.modulus!),
      'e': b64uEncodeInt(k.publicExponent!),
      'd': b64uEncodeInt(k.privateExponent!),
      'p': b64uEncodeInt(k.p!),
      'q': b64uEncodeInt(k.q!),
    };

RSAPrivateKey _privateKeyFrom(Map<String, dynamic> jwk) => RSAPrivateKey(
      b64uInt(jwk['n'] as String),
      b64uInt(jwk['d'] as String),
      b64uInt(jwk['p'] as String),
      b64uInt(jwk['q'] as String),
    );

String _b64u(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
