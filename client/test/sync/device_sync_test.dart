import 'dart:io';

import 'package:budget_client/sync/device_sync.dart';
import 'package:budget_client/sync/sync_auth.dart';
import 'package:budget_client/sync/sync_schema.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:powersync/powersync.dart';

/// Nothing listens here: connecting fails in the background and retries,
/// which these tests don't wait for.
const unreachable = 'http://127.0.0.1:9/powersync/';

class FakeTokens implements SyncTokenSource {
  FakeTokens(this.reply);
  Future<SyncCredentials> Function() reply;
  int calls = 0;

  @override
  Future<SyncCredentials> fetch() {
    calls++;
    return reply();
  }

  static Future<SyncCredentials> Function() forUser(String user) =>
      () async => SyncCredentials(
        token: 'jwt-$user',
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 15)),
        endpoint: unreachable,
        userId: user,
      );
}

class MemoryMarker implements SyncDataMarker {
  bool value = false;
  @override
  bool get isSet => value;
  @override
  void set() => value = true;
  @override
  void clear() => value = false;
}

Future<void> until(bool Function() ok, {String reason = ''}) async {
  final end = DateTime.now().add(const Duration(seconds: 10));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('timed out: $reason');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late Directory dir;
  late String path;
  late MemoryMarker marker;
  final syncs = <DeviceSync>[];
  var opens = 0;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('device_sync');
    path = '${dir.path}/sync.db';
    marker = MemoryMarker();
    opens = 0;
  });

  tearDown(() async {
    for (final s in syncs) {
      await s.dispose();
    }
    syncs.clear();
    await dir.delete(recursive: true);
  });

  DeviceSync make(
    FakeTokens tokens, {
    Duration retry = const Duration(milliseconds: 1),
  }) {
    final s = DeviceSync(
      tokens: tokens,
      marker: marker,
      open: () {
        opens++;
        return openSyncDatabase(path: path);
      },
      retryDelay: (_) => retry,
    );
    syncs.add(s);
    return s;
  }

  Future<int> streamRows(PowerSyncDatabase db) async =>
      (await db.get('SELECT count(*) AS n FROM streams'))['n'] as int;

  Future<String?> owner(PowerSyncDatabase db) async =>
      (await db.getOptional('SELECT user_id FROM $syncOwnerTable'))?['user_id']
          as String?;

  test('server without sync: the database is never opened', () async {
    final s = make(FakeTokens(() async => throw const SyncDisabledException()));
    await s.start('a');
    expect(s.state.value.phase, DeviceSyncPhase.disabled);
    expect(opens, 0);
    expect(s.database, isNull);
    expect(marker.isSet, isFalse);
  });

  test('a failed token fetch shows offline, then retries', () async {
    var n = 0;
    final s = make(
      FakeTokens(() async {
        if (++n == 1) throw const SocketException('offline');
        throw const SyncDisabledException();
      }),
    );
    await s.start('a');
    expect(s.state.value.phase, DeviceSyncPhase.offline);
    await until(
      () => s.state.value.phase == DeviceSyncPhase.disabled,
      reason: 'retry',
    );
    expect(n, 2);
  });

  test('stopping cancels a pending retry', () async {
    final tokens = FakeTokens(() async => throw const SocketException('x'));
    final s = make(tokens, retry: const Duration(milliseconds: 50));
    await s.start('a');
    await s.stop();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(tokens.calls, 1);
    expect(s.state.value.phase, DeviceSyncPhase.off);
  });

  test('start claims the database for the signed-in user', () async {
    final s = make(FakeTokens(FakeTokens.forUser('a')));
    await s.start('a');
    final db = s.database!;
    expect(await owner(db), 'a');
    expect(marker.isSet, isTrue);
    expect(s.userId, 'a');
    expect(s.state.value.phase, isNot(DeviceSyncPhase.disabled));
    expect(s.state.value.phase, isNot(DeviceSyncPhase.off));
  });

  test('another user signing in erases the previous copy first', () async {
    final tokens = FakeTokens(FakeTokens.forUser('a'));
    final s = make(tokens);
    await s.start('a');
    final db = s.database!;
    await db.execute("INSERT INTO streams (id, name) VALUES (uuid(), 'A1')");
    expect(await streamRows(db), 1);

    tokens.reply = FakeTokens.forUser('b');
    await s.start('b');
    expect(await streamRows(db), 0);
    expect(await owner(db), 'b');
  });

  test('the same user keeps their copy across sessions', () async {
    final s = make(FakeTokens(FakeTokens.forUser('a')));
    await s.start('a');
    final db = s.database!;
    await db.execute("INSERT INTO streams (id, name) VALUES (uuid(), 'A1')");
    await s.stop(clear: false);
    await s.start('a');
    expect(await streamRows(db), 1);
    expect(await owner(db), 'a');
  });

  test('signing out erases the copy', () async {
    final s = make(FakeTokens(FakeTokens.forUser('a')));
    await s.start('a');
    final db = s.database!;
    await db.execute("INSERT INTO streams (id, name) VALUES (uuid(), 'A1')");
    await s.stop();
    expect(await streamRows(db), 0);
    expect(await owner(db), isNull);
    expect(marker.isSet, isFalse);
    expect(s.state.value, DeviceSyncState.off);
  });

  test('a signed-out start erases a copy left by an earlier visit', () async {
    final first = make(FakeTokens(FakeTokens.forUser('a')));
    await first.start('a');
    await first.database!.execute(
      "INSERT INTO streams (id, name) VALUES (uuid(), 'A1')",
    );
    await first.dispose();
    syncs.remove(first);
    expect(marker.isSet, isTrue);

    // Next page load: the session has expired, so the app starts signed out.
    final later = make(FakeTokens(FakeTokens.forUser('a')));
    await later.stop();
    expect(marker.isSet, isFalse);
    expect(await streamRows(later.database!), 0);
  });

  test('signed out with nothing stored: nothing is opened', () async {
    final s = make(FakeTokens(FakeTokens.forUser('a')));
    await s.stop();
    expect(opens, 0);
  });

  test('sync turned off on the server mid-session: stops asking, keeps the '
      'copy', () async {
    var n = 0;
    final tokens = FakeTokens(() async {
      if (++n > 1) throw const SyncDisabledException();
      // About to expire, so the SDK asks for a fresh one straight away.
      return SyncCredentials(
        token: 'jwt-a',
        expiresAt: DateTime.now().toUtc().add(const Duration(seconds: 5)),
        endpoint: unreachable,
        userId: 'a',
      );
    });
    final s = make(tokens);
    await s.start('a');
    await until(
      () => s.state.value.phase == DeviceSyncPhase.disabled,
      reason: 'the SDK fetched a token and was told sync is off',
    );
    final asked = tokens.calls;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(tokens.calls, asked, reason: 'no more token requests');
    expect(s.state.value.phase, DeviceSyncPhase.disabled);
    expect(s.database!.currentStatus.connected, isFalse);
    expect(marker.isSet, isTrue, reason: 'the copy stays until sign-out');
    final owner = await s.database!.getOptional(
      'SELECT user_id FROM $syncOwnerTable',
    );
    expect(owner?['user_id'], 'a');

    // Signing out still erases it.
    await s.stop();
    expect(marker.isSet, isFalse);
  });

  test('a token for someone else does not touch the copy', () async {
    final s = make(FakeTokens(FakeTokens.forUser('b')));
    await s.start('a');
    expect(s.state.value.phase, DeviceSyncPhase.offline);
    expect(opens, 0);
  });

  group('DeviceSyncState.from', () {
    final t = DateTime.utc(2026, 12, 14);

    test('connected after the first sync: live', () {
      final s = DeviceSyncState.from(
        connected: true,
        connecting: false,
        hasSynced: true,
        lastSyncedAt: t,
      );
      expect(s.phase, DeviceSyncPhase.live);
      expect(s.lastSyncedAt, t);
    });

    test('connecting, or connected before the first sync: connecting', () {
      expect(
        DeviceSyncState.from(
          connected: false,
          connecting: true,
          hasSynced: false,
        ).phase,
        DeviceSyncPhase.connecting,
      );
      expect(
        DeviceSyncState.from(
          connected: true,
          connecting: false,
          hasSynced: false,
        ).phase,
        DeviceSyncPhase.connecting,
      );
    });

    test('neither: offline, with the error', () {
      final s = DeviceSyncState.from(
        connected: false,
        connecting: false,
        hasSynced: true,
        lastSyncedAt: t,
        error: 'boom',
      );
      expect(s.phase, DeviceSyncPhase.offline);
      expect(s.error, 'boom');
      expect(s.lastSyncedAt, t);
    });
  });
}
