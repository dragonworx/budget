import 'package:decimal/decimal.dart';
import 'package:budget_client/boot/page_stub.dart' as page;
import 'package:budget_client/data/models.dart';
import 'package:budget_client/features/timeline/stack_lanes.dart';

import 'support/fake_streams.dart';

import 'package:budget_client/widgets/stream_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<Future<BudgetStream?>> _open(
  WidgetTester tester, {
  BudgetStream? existing,
  Future<BudgetStream> Function(BudgetStream)? onSave,
}) async {
  late Future<BudgetStream?> result;
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => result = showStreamDialog(
            context,
            existing: existing,
            onSave: onSave,
          ),
          child: const Text('open'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return result;
}

void main() {
  testWidgets('create runs onSave in the dialog and returns the saved stream', (
    tester,
  ) async {
    BudgetStream? draft;
    final result = await _open(
      tester,
      onSave: (a) async {
        draft = a;
        return a.copyWith(id: 'new-id');
      },
    );
    await tester.enterText(find.byType(TextField).first, 'Holiday');
    await tester.tap(find.byKey(const ValueKey('stream-save')));
    await tester.pumpAndSettle();
    expect(draft?.name, 'Holiday');
    expect(find.byType(StreamDialog), findsNothing);
    expect((await result)?.id, 'new-id');
  });

  testWidgets('create and rename title-case the name like categories', (
    tester,
  ) async {
    BudgetStream? draft;
    final result = await _open(
      tester,
      onSave: (a) async {
        draft = a;
        return a.copyWith(id: 'new-id');
      },
    );
    await tester.enterText(find.byType(TextField).first, 'holiday fund');
    await tester.tap(find.byKey(const ValueKey('stream-save')));
    await tester.pumpAndSettle();
    expect(draft?.name, 'Holiday Fund');
    expect((await result)?.name, 'Holiday Fund');

    BudgetStream? renamed;
    final existing = BudgetStream(
      id: 'a1',
      name: 'QA Title Case',
      seedBalance: Decimal.zero,
      seedDate: DateTime(2026, 10, 16),
      lossThreshold: Decimal.zero,
    );
    await _open(
      tester,
      existing: existing,
      onSave: (a) async {
        renamed = a;
        return a;
      },
    );
    await tester.enterText(
      find.byKey(const ValueKey('stream-name')),
      '  holiday   FUND ',
    );
    await tester.tap(find.byKey(const ValueKey('stream-save')));
    await tester.pumpAndSettle();
    expect(renamed?.name, 'Holiday FUND');
  });

  testWidgets('a failed save keeps the dialog open with the error', (
    tester,
  ) async {
    await _open(tester, onSave: (_) async => throw Exception('offline'));
    await tester.enterText(find.byType(TextField).first, 'Holiday');
    await tester.tap(find.byKey(const ValueKey('stream-save')));
    await tester.pumpAndSettle();
    expect(find.byType(StreamDialog), findsOneWidget);
    expect(find.byKey(const ValueKey('stream-save-error')), findsOneWidget);
    expect(find.textContaining('offline'), findsOneWidget);
  });

  testWidgets('the dialog has no currency field; amounts use a plain \$', (
    tester,
  ) async {
    await _open(tester, onSave: (a) async => a);
    expect(find.byKey(const ValueKey('stream-currency')), findsNothing);
    expect(find.text('Currency'), findsNothing);
    expect(find.textContaining('3-letter code'), findsNothing);
    // The seed is a FormulaField (spec 013): its TextField inside.
    final seed = tester.widget<TextField>(
      find.descendant(
        of: find.byKey(const ValueKey('stream-seed')),
        matching: find.byType(TextField),
      ),
    );
    expect(seed.decoration?.prefixText, r'$ ');
    // New streams have no Currency Scale field (they start at Hundreds).
    expect(find.textContaining('Currency Scale'), findsNothing);
  });

  testWidgets('New stream: Name is focused on open and the soft keyboard is '
      'primed inside the tap; Edit stream does the same', (tester) async {
    final before = page.primeSoftKeyboardCalls;
    await _open(tester, onSave: (a) async => a);
    expect(page.primeSoftKeyboardCalls, before + 1);
    final name = tester.widget<TextField>(
      find.byKey(const ValueKey('stream-name')),
    );
    expect(name.focusNode?.hasFocus, isTrue);
    // Typing goes straight into Name.
    tester.testTextInput.enterText('Holiday');
    await tester.pump();
    expect(name.controller?.text, 'Holiday');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    final existing = BudgetStream(
      id: 'a1',
      name: 'Main',
      seedBalance: Decimal.zero,
      seedDate: DateTime(2026, 10, 16),
      lossThreshold: Decimal.zero,
    );
    final primed = page.primeSoftKeyboardCalls;
    await _open(tester, existing: existing, onSave: (a) async => a);
    expect(page.primeSoftKeyboardCalls, primed + 1);
    expect(find.text('Currency Scale'), findsOneWidget);
    final editName = tester.widget<TextField>(
      find.byKey(const ValueKey('stream-name')),
    );
    expect(editName.focusNode?.hasFocus, isTrue);
    tester.testTextInput.enterText('Main 2');
    await tester.pump();
    expect(editName.controller?.text, 'Main 2');
  });

  testWidgets('New stream: focus taken away while it opens (a closing menu) '
      'comes back to Name', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showStreamDialog(context, onSave: (a) async => a),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    TextField name() =>
        tester.widget<TextField>(find.byKey(const ValueKey('stream-name')));
    expect(name().focusNode?.hasFocus, isFalse);
    // Still mid-transition: Name is not snatched back on a timer.
    await tester.pump(const Duration(milliseconds: 50));
    expect(name().focusNode?.hasFocus, isFalse);
    await tester.pumpAndSettle();
    expect(name().focusNode?.hasFocus, isTrue);
  });

  testWidgets('New stream: a field the user focuses while it opens keeps it', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showStreamDialog(context, onSave: (a) async => a),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final seed = find.descendant(
      of: find.byKey(const ValueKey('stream-seed')),
      matching: find.byType(EditableText),
    );
    await tester.tap(seed);
    await tester.pump();
    await tester.pumpAndSettle();
    final name = tester.widget<TextField>(
      find.byKey(const ValueKey('stream-name')),
    );
    expect(name.focusNode?.hasFocus, isFalse);
    expect(tester.widget<EditableText>(seed).focusNode.hasFocus, isTrue);
  });

  test('seedShiftDays counts calendar days', () {
    expect(seedShiftDays(DateTime(2026, 10, 16), DateTime(2026, 10, 23)), 7);
    expect(seedShiftDays(DateTime(2026, 4, 10, 23), DateTime(2026, 4, 3)), -7);
  });

  testWidgets('changing the seed date shows the move note', (tester) async {
    final existing = BudgetStream(
      id: 'a1',
      name: 'Main',
      seedBalance: Decimal.zero,
      seedDate: DateTime(2026, 10, 16),
      lossThreshold: Decimal.zero,
      eventOrder: const ['t1', 't2', 't3'],
    );
    await _open(tester, existing: existing);
    expect(find.byKey(const ValueKey('seed-move-note')), findsNothing);
    await tester.ensureVisible(find.text('Fri 16 Oct 2026'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fri 16 Oct 2026'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('23'));
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text('All 3 events will move 7 days later'), findsOneWidget);
  });

  testWidgets(
    'P11: Stream settings reuses the palette picker and keeps the colour',
    (tester) async {
      final existing = testStream('s1', 'Wages', color: '#3D6FD8');
      final result = await _open(tester, existing: existing);
      expect(find.byKey(const ValueKey('stream-color')), findsOneWidget);
      expect(find.byKey(const ValueKey('stream-swatch-0')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('stream-swatch-4')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('stream-save')));
      await tester.pumpAndSettle();
      final saved = await result;
      expect(saved?.color, colorToHex(laneColors[4]));
    },
  );
}
