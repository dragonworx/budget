import 'package:postgres/postgres.dart';

/// Roles, grants and the bucket-storage database the PowerSync Service needs,
/// created (or brought up to date) by `migrate` after the migrations when
/// sync is enabled. Safe to run on every deploy.
///
/// - `powersync_role`: logs in, may replicate, and may only SELECT the tables
///   in the `powersync` publication (migration 040).
/// - `powersync_storage_user`: owns `powersync_storage`, where the service
///   keeps its buckets.
///
/// Needs a superuser (the `budget` user of the Postgres image). Passwords are
/// re-applied each run, so changing one in the environment takes effect on
/// the next deploy.
class PowerSyncProvisioning {
  /// The names are what powersync/service.yaml and the compose files expect;
  /// tests pass their own (roles are shared by every database on a server).
  PowerSyncProvisioning(
    this._db, {
    this.sourceRole = 'powersync_role',
    this.storageRole = 'powersync_storage_user',
    this.storageDatabase = 'powersync_storage',
  }) {
    for (final name in [sourceRole, storageRole, storageDatabase]) {
      if (!RegExp(r'^[a-z_][a-z0-9_]*$').hasMatch(name)) {
        throw ArgumentError.value(name, 'name', 'not a plain identifier');
      }
    }
  }

  final Session _db;
  final String sourceRole;
  final String storageRole;
  final String storageDatabase;

  static const publication = 'powersync';

  /// Runs every step; returns warnings for the log (e.g. wal_level).
  Future<List<String>> run({
    required String sourcePassword,
    required String storagePassword,
  }) async {
    if (sourcePassword.isEmpty || storagePassword.isEmpty) {
      throw ArgumentError('PowerSync passwords must not be empty');
    }
    final warnings = <String>[];
    final wal = (await _db.execute('SHOW wal_level')).first[0];
    if (wal != 'logical') {
      warnings.add('wal_level is $wal, PowerSync needs logical: run '
          "ALTER SYSTEM SET wal_level = 'logical' and restart Postgres "
          '(docs/powersync.md)');
    }
    final pub = await _db.execute(
      Sql.named('SELECT 1 FROM pg_publication WHERE pubname = @p'),
      parameters: {'p': publication},
    );
    if (pub.isEmpty) {
      throw StateError('publication "$publication" is missing: '
          'migration 040 has not run');
    }

    await _role(sourceRole, sourcePassword, replication: true);
    await _db.execute('GRANT USAGE ON SCHEMA public TO $sourceRole');
    for (final table in await publishedTables()) {
      await _db.execute('GRANT SELECT ON $table TO $sourceRole');
    }

    await _role(storageRole, storagePassword, replication: false);
    final db = await _db.execute(
      Sql.named('SELECT 1 FROM pg_database WHERE datname = @d'),
      parameters: {'d': storageDatabase},
    );
    if (db.isEmpty) {
      // Not allowed inside a transaction block: a plain simple-protocol query.
      await _db.execute(
        'CREATE DATABASE $storageDatabase OWNER $storageRole',
        queryMode: QueryMode.simple,
      );
    }
    return warnings;
  }

  /// `schema.table` of every table in the publication, quoted.
  Future<List<String>> publishedTables() async {
    final rows = await _db.execute(
      Sql.named("SELECT format('%I.%I', schemaname, tablename) "
          'FROM pg_publication_tables WHERE pubname = @p ORDER BY 1'),
      parameters: {'p': publication},
    );
    return [for (final r in rows) r[0] as String];
  }

  Future<void> _role(String role, String password,
      {required bool replication}) async {
    final exists = await _db.execute(
      Sql.named('SELECT 1 FROM pg_roles WHERE rolname = @r'),
      parameters: {'r': role},
    );
    final verb = exists.isEmpty ? 'CREATE' : 'ALTER';
    final attrs = replication ? 'LOGIN REPLICATION' : 'LOGIN NOREPLICATION';
    // A role's password can't be a bind parameter: quote it with format(%L).
    final sql = await _db.execute(
      Sql.named("SELECT format('%s ROLE %I WITH $attrs PASSWORD %L', "
          '@verb::text, @role::text, @pw::text)'),
      parameters: {'verb': verb, 'role': role, 'pw': password},
    );
    await _db.execute(sql.first[0] as String);
  }
}
