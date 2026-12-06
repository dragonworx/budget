// Stream settings PATCH must not include eventOrder (the server ignores
// it today, and a stale copy would be dangerous if it ever applied it).
// Own transaction writes no longer bump streams.version, so a settings
// save that still holds the loaded version succeeds and must not show
// "Changed by someone else". A real 409 still does.
import 'package:budget_client/data/api_client.dart';
import 'package:budget_client/data/models.dart';
import 'package:budget_client/widgets/conflict_dialog.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

BudgetStream _stream({int? version}) => BudgetStream(
  id: 's1',
  ownerId: 'u1',
  name: 'Everyday',
  seedBalance: Decimal.zero,
  seedDate: DateTime(2026, 1, 1),
  lossThreshold: Decimal.zero,
  eventOrder: const ['e1', 'e2'],
  version: version,
);

void main() {
  test('settings patch sends version but not eventOrder', () {
    final json = _stream(version: 3).toPatchJson();
    expect(json['version'], 3);
    expect(json.containsKey('eventOrder'), isFalse);
    expect(json['name'], 'Everyday');
    expect(json.containsKey('seedBalance'), isTrue);
    expect(json.containsKey('color'), isFalse);
  });

  test('force save (overwrite) is the caller dropping version', () {
    final body = _stream(version: 3).toPatchJson()..remove('version');
    expect(body.containsKey('version'), isFalse);
    expect(body.containsKey('eventOrder'), isFalse);
  });

  testWidgets('own settings save after transactions does not warn', (
    tester,
  ) async {
    // Server no longer bumps version on event_order-only writes, so
    // save(false) with the version loaded at the start of the session
    // succeeds — the path Ali hit when changing stream settings.
    SaveResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await saveWithConflictCheck(
                context,
                save: (force) async {
                  expect(force, isFalse);
                },
                reload: () {},
              );
            },
            child: const Text('save'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('save'));
    await tester.pumpAndSettle();
    expect(find.text('Changed by someone else'), findsNothing);
    expect(result, SaveResult.saved);
  });

  testWidgets(
    'a real version conflict still warns, including same user other device',
    (tester) async {
      SaveResult? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await saveWithConflictCheck(
                  context,
                  save: (force) async {
                    if (!force) {
                      throw ApiException('version conflict', statusCode: 409);
                    }
                  },
                  reload: () {},
                );
              },
              child: const Text('save'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('save'));
      await tester.pumpAndSettle();
      expect(find.text('Changed by someone else'), findsOneWidget);
      expect(
        find.textContaining('changed since you opened it'),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(result, SaveResult.cancelled);
    },
  );
}
