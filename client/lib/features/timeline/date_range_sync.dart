import 'dart:async';

import '../../data/repositories.dart';
import '../../state/app_prefs.dart';
import 'date_range.dart';

/// Keeps the shared date range (timeline, charts, Events list) on the
/// server as well as in this browser, so the choice survives the browser
/// losing its local storage (cleared site data, Safari evicting
/// script-written storage, an installed web app's separate storage, a new
/// device).
///
/// This browser's copy shows at once; the server's copy, when it arrives,
/// replaces it unless the range was changed here since: on this page, or
/// earlier without reaching the server (then this browser's copy is sent).
/// A change is kept in this browser at once and sent to the server once it
/// has been still for [saveDelay] (a chart drag is many changes).
class DateRangeSync {
  DateRangeSync({
    required this.repo,
    required this.userId,
    this.prefs = appPrefs,
    this.saveDelay = const Duration(milliseconds: 800),
  });

  final PrefsRepository repo;

  /// The signed-in user (marks whose change has not reached the server).
  final String? userId;
  final AppPrefs prefs;
  final Duration saveDelay;

  Timer? _saveTimer;
  bool _changedHere = false;
  bool _disposed = false;

  String get _owner => userId ?? '';

  /// A change made in this browser has not been confirmed by the server.
  bool get _unsynced => prefs.getString(PrefKeys.dateRangeUnsynced) == _owner;

  /// This browser's copy (All time when none).
  DateRange loadLocal({DateTime? now}) => loadDateRange(prefs: prefs, now: now);

  /// Reconciles this browser's copy with the server's. Returns the
  /// server's range when it should replace what is shown (this browser's
  /// copy becomes it too); null when this browser's copy stands. This
  /// browser's copy is sent instead when the server has none, or a change
  /// made here never reached it.
  Future<DateRange?> fetch({DateTime? now}) async {
    final StoredDateRange? remote;
    try {
      remote = await repo.loadDateRange();
    } catch (_) {
      return null; // offline / failed: keep this browser's copy
    }
    if (_disposed || _changedHere) return null;
    final local = StoredDateRange.load(prefs: prefs);
    if (local != null && (remote == null || _unsynced)) {
      if (local == remote) {
        prefs.remove(PrefKeys.dateRangeUnsynced);
      } else {
        unawaited(_push(local));
      }
      return null;
    }
    if (remote == null || remote == local) return null;
    remote.save(prefs: prefs);
    return remote.resolve(now: now);
  }

  /// [range] was chosen here: kept in this browser now, sent to the server
  /// once the range has been still for [saveDelay].
  void changed(DateRange range) {
    if (_disposed) return;
    _changedHere = true;
    StoredDateRange.of(range).save(prefs: prefs);
    prefs.setString(PrefKeys.dateRangeUnsynced, _owner);
    _saveTimer?.cancel();
    _saveTimer = Timer(saveDelay, flush);
  }

  /// Sends a waiting change now. [keepalive]: the page is being hidden or
  /// left, so the request must outlive it.
  void flush({bool keepalive = false}) {
    final timer = _saveTimer;
    if (timer == null) return;
    timer.cancel();
    _saveTimer = null;
    final local = StoredDateRange.load(prefs: prefs);
    if (local != null) unawaited(_push(local, keepalive: keepalive));
  }

  Future<void> _push(StoredDateRange range, {bool keepalive = false}) async {
    try {
      await repo.saveDateRange(range, keepalive: keepalive);
    } catch (_) {
      return; // still marked: the next start sends it again
    }
    // A keepalive request is never confirmed: it stays marked and the next
    // start sends it again (the same value, so harmless). Otherwise it is
    // unmarked, unless the range changed again while it was on its way.
    if (keepalive) return;
    if (_unsynced && StoredDateRange.load(prefs: prefs) == range) {
      prefs.remove(PrefKeys.dateRangeUnsynced);
    }
  }

  /// Sends a waiting change (it must outlive the page) and stops.
  void dispose() {
    flush(keepalive: true);
    _disposed = true;
  }
}
