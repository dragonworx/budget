// Creating, deleting, or reordering transactions updates streams.event_order
// but must not bump streams.version — otherwise a later settings PATCH
// (name, colour, seed, threshold) that still holds the pre-transaction
// version is rejected as a false "Changed by someone else" conflict.
// A real settings change on another device still 409s.
// DB-backed (TEST_DATABASE_URL); skipped without Postgres.
import 'package:test/test.dart';

import 'authz/harness.dart';

void main() {
  final h = Harness('streamver.authtest.example');
  setUpAll(() => h.open());
  tearDownAll(() => h.close());

  Future<int> version(String id, String who) async {
    final r = await h.call('GET', '/api/streams/$id', as: who);
    expect(r.status, 200, reason: '${r.json}');
    return (r.json['version'] as num).toInt();
  }

  test('transaction writes do not bump stream version; settings still do',
      () async {
    if (!h.ok) return markTestSkipped('no test DB');
    const who = 'own';
    final created = await h.call('POST', '/api/streams', as: who, body: {
      'name': 'Version QA',
      'seedDate': '2026-01-01',
      'seedBalance': '0',
    });
    expect(created.status, 201, reason: '${created.json}');
    final id = created.json['id'] as String;
    final v0 = (created.json['version'] as num).toInt();

    final ev = await h.call('POST', '/api/streams/$id/events',
        as: who, body: Harness.tx('Coffee'));
    expect(ev.status, 201, reason: '${ev.json}');
    expect(await version(id, who), v0,
        reason: 'creating a transaction must not bump streams.version');

    final ev2 = await h.call('POST', '/api/streams/$id/events',
        as: who, body: Harness.tx('Lunch'));
    expect(ev2.status, 201, reason: '${ev2.json}');
    final ev2Id = ev2.json['id'] as String;

    final reordered = await h
        .call('PATCH', '/api/streams/$id/reorder-events', as: who, body: {
      'eventIds': [ev2Id, ev.json['id']],
    });
    expect(reordered.status, 200, reason: '${reordered.json}');
    expect(await version(id, who), v0,
        reason: 'reordering transactions must not bump streams.version');

    final deleted = await h.call('DELETE', '/api/events/$ev2Id', as: who);
    expect(deleted.status, 204, reason: '${deleted.json}');
    expect(await version(id, who), v0,
        reason: 'deleting a transaction must not bump streams.version');

    // Settings PATCH with the original (still current) version succeeds —
    // this is the false-conflict Ali hit after editing transactions.
    final renamed = await h.call('PATCH', '/api/streams/$id', as: who, body: {
      'name': 'Version QA Renamed',
      'version': v0,
    });
    expect(renamed.status, 200, reason: '${renamed.json}');
    expect(renamed.json['name'], 'Version QA Renamed');
    final v1 = (renamed.json['version'] as num).toInt();
    expect(v1, v0 + 1);

    final coloured = await h.call('PATCH', '/api/streams/$id', as: who, body: {
      'color': '#9250C8',
      'version': v1,
    });
    expect(coloured.status, 200, reason: '${coloured.json}');
    expect(coloured.json['version'], v1 + 1);

    // A stale version after a real settings change is still a conflict.
    final stale = await h.call('PATCH', '/api/streams/$id', as: who, body: {
      'name': 'Should Conflict',
      'version': v0,
    });
    expect(stale.status, 409, reason: '${stale.json}');
    expect('${stale.json}', contains('version conflict'));
  });

  test('same user on another session still 409s on a real settings race',
      () async {
    if (!h.ok) return markTestSkipped('no test DB');
    final created = await h.call('POST', '/api/streams', as: 'tab1', body: {
      'name': 'Two Tabs',
      'seedDate': '2026-01-01',
    });
    expect(created.status, 201, reason: '${created.json}');
    final id = created.json['id'] as String;
    final v = (created.json['version'] as num).toInt();

    final fromTab1 = await h.call('PATCH', '/api/streams/$id',
        as: 'tab1', body: {'name': 'Tab One', 'version': v});
    expect(fromTab1.status, 200, reason: '${fromTab1.json}');

    // tab2 is the same user family in the harness only by name; give it
    // access by sharing? Actually 'tab1' and 'tab2' are different users.
    // Owner-only stream: login as tab1 for both calls to model two
    // sessions of the same user (separate cookies, same user).
    final fromOtherDevice = await h.call('PATCH', '/api/streams/$id',
        as: 'tab1', body: {'name': 'Tab Two', 'version': v});
    expect(fromOtherDevice.status, 409, reason: '${fromOtherDevice.json}');
  });
}
