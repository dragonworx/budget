// Per-user preferences (/api/prefs): validated, per user, never audited.
// DB-backed (TEST_DATABASE_URL); skipped without Postgres.
import 'package:budget_server/api/prefs.dart';
import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

import 'authz/harness.dart';

void main() {
  group('parseDateRangePref', () {
    test('relative presets keep only their name', () {
      for (final p in [
        'allTime',
        'thisWeek',
        'lastWeek',
        'thisMonth',
        'lastMonth',
        'lastThreeMonths',
      ]) {
        final r = parseDateRangePref(
            {'preset': p, 'from': '2026-01-01', 'to': '2026-01-31'});
        expect(r.toJson(), {'preset': p, 'from': null, 'to': null});
      }
    });

    test('custom and daily keep their dates', () {
      expect(
        parseDateRangePref(
                {'preset': 'custom', 'from': '2026-09-03', 'to': '2026-09-10'})
            .toJson(),
        {'preset': 'custom', 'from': '2026-09-03', 'to': '2026-09-10'},
      );
      expect(
        parseDateRangePref(
                {'preset': 'daily', 'from': '2026-11-10', 'to': '2026-11-10'})
            .toJson(),
        {'preset': 'daily', 'from': '2026-11-10', 'to': '2026-11-10'},
      );
      // Daily without a day is today (the client works it out).
      expect(parseDateRangePref({'preset': 'daily'}).toJson(),
          {'preset': 'daily', 'from': null, 'to': null});
    });

    test('rejects malformed ranges', () {
      for (final b in <Map<String, dynamic>>[
        {},
        {'preset': 'fortnight'},
        {'preset': 7},
        {'preset': 'custom'},
        {'preset': 'custom', 'from': '2026-09-03'},
        {'preset': 'custom', 'from': '2026-09-10', 'to': '2026-09-03'},
        {'preset': 'custom', 'from': '2026-02-30', 'to': '2026-03-01'},
        {'preset': 'custom', 'from': '26-09-03', 'to': '2026-09-10'},
        {'preset': 'custom', 'from': '1800-01-01', 'to': '2026-09-10'},
        {'preset': 'custom', 'from': 20260903, 'to': '2026-09-10'},
        {'preset': 'daily', 'from': '2026-11-10', 'to': '2026-11-11'},
        {'preset': 'thisWeek', 'from': 'soon'},
      ]) {
        expect(() => parseDateRangePref(b), throwsFormatException,
            reason: '$b');
      }
    });
  });

  group('api', () {
    final h = Harness('prefs.authtest.example');
    setUpAll(() => h.open());
    tearDownAll(() => h.close());

    test('each person keeps their own date range, not audited', () async {
      if (!h.ok) return markTestSkipped('no test DB');
      await h.login('pa');
      await h.login('pb');

      // Nothing saved yet.
      final none = await h.call('GET', '/api/prefs', as: 'pa');
      expect(none.status, 200);
      expect(none.json['dateRange'], isNull);

      // Signed out: no access.
      expect((await h.call('GET', '/api/prefs')).status, 401);
      expect(
          (await h.call('PUT', '/api/prefs/date-range',
                  body: {'preset': 'thisWeek'}))
              .status,
          401);

      final uids = [await h.userId('pa'), await h.userId('pb')];
      Future<Object?> audits() async => (await h.conn!.execute(
            Sql.named('SELECT count(*) FROM audit_log '
                'WHERE user_id = ANY(@u::uuid[])'),
            parameters: {'u': uids},
          ))
              .first[0];
      final auditBefore = await audits();

      final a = await h.call('PUT', '/api/prefs/date-range',
          as: 'pa', body: {'preset': 'thisWeek'});
      expect(a.status, 200);
      expect(a.json['dateRange'],
          {'preset': 'thisWeek', 'from': null, 'to': null});
      final b = await h.call('PUT', '/api/prefs/date-range',
          as: 'pb',
          body: {'preset': 'custom', 'from': '2026-09-03', 'to': '2026-09-10'});
      expect(b.status, 200);

      expect((await h.call('GET', '/api/prefs', as: 'pa')).json['dateRange'],
          {'preset': 'thisWeek', 'from': null, 'to': null});
      expect((await h.call('GET', '/api/prefs', as: 'pb')).json['dateRange'],
          {'preset': 'custom', 'from': '2026-09-03', 'to': '2026-09-10'});

      // Overwrite is an upsert of the caller's row only.
      await h.call('PUT', '/api/prefs/date-range',
          as: 'pa',
          body: {'preset': 'daily', 'from': '2026-12-01', 'to': '2026-12-01'});
      expect((await h.call('GET', '/api/prefs', as: 'pa')).json['dateRange'],
          {'preset': 'daily', 'from': '2026-12-01', 'to': '2026-12-01'});
      expect(
          ((await h.call('GET', '/api/prefs', as: 'pb')).json['dateRange']
              as Map)['preset'],
          'custom');

      // Validation: a bad value leaves the saved one alone.
      final bad = await h.call('PUT', '/api/prefs/date-range',
          as: 'pa', body: {'preset': 'custom'});
      expect(bad.status, 400);
      expect(
          ((await h.call('GET', '/api/prefs', as: 'pa')).json['dateRange']
              as Map)['preset'],
          'daily');

      // A preference, not shared data: no audit rows.
      expect(await audits(), auditBefore);
    });

    test('an unreadable stored value reads as never saved', () async {
      if (!h.ok) return markTestSkipped('no test DB');
      await h.login('pc');
      final uid = await h.userId('pc');
      await h.conn!.execute(
        Sql.named('INSERT INTO user_prefs (user_id, key, value) '
            "VALUES (@u::uuid, 'dateRange', '{\"preset\":\"nope\"}'::jsonb) "
            'ON CONFLICT (user_id, key) DO UPDATE SET value = EXCLUDED.value'),
        parameters: {'u': uid},
      );
      final r = await h.call('GET', '/api/prefs', as: 'pc');
      expect(r.status, 200);
      expect(r.json['dateRange'], isNull);
    });
  });
}
