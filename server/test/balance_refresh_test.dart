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
}
