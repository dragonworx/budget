// GET /balance is computed from the saved transactions on every request.
// A debit saved just before the read must already be in today's closing
// balance; deleting it restores the previous close. streams.version is not
// part of this (event_order no longer bumps it).
import 'package:test/test.dart';

import 'authz/harness.dart';

void main() {
  final h = Harness('balrefresh.authtest.example');
  setUpAll(() => h.open());
  tearDownAll(() => h.close());

  Future<String> todayClose(String streamId) async {
    final r = await h.call(
      'GET',
      '/api/streams/$streamId/balance?from=2026-12-08&to=2026-12-08',
      as: 'own',
    );
    expect(r.status, 200, reason: '${r.json}');
    final points = (r.json as Map)['points'] as List;
    expect(points, isNotEmpty);
    return '${(points.last as Map)['closingBalance']}';
  }

  test('balance reflects a new debit right after it is saved, and a delete',
      () async {
    if (!h.ok) return markTestSkipped('no test DB');
    final created = await h.call('POST', '/api/streams', as: 'own', body: {
      'name': 'Balance Refresh QA',
      'seedDate': '2026-12-01',
      'seedBalance': '6400',
    });
    expect(created.status, 201, reason: '${created.json}');
    final id = created.json['id'] as String;
    final before = await todayClose(id);
    expect(num.parse(before), 6400);

    final ev =
        await h.call('POST', '/api/streams/$id/events', as: 'own', body: {
      'name': 'Coffee',
      'direction': 'debit',
      'amount': '100',
      'startDate': '2026-12-08',
      'recurrenceMode': 'once',
      'endMode': 'never',
    });
    expect(ev.status, 201, reason: '${ev.json}');

    final after = await todayClose(id);
    expect(num.parse(after), 6300,
        reason: 'today\'s closing balance must include the new debit');

    final del =
        await h.call('DELETE', '/api/events/${ev.json['id']}', as: 'own');
    expect(del.status, 204, reason: '${del.json}');
    final restored = await todayClose(id);
    expect(num.parse(restored), 6400);
  });

  test('selected-day closing balance follows an edit and a date move',
      () async {
    if (!h.ok) return markTestSkipped('no test DB');
    final created = await h.call('POST', '/api/streams', as: 'own', body: {
      'name': 'Selected Day Balance QA',
      'seedDate': '2026-12-01',
      'seedBalance': '9400',
    });
    expect(created.status, 201, reason: '${created.json}');
    final id = created.json['id'] as String;

    Future<Map<String, num>> closes() async {
      final r = await h.call(
        'GET',
        '/api/streams/$id/balance?from=2026-12-10&to=2026-12-12',
        as: 'own',
      );
      expect(r.status, 200, reason: '${r.json}');
      return {
        for (final p in (r.json as Map)['points'] as List)
          '${(p as Map)['date']}'.substring(0, 10):
              num.parse('${p['closingBalance']}'),
      };
    }

    final ev =
        await h.call('POST', '/api/streams/$id/events', as: 'own', body: {
      'name': 'Test debit',
      'direction': 'debit',
      'amount': '100',
      'startDate': '2026-12-11',
      'recurrenceMode': 'once',
      'endMode': 'never',
    });
    expect(ev.status, 201, reason: '${ev.json}');
    final eid = ev.json['id'] as String;
    var c = await closes();
    expect(c['2026-12-10'], 9400, reason: 'day before is unchanged');
    expect(c['2026-12-11'], 9300,
        reason: 'the selected day close includes a debit dated that day');
    expect(c['2026-12-12'], 9300);

    final edit = await h.call('PATCH', '/api/events/$eid', as: 'own', body: {
      'amount': '200',
    });
    expect(edit.status, 200, reason: '${edit.json}');
    c = await closes();
    expect(c['2026-12-10'], 9400);
    expect(c['2026-12-11'], 9200);

    final move = await h.call('PATCH', '/api/events/$eid', as: 'own', body: {
      'startDate': '2026-12-12',
    });
    expect(move.status, 200, reason: '${move.json}');
    c = await closes();
    expect(c['2026-12-11'], 9400,
        reason: 'moving the debit off the selected day restores its close');
    expect(c['2026-12-12'], 9200);

    final del = await h.call('DELETE', '/api/events/$eid', as: 'own');
    expect(del.status, 204, reason: '${del.json}');
    c = await closes();
    expect(c['2026-12-11'], 9400);
    expect(c['2026-12-12'], 9400);
  });

  test('a debit on a same-day sync day ends the day at X - debit (DEV-37)',
      () async {
    if (!h.ok) return markTestSkipped('no test DB');
    final created = await h.call('POST', '/api/streams', as: 'own', body: {
      'name': 'Sync Same Day QA',
      'seedDate': '2026-12-01',
      'seedBalance': '1000',
    });
    expect(created.status, 201, reason: '${created.json}');
    final id = created.json['id'] as String;

    Future<Map<String, dynamic>> day(String d) async {
      final r = await h.call('GET', '/api/streams/$id/balance?from=$d&to=$d',
          as: 'own');
      expect(r.status, 200, reason: '${r.json}');
      return r.json as Map<String, dynamic>;
    }

    Future<num> close(String d) async => num.parse(
        '${((await day(d))['points'] as List).last['closingBalance']}');

    Future<Map<String, dynamic>> post(Map<String, Object?> b) async {
      final r =
          await h.call('POST', '/api/streams/$id/events', as: 'own', body: b);
      expect(r.status, 201, reason: '${r.json}');
      return r.json as Map<String, dynamic>;
    }

    Map<String, Object?> debit(String amount, String d) => {
          'name': 'Debit',
          'direction': 'debit',
          'amount': amount,
          'startDate': d,
          'recurrenceMode': 'once',
          'endMode': 'never',
        };

    // Sync to 369 today (sync first), then a debit created after it.
    await post({'kind': 'sync', 'amount': '369', 'startDate': '2026-12-11'});
    expect(await close('2026-12-10'), 1000);
    expect(await close('2026-12-11'), 369);
    final syncs = (await day('2026-12-11'))['syncs'] as List;
    expect(syncs.single['calculated'], '1000');
    expect(syncs.single['drift'], '-631');

    final added = await post(debit('100', '2026-12-11'));
    expect(await close('2026-12-11'), 269, reason: 'X - 100');
    expect(await close('2026-12-12'), 269);
    expect(
        ((await day('2026-12-11'))['syncs'] as List).single['drift'], '-631');

    // Edit: the day moves by the same amount.
    var r = await h.call('PATCH', '/api/events/${added['id']}',
        as: 'own', body: {'amount': '150'});
    expect(r.status, 200, reason: '${r.json}');
    expect(await close('2026-12-11'), 219);

    // Move off the day: the sync pins 369 regardless; back on: counts again.
    r = await h.call('PATCH', '/api/events/${added['id']}',
        as: 'own', body: {'startDate': '2026-12-10'});
    expect(r.status, 200, reason: '${r.json}');
    expect(await close('2026-12-10'), 850);
    expect(await close('2026-12-11'), 369);
    r = await h.call('PATCH', '/api/events/${added['id']}',
        as: 'own', body: {'startDate': '2026-12-11'});
    expect(r.status, 200, reason: '${r.json}');
    expect(await close('2026-12-11'), 219);

    // A debit that already existed (older) and is moved onto the day counts.
    final old = await post(debit('50', '2026-12-09'));
    r = await h.call('PATCH', '/api/events/${old['id']}',
        as: 'own', body: {'startDate': '2026-12-11'});
    expect(r.status, 200, reason: '${r.json}');
    expect(await close('2026-12-11'), 169);

    for (final e in [added, old]) {
      final d = await h.call('DELETE', '/api/events/${e['id']}', as: 'own');
      expect(d.status, 204, reason: '${d.json}');
    }
    expect(await close('2026-12-11'), 369);
  });
}
