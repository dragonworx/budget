// Migration 038: category_usage table, seeded from existing events
// (created_by, else the stream owner). Sync events and the reserved
// Sync category are left out. DB-backed (TEST_DATABASE_URL, default
// local budget_test); skipped without Postgres.
import 'dart:io';

import 'package:budget_server/config.dart';
import 'package:budget_server/db.dart';
import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

const _scratch = 'budget_mig038_test';
const _owner = '00000000-0000-0000-0000-0000000038a1';
const _editor = '00000000-0000-0000-0000-0000000038a2';
const _sA = '00000000-0000-0000-0000-0000000038b1';
const _rent = '00000000-0000-0000-0000-0000000038c1';
const _fuel = '00000000-0000-0000-0000-0000000038c2';
const _sync = '00000000-0000-0000-0000-0000000038c3';

void main() {
  Connection? admin;
  Connection? db;
  final base = Uri.parse(Platform.environment['TEST_DATABASE_URL'] ??
      'postgres://budget:budget@127.0.0.1:5432/budget_test');

  setUpAll(() async {
    try {
      admin = await openConnection(
          Config(databaseUrl: base.toString(), host: '', port: 0));
      await admin!.execute('DROP DATABASE IF EXISTS $_scratch');
      await admin!.execute('CREATE DATABASE $_scratch');
      db = await openConnection(Config(
          databaseUrl: base.replace(path: '/$_scratch').toString(),
          host: '',
          port: 0));
    } catch (e) {
      // ignore: avoid_print
      print('migration_038_test: no test DB ($e)');
      admin = null;
      db = null;
    }
  });

  tearDownAll(() async {
    await db?.close();
    if (admin != null) {
      await admin!.execute('DROP DATABASE IF EXISTS $_scratch');
      await admin!.close();
    }
  });

  test('038 creates category_usage and seeds it from events', () async {
    if (db == null) return markTestSkipped('no test DB');
    final c = db!;
    await applyMigrationsThrough(c, through: '037');

    await c.execute("INSERT INTO users (id, email) VALUES "
        "('$_owner', 'own@x.io'), ('$_editor', 'ed@x.io')");
    await c.execute("INSERT INTO streams (id, name, seed_balance, seed_date, "
        "owner_id) VALUES ('$_sA', 'Everyday', 0, '2026-01-01', '$_owner')");
    await c.execute("INSERT INTO categories (id, stream_id, name, color) "
        "VALUES "
        "('$_rent', '$_sA', 'Rent', '#5B7A2A'), "
        "('$_fuel', '$_sA', 'Fuel', '#3D6FD8'), "
        "('$_sync', '$_sA', 'Sync', '#5AA9A3')");

    await c.execute('ALTER TABLE events DISABLE TRIGGER USER');
    Future<void> ev(String id, String category,
        {String? createdBy, String kind = 'standard', String? updated}) async {
      await c.execute("INSERT INTO events (id, stream_id, name, direction, "
          "amount, start_date, recurrence_mode, end_mode, category_id, "
          "freq_rule, kind, created_by, updated_at) VALUES ("
          "'$id', '$_sA', 'tmp', 'debit', 10, '2026-01-01', 'once', 'never', "
          "'$category', 'once', '$kind', "
          "${createdBy == null ? 'NULL' : "'$createdBy'"}, "
          "${updated == null ? 'now()' : "'$updated'"})");
    }

    // Owner: 2× Rent (no created_by falls back to owner), 1× Fuel.
    await ev('00000000-0000-0000-0000-0000000038e1', _rent,
        updated: '2026-02-01 00:00:00+00');
    await ev('00000000-0000-0000-0000-0000000038e2', _rent,
        updated: '2026-03-01 00:00:00+00');
    await ev('00000000-0000-0000-0000-0000000038e3', _fuel,
        updated: '2026-04-01 00:00:00+00');
    // Editor: 1× Fuel, later than the owner's Fuel.
    await ev('00000000-0000-0000-0000-0000000038e4', _fuel,
        createdBy: _editor, updated: '2026-05-01 00:00:00+00');
    // The reserved Sync category (and kind=sync, filtered in SQL) must
    // not be seeded. A standard event filed on Sync is enough to prove
    // the name filter.
    await ev('00000000-0000-0000-0000-0000000038e5', _sync,
        createdBy: _owner);

    await c.execute('ALTER TABLE events ENABLE TRIGGER USER');
    await applyMigrations(c, migrationsDir: 'migrations');

    final cols =
        await c.execute("SELECT column_name FROM information_schema.columns "
            "WHERE table_name = 'category_usage' ORDER BY column_name");
    expect([for (final r in cols) r[0] as String],
        ['category_id', 'last_used_at', 'stream_id', 'use_count', 'user_id']);

    Future<List<Map<String, Object?>>> rows(String user) async {
      final r = await c.execute("SELECT category_id::text, use_count, "
          "last_used_at AT TIME ZONE 'UTC' "
          "FROM category_usage WHERE user_id = '$user' AND stream_id = '$_sA' "
          "ORDER BY use_count DESC, last_used_at DESC");
      return [
        for (final x in r)
          {
            'id': x[0] as String,
            'count': x[1] as int,
            'at': x[2] as DateTime,
          }
      ];
    }

    final owner = await rows(_owner);
    expect(owner.map((x) => x['id']), [_rent, _fuel]);
    expect(owner.map((x) => x['count']), [2, 1]);
    expect((owner[0]['at'] as DateTime).toUtc(), DateTime.utc(2026, 3, 1));
    expect(owner.any((x) => x['id'] == _sync), isFalse);

    final editor = await rows(_editor);
    expect(editor, hasLength(1));
    expect(editor.single['id'], _fuel);
    expect(editor.single['count'], 1);
    expect((editor.single['at'] as DateTime).toUtc(), DateTime.utc(2026, 5, 1));
  });
}
