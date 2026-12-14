import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:powersync/powersync.dart';

import '../sync/device_sync.dart';
import '../sync/sync_auth.dart';
import 'app_prefs.dart';
import 'auth_providers.dart';
import 'providers.dart';

/// Device sync runs in the browser build only (tests opt in).
final deviceSyncEnabledProvider = Provider<bool>((ref) => kIsWeb);

final deviceSyncProvider = Provider<DeviceSync>((ref) {
  final s = DeviceSync(
    tokens: ApiSyncTokenSource(ref.watch(apiClientProvider)),
    marker: const PrefsSyncDataMarker(),
  );
  ref.onDispose(s.dispose);
  return s;
});

final deviceSyncStateProvider = StateProvider<DeviceSyncState>(
  (ref) => DeviceSyncState.off,
);

/// The local copy of the signed-in user's data (null until it is open).
/// Read-only: changes go through the API.
final syncDatabaseProvider = Provider<PowerSyncDatabase?>((ref) {
  ref.watch(deviceSyncStateProvider);
  return ref.read(deviceSyncProvider).database;
});

/// Starts device sync on sign-in and stops it (erasing the copy) on
/// sign-out, mirroring its state into [deviceSyncStateProvider].
final deviceSyncControllerProvider = Provider<void>((ref) {
  if (!ref.watch(deviceSyncEnabledProvider)) return;
  final sync = ref.watch(deviceSyncProvider);
  void mirror() {
    final v = sync.state.value;
    Future.microtask(
      () => ref.read(deviceSyncStateProvider.notifier).state = v,
    );
  }

  sync.state.addListener(mirror);
  ref.onDispose(() => sync.state.removeListener(mirror));
  ref.listen(authProvider, (_, next) {
    // Not yet known (loading or the config call failed): leave it be.
    if (!next.hasValue) return;
    final user = next.value?.user;
    if (user != null) {
      sync.start(user.id);
    } else {
      sync.stop(clear: true);
    }
  }, fireImmediately: true);
});

class PrefsSyncDataMarker implements SyncDataMarker {
  const PrefsSyncDataMarker();

  static const key = 'deviceSync.holdsData';

  @override
  bool get isSet => appPrefs.getBool(key) ?? false;

  @override
  void set() => appPrefs.setBool(key, true);

  @override
  void clear() => appPrefs.remove(key);
}
