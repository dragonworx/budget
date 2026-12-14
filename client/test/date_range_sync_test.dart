// The shared date range is kept on the server too, so it survives this
// browser losing its local storage (e.g. across a deploy).
import 'dart:async';

import 'package:budget_client/boot/page_stub.dart' as page;
import 'package:budget_client/data/api_client.dart';
import 'package:budget_client/data/repositories.dart';
import 'package:budget_client/features/timeline/date_range.dart';
import 'package:budget_client/features/timeline/date_range_sync.dart';
import 'package:budget_client/state/app_prefs.dart';
import 'package:flutter_test/flutter_test.dart';

DateTime d(int y, int m, int day) => DateTime(y, m, day);

/// In-memory `/api/prefs`.
class _Prefs extends PrefsRepository {
  _Prefs([this.server]) : super(ApiClient());

  StoredDateRange? server;
  final saves = <(StoredDateRange, bool)>[];
  bool failLoad = false;
  bool failSave = false;

  /// Holds the next save until completed (null: at once).
  Completer<void>? saveGate;

  @override
  Future<StoredDateRange?> loadDateRange() async {
    if (failLoad) throw ApiException('down', statusCode: 503);
    return server;
  }

  @override
  Future<void> saveDateRange(
    StoredDateRange range, {
    bool keepalive = false,
  }) async {
    saves.add((range, keepalive));
    await saveGate?.future;
    if (failSave) throw ApiException('down', statusCode: 503);
    server = range;
  }
}

const _uid = 'u1';
final _now = d(2026, 12, 14);

DateRangeSync _sync(_Prefs repo, {String? userId = _uid}) =>
    DateRangeSync(repo: repo, userId: userId);

String? get _marker => appPrefs.getString(PrefKeys.dateRangeUnsynced);

void main() {
  setUp(page.clearLocal);

  group('StoredDateRange', () {
    test('round-trips relative, Custom and Daily ranges', () {
      for (final r in [
        DateRange.allTime,
        DateRange.fromPreset(DateRangePreset.thisWeek, _now),
        DateRange.fromDates(d(2026, 9, 3), d(2026, 9, 10), _now),
        DateRange.forDay(d(2026, 11, 10)),
      ]) {
        final s = StoredDateRange.of(r);
        expect(StoredDateRange.fromJson(s.toJson()), s);
        expect(s.resolve(now: _now), r, reason: '$r');
      }
      expect(
        StoredDateRange.of(
          DateRange.fromPreset(DateRangePreset.thisMonth, _now),
        ).toJson(),
        {'preset': 'thisMonth', 'from': null, 'to': null},
      );
    });

    test('unknown or missing JSON reads as nothing saved', () {
      expect(StoredDateRange.fromJson(null), isNull);
      expect(StoredDateRange.fromJson({'preset': 'fortnight'}), isNull);
      expect(StoredDateRange.fromJson('thisWeek'), isNull);
    });
  });

  group('DateRangeSync', () {
    test('browser storage wiped (e.g. after a deploy): the server copy comes '
        'back and is kept in this browser again', () async {
      final repo = _Prefs(const StoredDateRange(DateRangePreset.thisWeek));
      final sync = _sync(repo);
      expect(sync.loadLocal(now: _now), DateRange.allTime);
      final r = await sync.fetch(now: _now);
      expect(r, DateRange.fromPreset(DateRangePreset.thisWeek, _now));
      expect(loadDateRange(now: _now), r);
      expect(repo.saves, isEmpty);
    });

    test('the server copy wins over an older one in this browser', () async {
      saveDateRange(DateRange.fromPreset(DateRangePreset.thisMonth, _now));
      final repo = _Prefs(
        const StoredDateRange(
          DateRangePreset.custom,
          from: '2026-09-03',
          to: '2026-09-10',
        ),
      );
      final r = await _sync(repo).fetch(now: _now);
      expect(r, DateRange.fromDates(d(2026, 9, 3), d(2026, 9, 10), _now));
      expect(loadDateRange(now: _now), r);
    });

    test('same as the server: nothing to show or send', () async {
      saveDateRange(DateRange.fromPreset(DateRangePreset.lastWeek, _now));
      final repo = _Prefs(const StoredDateRange(DateRangePreset.lastWeek));
      expect(await _sync(repo).fetch(now: _now), isNull);
      expect(repo.saves, isEmpty);
    });

    test('never saved on the server: this browser\'s copy is sent', () async {
      saveDateRange(DateRange.fromPreset(DateRangePreset.thisWeek, _now));
      final repo = _Prefs();
      expect(await _sync(repo).fetch(now: _now), isNull);
      expect(
        repo.saves.single.$1,
        const StoredDateRange(DateRangePreset.thisWeek),
      );
      await Future<void>.delayed(Duration.zero);
      expect(repo.server, const StoredDateRange(DateRangePreset.thisWeek));
    });

    test('nothing anywhere: All time, nothing sent', () async {
      final repo = _Prefs();
      final sync = _sync(repo);
      expect(sync.loadLocal(now: _now), DateRange.allTime);
      expect(await sync.fetch(now: _now), isNull);
      expect(repo.saves, isEmpty);
    });

    test('offline: this browser\'s copy stands', () async {
      saveDateRange(DateRange.fromPreset(DateRangePreset.thisWeek, _now));
      final repo = _Prefs(const StoredDateRange(DateRangePreset.lastMonth))
        ..failLoad = true;
      expect(await _sync(repo).fetch(now: _now), isNull);
      expect(
        loadDateRange(now: _now),
        DateRange.fromPreset(DateRangePreset.thisWeek, _now),
      );
    });

    // testWidgets: timers run on the test's fake clock ([WidgetTester.pump]).
    testWidgets('a change is saved here at once and on the server once still', (
      tester,
    ) async {
      final repo = _Prefs();
      final sync = _sync(repo);
      // A chart drag: many changes in a row.
      sync.changed(DateRange.fromDates(d(2026, 12, 1), d(2026, 12, 3)));
      await tester.pump(const Duration(milliseconds: 300));
      sync.changed(DateRange.fromDates(d(2026, 12, 1), d(2026, 12, 9)));
      expect(
        loadDateRange(now: _now),
        DateRange.fromDates(d(2026, 12, 1), d(2026, 12, 9), _now),
      );
      expect(_marker, _uid);
      await tester.pump(sync.saveDelay - const Duration(milliseconds: 1));
      expect(repo.saves, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(repo.saves, [
        (
          const StoredDateRange(
            DateRangePreset.custom,
            from: '2026-12-01',
            to: '2026-12-09',
          ),
          false,
        ),
      ]);
      expect(_marker, isNull);
    });

    test('a change made here is not replaced by the server copy', () async {
      final repo = _Prefs(const StoredDateRange(DateRangePreset.lastMonth));
      final sync = _sync(repo);
      // The user picks a range before the server answers.
      final fetching = sync.fetch(now: _now);
      sync.changed(DateRange.fromPreset(DateRangePreset.thisWeek, _now));
      expect(await fetching, isNull);
      expect(
        loadDateRange(now: _now),
        DateRange.fromPreset(DateRangePreset.thisWeek, _now),
      );
      sync.dispose();
    });

    test('a change that never reached the server is sent on the next start, '
        'not overwritten', () async {
      final repo = _Prefs(const StoredDateRange(DateRangePreset.lastMonth))
        ..failSave = true;
      final first = _sync(repo);
      first.changed(DateRange.fromPreset(DateRangePreset.thisWeek, _now));
      first.flush();
      await Future<void>.delayed(Duration.zero);
      expect(_marker, _uid);

      repo.failSave = false;
      final next = _sync(repo);
      expect(await next.fetch(now: _now), isNull);
      await Future<void>.delayed(Duration.zero);
      expect(repo.server, const StoredDateRange(DateRangePreset.thisWeek));
      await Future<void>.delayed(Duration.zero);
      expect(_marker, isNull);
    });

    test('another user\'s unsent change is not sent as mine', () async {
      appPrefs.setString(PrefKeys.dateRangeUnsynced, 'someone-else');
      saveDateRange(DateRange.fromPreset(DateRangePreset.thisWeek, _now));
      final repo = _Prefs(const StoredDateRange(DateRangePreset.lastMonth));
      final r = await _sync(repo).fetch(now: _now);
      expect(r, DateRange.fromPreset(DateRangePreset.lastMonth, _now));
      expect(repo.saves, isEmpty);
    });

    testWidgets('leaving the page sends a waiting change with keepalive', (
      tester,
    ) async {
      final repo = _Prefs();
      final sync = _sync(repo);
      sync.changed(DateRange.fromPreset(DateRangePreset.lastWeek, _now));
      sync.dispose();
      await tester.pump();
      expect(repo.saves, [
        (const StoredDateRange(DateRangePreset.lastWeek), true),
      ]);
      // Not confirmed: the next start sends it again.
      expect(_marker, _uid);
      await tester.pump(sync.saveDelay * 2);
      expect(repo.saves, hasLength(1));
    });

    test('a newer change while a save is on its way stays marked', () async {
      final repo = _Prefs()..saveGate = Completer<void>();
      final sync = _sync(repo);
      sync.changed(DateRange.fromPreset(DateRangePreset.thisWeek, _now));
      sync.flush();
      sync.changed(DateRange.fromPreset(DateRangePreset.lastWeek, _now));
      repo.saveGate!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(_marker, _uid);
      sync.dispose();
    });
  });
}
