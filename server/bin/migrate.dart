import 'dart:io';

import 'package:budget_server/config.dart';
import 'package:budget_server/db.dart';
import 'package:budget_server/powersync/provision.dart';

Future<void> main(List<String> args) async {
  final config = Config.fromEnvironment(loadEnvironment());
  final conn = await openConnection(config);

  // Prefer package-root/migrations (next to pubspec.yaml); fall back to CWD.
  final scriptDir = File(Platform.script.toFilePath()).parent;
  final packageRoot = scriptDir.parent;
  final candidates = [
    '${packageRoot.path}/migrations',
    '${Directory.current.path}/migrations',
    '${Directory.current.path}/server/migrations',
  ];
  final migrationsDir = candidates.firstWhere(
    (path) => Directory(path).existsSync(),
    orElse: () => candidates.first,
  );

  try {
    await applyMigrations(conn,
        migrationsDir: migrationsDir, adminEmail: config.primaryAdminEmail);
    // ignore: avoid_print
    print('Migrations applied successfully.');
    exitCode = 0;
    if (config.powersyncProvisioning) {
      // Never fails the deploy: without these the app still runs, only
      // device sync waits (the PowerSync Service logs why).
      try {
        final warnings = await PowerSyncProvisioning(conn).run(
          sourcePassword: config.powersyncSourcePassword,
          storagePassword: config.powersyncStoragePassword,
        );
        // ignore: avoid_print
        print('PowerSync roles and storage database are ready.');
        for (final w in warnings) {
          stderr.writeln('WARNING: $w');
        }
      } catch (e) {
        stderr.writeln('WARNING: PowerSync provisioning failed: $e');
      }
    }
  } catch (e, st) {
    stderr.writeln('Migration failed: $e\n$st');
    exitCode = 1;
  } finally {
    await conn.close();
  }
}
