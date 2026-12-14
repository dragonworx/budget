import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:powersync/powersync.dart';

import 'sync_auth.dart';
import 'sync_schema.dart';

/// What this device's copy of the user's data is doing.
enum DeviceSyncPhase {
  /// Signed out (or not started).
  off,

  /// The server has no device sync: the app runs on the API alone.
  disabled,

  /// Connecting, or downloading the first copy.
  connecting,

  /// Up to date; changes arrive as they happen.
  live,

  /// Can't reach the sync service right now; retrying.
  offline,
}

@immutable
class DeviceSyncState {
  const DeviceSyncState(this.phase, {this.lastSyncedAt, this.error});

  static const off = DeviceSyncState(DeviceSyncPhase.off);

  final DeviceSyncPhase phase;

  /// When the copy last caught up with the server.
  final DateTime? lastSyncedAt;
  final Object? error;

  /// From the SDK's status (while signed in and connecting / connected).
  factory DeviceSyncState.fromStatus(SyncStatus s) => DeviceSyncState.from(
    connected: s.connected,
    connecting: s.connecting,
    hasSynced: s.hasSynced ?? false,
    lastSyncedAt: s.lastSyncedAt,
    error: s.anyError,
  );

  /// Live once connected and caught up; connecting until then; else
  /// offline (the SDK keeps retrying).
  factory DeviceSyncState.from({
    required bool connected,
    required bool connecting,
    required bool hasSynced,
    DateTime? lastSyncedAt,
    Object? error,
  }) {
    if (connected && hasSynced) {
      return DeviceSyncState(DeviceSyncPhase.live, lastSyncedAt: lastSyncedAt);
    }
    if (connected || connecting) {
      return DeviceSyncState(
        DeviceSyncPhase.connecting,
        lastSyncedAt: lastSyncedAt,
      );
    }
    return DeviceSyncState(
      DeviceSyncPhase.offline,
      lastSyncedAt: lastSyncedAt,
      error: error,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is DeviceSyncState &&
      other.phase == phase &&
      other.lastSyncedAt == lastSyncedAt &&
      other.error?.toString() == error?.toString();

  @override
  int get hashCode => Object.hash(phase, lastSyncedAt, error?.toString());

  @override
  String toString() => 'DeviceSyncState(${phase.name}, $lastSyncedAt)';
}

/// Remembers (across page loads) that this browser holds a synced copy, so a
/// signed-out start can erase it without opening the database every time.
abstract interface class SyncDataMarker {
  bool get isSet;
  void set();
  void clear();
}

typedef OpenSyncDatabase = Future<PowerSyncDatabase> Function();

/// The browser's synced SQLite database (web: IndexedDB / OPFS through
/// `web/powersync_db.worker.js` and `web/sqlite3.wasm`).
Future<PowerSyncDatabase> openSyncDatabase({
  String path = 'budget-sync.db',
}) async {
  final db = PowerSyncDatabase(schema: syncSchema, path: path);
  await db.initialize();
  return db;
}

/// Keeps a local SQLite copy of the signed-in user's data in sync through
/// PowerSync (download only: writes go through the API).
///
/// [start] on sign-in, [stop] on sign-out. Operations run one at a time. When
/// another user signs in, the previous user's copy is erased before anything
/// syncs; signing out erases it too.
class DeviceSync {
  DeviceSync({
    required this._tokens,
    required this._marker,
    OpenSyncDatabase? open,
    Duration Function(int attempt)? retryDelay,
  }) : _open = open ?? openSyncDatabase,
       _retryDelay = retryDelay ?? defaultRetryDelay;

  final SyncTokenSource _tokens;
  final SyncDataMarker _marker;
  final OpenSyncDatabase _open;
  final Duration Function(int attempt) _retryDelay;

  final state = ValueNotifier<DeviceSyncState>(DeviceSyncState.off);

  PowerSyncDatabase? _db;
  StreamSubscription<SyncStatus>? _statusSub;
  String? _userId;
  bool _connected = false;
  int _generation = 0;
  int _attempt = 0;
  Timer? _retry;
  bool _disposed = false;
  Future<void> _queue = Future<void>.value();

  /// The local database once opened (null before the first sign-in).
  PowerSyncDatabase? get database => _db;

  /// The user whose data is syncing (null when stopped).
  String? get userId => _userId;

  /// 2 s, 4 s, 8 s … capped at a minute.
  static Duration defaultRetryDelay(int attempt) =>
      Duration(seconds: min(60, 2 << min(attempt, 5)));

  /// Starts (or keeps) syncing [userId]'s data.
  Future<void> start(String userId) => _serial(() => _start(userId));

  /// Stops syncing; with [clear] (sign-out), erases this device's copy.
  Future<void> stop({bool clear = true}) => _serial(() => _stop(clear));

  Future<void> dispose() async {
    _disposed = true;
    _retry?.cancel();
    await _queue;
    await _statusSub?.cancel();
    await _db?.close();
    state.dispose();
  }

  Future<void> _start(String userId) async {
    if (_disposed) return;
    if (_userId == userId && _connected) return;
    _retry?.cancel();
    final gen = ++_generation;
    _userId = userId;
    _connected = false;
    _set(const DeviceSyncState(DeviceSyncPhase.connecting));

    final SyncCredentials first;
    try {
      first = await _tokens.fetch();
    } on SyncDisabledException {
      _set(const DeviceSyncState(DeviceSyncPhase.disabled));
      return;
    } catch (e) {
      // Offline or the API is restarting: try again shortly.
      _set(DeviceSyncState(DeviceSyncPhase.offline, error: e));
      _scheduleRetry(gen, userId);
      return;
    }
    if (gen != _generation) return;
    if (first.userId != userId) {
      // The session changed hands meanwhile; the auth listener restarts us.
      _set(const DeviceSyncState(DeviceSyncPhase.offline));
      return;
    }

    final PowerSyncDatabase db;
    try {
      db = await _database();
      if (gen != _generation) return;
      await _claim(db, userId);
      // Once connected, the SDK reconnects by itself (and asks for fresh
      // tokens) whenever the connection drops.
      final tokens = _DisabledWatch(
        _tokens,
        () => unawaited(_serial(() => _disable(gen))),
      );
      await db.connect(
        connector: ConnectRequest.downloadOnly(
          endpoint: first.endpoint,
          authenticator: CachedSyncAuthenticator(tokens, initial: first),
        ),
      );
    } catch (e) {
      debugPrint('device sync: $e');
      _set(DeviceSyncState(DeviceSyncPhase.offline, error: e));
      _scheduleRetry(gen, userId);
      return;
    }
    if (gen != _generation) return;
    _connected = true;
    _attempt = 0;
    _set(DeviceSyncState.fromStatus(db.currentStatus));
  }

  Future<void> _stop(bool clear) async {
    _generation++;
    _retry?.cancel();
    _userId = null;
    _connected = false;
    var db = _db;
    if (db == null && clear && _marker.isSet) {
      // A copy left from an earlier visit (e.g. the session expired).
      db = await _database();
    }
    if (db != null) {
      if (clear) {
        await db.disconnectAndClear();
        _marker.clear();
      } else {
        await db.disconnect();
      }
    }
    _set(DeviceSyncState.off);
  }

  /// The server turned device sync off while this device was syncing: stop
  /// (the SDK would otherwise ask for a token every few seconds) and keep the
  /// copy until sign-out. The next sign-in or page load asks again.
  Future<void> _disable(int gen) async {
    if (gen != _generation) return;
    _generation++;
    _retry?.cancel();
    _connected = false;
    await _db?.disconnect();
    _set(const DeviceSyncState(DeviceSyncPhase.disabled));
  }

  /// Makes [db] hold [userId]'s data only: anything else is erased first.
  Future<void> _claim(PowerSyncDatabase db, String userId) async {
    final row = await db.getOptional('SELECT user_id FROM $syncOwnerTable');
    if (row?['user_id'] == userId) {
      _marker.set();
      return;
    }
    await db.disconnectAndClear();
    await db.execute(
      'INSERT INTO $syncOwnerTable (id, user_id) VALUES (uuid(), ?)',
      [userId],
    );
    _marker.set();
  }

  Future<PowerSyncDatabase> _database() async {
    final existing = _db;
    if (existing != null) return existing;
    final db = await _open();
    _db = db;
    _statusSub = db.statusStream.listen((s) {
      if (_userId != null && _connected) _set(DeviceSyncState.fromStatus(s));
    });
    return db;
  }

  void _scheduleRetry(int gen, String userId) {
    _retry?.cancel();
    final delay = _retryDelay(_attempt++);
    _retry = Timer(delay, () {
      if (gen == _generation && !_disposed) unawaited(start(userId));
    });
  }

  void _set(DeviceSyncState s) {
    if (_disposed) return;
    state.value = s;
  }

  Future<void> _serial(Future<void> Function() op) {
    final next = _queue.then((_) => op()).catchError((Object e, StackTrace st) {
      debugPrint('device sync: $e');
      _set(DeviceSyncState(DeviceSyncPhase.offline, error: e));
    });
    _queue = next;
    return next;
  }
}

/// Reports a "sync is off" answer to a token request made by the SDK.
class _DisabledWatch implements SyncTokenSource {
  _DisabledWatch(this._inner, this._onDisabled);

  final SyncTokenSource _inner;
  final void Function() _onDisabled;

  @override
  Future<SyncCredentials> fetch() async {
    try {
      return await _inner.fetch();
    } on SyncDisabledException {
      _onDisabled();
      rethrow;
    }
  }
}
