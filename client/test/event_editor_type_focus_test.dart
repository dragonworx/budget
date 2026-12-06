// Changing the event type must keep (or restore) focus on the primary
// numeric field, and must re-prime the soft keyboard inside the tap so
// iOS WebKit can raise it again. Tapping a type never saves.
import 'package:budget_client/boot/page_stub.dart' as page;
import 'package:budget_client/features/events/event_type_buttons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'loan_editor_test.dart' show events, pumpEditor;

Finder _input(String key) => find.descendant(
  of: find.byKey(ValueKey(key)),
  matching: find.byType(EditableText),
);

EditableText _field(WidgetTester tester, String key) =>
    tester.widget<EditableText>(_input(key));

Future<void> _tapKind(WidgetTester tester, String kind) async {
  final f = find.byKey(ValueKey('editor-kind-$kind'));
  await tester.ensureVisible(f);
  await tester.pump();
  await tester.tap(f);
  await tester.pump();
  await tester.pump(); // post-frame _focusAmount
}

void main() {
  setUp(() {
    page.kbHotspots.clear();
    page.primeSoftKeyboardCalls = 0;
  });

  testWidgets('amount keeps focus after changing type, and the keyboard is '
      're-primed; a type tap does not create a transaction', (tester) async {
    await pumpEditor(tester, width: 420);
    final amount = _input('editor-amount');
    expect(amount, findsOneWidget);
    expect(_field(tester, 'editor-amount').focusNode.hasFocus, isTrue);
    expect(page.kbHotspots.containsKey('editor-kind'), isTrue);
    expect(page.kbHotspots['editor-kind']!.kind, 'decimal');

    // Type pills themselves must not be able to take focus.
    final wells = tester.widgetList<InkWell>(
      find.descendant(
        of: find.byKey(const ValueKey('editor-kind')),
        matching: find.byType(InkWell),
      ),
    );
    expect(wells, isNotEmpty);
    expect(wells.every((w) => w.canRequestFocus == false), isTrue);

    final primed = page.primeSoftKeyboardCalls;
    await _tapKind(tester, 'debit');
    expect(find.byKey(const ValueKey('editor-amount')), findsOneWidget);
    expect(_field(tester, 'editor-amount').focusNode.hasFocus, isTrue);
    expect(
      _field(tester, 'editor-amount').controller.selection.baseOffset,
      greaterThanOrEqualTo(0),
    );
    expect(page.primeSoftKeyboardCalls, greaterThan(primed));

    final afterDebit = page.primeSoftKeyboardCalls;
    await _tapKind(tester, 'transfer');
    expect(_field(tester, 'editor-amount').focusNode.hasFocus, isTrue);
    expect(page.primeSoftKeyboardCalls, greaterThan(afterDebit));

    final afterTransfer = page.primeSoftKeyboardCalls;
    await _tapKind(tester, 'sync');
    expect(find.byKey(const ValueKey('editor-amount')), findsNothing);
    expect(find.byKey(const ValueKey('editor-sync-balance')), findsOneWidget);
    expect(_field(tester, 'editor-sync-balance').focusNode.hasFocus, isTrue);
    expect(page.primeSoftKeyboardCalls, greaterThan(afterTransfer));

    final afterSync = page.primeSoftKeyboardCalls;
    await _tapKind(tester, 'loan');
    expect(find.byKey(const ValueKey('loan-principal')), findsOneWidget);
    expect(_field(tester, 'loan-principal').focusNode.hasFocus, isTrue);
    expect(page.primeSoftKeyboardCalls, greaterThan(afterSync));

    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(
      _field(tester, 'loan-principal').focusNode.hasFocus,
      isTrue,
      reason: 'principal must keep focus after the loan preview lands',
    );
    expect(_field(tester, 'editor-label').focusNode.hasFocus, isFalse);

    expect(events.created, isEmpty);
  });

  testWidgets('changing type does not steal focus from the label field', (
    tester,
  ) async {
    await pumpEditor(tester, width: 420);
    final label = _input('editor-label');
    await tester.ensureVisible(label);
    await tester.tap(label);
    await tester.pump();
    expect(_field(tester, 'editor-label').focusNode.hasFocus, isTrue);
    expect(page.kbHotspots.containsKey('editor-kind'), isFalse);

    final primed = page.primeSoftKeyboardCalls;
    await _tapKind(tester, 'debit');
    expect(find.byKey(const ValueKey('editor-label')), findsOneWidget);
    expect(_field(tester, 'editor-label').focusNode.hasFocus, isTrue);
    expect(_field(tester, 'editor-amount').focusNode.hasFocus, isFalse);
    expect(page.primeSoftKeyboardCalls, primed);
    expect(events.created, isEmpty);
  });

  testWidgets('tapping the already-selected type restores amount focus', (
    tester,
  ) async {
    await pumpEditor(tester, width: 420);
    final amount = _input('editor-amount');
    expect(_field(tester, 'editor-amount').focusNode.hasFocus, isTrue);
    // A type-pill tap on iOS web blurs the field even when the type
    // does not change.
    _field(tester, 'editor-amount').focusNode.unfocus();
    await tester.pump();
    expect(_field(tester, 'editor-amount').focusNode.hasFocus, isFalse);

    final primed = page.primeSoftKeyboardCalls;
    await _tapKind(tester, 'debit');
    expect(amount, findsOneWidget);
    expect(_field(tester, 'editor-amount').focusNode.hasFocus, isTrue);
    expect(page.primeSoftKeyboardCalls, greaterThan(primed));
    expect(events.created, isEmpty);
  });
}
