// Changing the event type must keep (or restore) focus on the primary
// numeric field, and must re-prime the soft keyboard inside the tap so
// iOS WebKit can raise it again. Tapping a type never saves.
import 'package:budget_client/boot/page_stub.dart' as page;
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

  testWidgets('refocus waits for the keyboard handoff to settle, then wins '
      'over a Label focus (Sync → Loan)', (tester) async {
    await pumpEditor(tester, width: 420);
    expect(_field(tester, 'editor-amount').focusNode.hasFocus, isTrue);

    await _tapKind(tester, 'sync');
    expect(_field(tester, 'editor-sync-balance').focusNode.hasFocus, isTrue);

    // The type tap primes the proxy; its handoff has not settled yet.
    page.softKeyboardHandoffPendingForTest = true;
    await _tapKind(tester, 'loan');
    await tester.pump();
    final principal = _field(tester, 'loan-principal').focusNode;

    // A compatibility click focuses Label before the handoff settles.
    final label = _field(tester, 'editor-label').focusNode;
    label.requestFocus();
    await tester.pump();
    await tester.pump();
    expect(label.hasFocus, isTrue);
    expect(
      principal.hasFocus,
      isFalse,
      reason: 'refocus must wait until the keyboard handoff settles',
    );

    // Still waiting: the restore has not run yet.
    page.completeSoftKeyboardHandoffForTest();
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(principal.hasFocus, isTrue, reason: 'Amount borrowed after handoff');
    expect(label.hasFocus, isFalse);
  });

  testWidgets('no refocus when nothing numeric had focus before the type tap '
      'and Label had it', (tester) async {
    await pumpEditor(tester, width: 420);
    final label = _input('editor-label');
    await tester.ensureVisible(label);
    await tester.tap(label);
    await tester.pump();
    expect(_field(tester, 'editor-label').focusNode.hasFocus, isTrue);
    await _tapKind(tester, 'loan');
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(_field(tester, 'editor-label').focusNode.hasFocus, isTrue);
    expect(_field(tester, 'loan-principal').focusNode.hasFocus, isFalse);
  });

  testWidgets('Debit → Sync moves focus to the new Actual balance field, '
      'and Sync → Debit back to Amount (after the keyboard handoff)', (
    tester,
  ) async {
    await pumpEditor(tester, width: 420);
    await _tapKind(tester, 'debit');
    expect(_field(tester, 'editor-amount').focusNode.hasFocus, isTrue);

    // Debit → Sync: Amount is replaced by the Actual balance field.
    page.softKeyboardHandoffPendingForTest = true;
    await _tapKind(tester, 'sync');
    expect(find.byKey(const ValueKey('editor-amount')), findsNothing);
    final sync = _field(tester, 'editor-sync-balance').focusNode;
    page.completeSoftKeyboardHandoffForTest();
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1300));
    expect(sync.hasFocus, isTrue, reason: 'Actual balance gets focus');
    expect(
      page.softKeyboardTargetedHandoffs.last,
      contains('Actual balance'),
      reason: 'DOM handoff targets the Actual balance input',
    );

    // Sync → Debit: back to the Amount field.
    page.softKeyboardHandoffPendingForTest = true;
    await _tapKind(tester, 'debit');
    expect(find.byKey(const ValueKey('editor-sync-balance')), findsNothing);
    final amount = _field(tester, 'editor-amount').focusNode;
    page.completeSoftKeyboardHandoffForTest();
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1300));
    expect(amount.hasFocus, isTrue, reason: 'Amount gets focus back');
    expect(page.softKeyboardTargetedHandoffs.last, contains('Amount'));
    expect(events.created, isEmpty);
  });

  // A field swapped in under the already-focused node (Amount → "Actual
  // balance" share it) got no focus change, so it never opened a text
  // connection: it looked focused but typing went nowhere.
  testWidgets('Debit → Sync → Debit: the swapped-in field accepts typing', (
    tester,
  ) async {
    await pumpEditor(tester, width: 420);
    expect(tester.testTextInput.hasAnyClients, isTrue);

    await _tapKind(tester, 'sync');
    await tester.pump(const Duration(milliseconds: 1300));
    expect(_field(tester, 'editor-sync-balance').focusNode.hasFocus, isTrue);
    expect(tester.testTextInput.hasAnyClients, isTrue);
    tester.testTextInput.enterText('1500');
    await tester.pump();
    expect(_field(tester, 'editor-sync-balance').controller.text, '1500');

    await _tapKind(tester, 'debit');
    await tester.pump(const Duration(milliseconds: 1300));
    expect(_field(tester, 'editor-amount').focusNode.hasFocus, isTrue);
    expect(tester.testTextInput.hasAnyClients, isTrue);
    tester.testTextInput.enterText('42');
    await tester.pump();
    expect(_field(tester, 'editor-amount').controller.text, '42');
    expect(events.created, isEmpty);
  });

  // Text typed on the keyboard proxy before the handoff goes to the field
  // that has focus (it used to always go to the hidden Amount).
  testWidgets('proxy text lands in the focused field, not always Amount', (
    tester,
  ) async {
    await pumpEditor(tester, width: 420);
    final handler = page.softKeyboardTextHandler;
    expect(handler, isNotNull);
    handler!('12');
    await tester.pump();
    expect(_field(tester, 'editor-amount').controller.text, '12');

    await _tapKind(tester, 'sync');
    await tester.pump(const Duration(milliseconds: 1300));
    final balance = _field(tester, 'editor-sync-balance').controller.text;
    page.softKeyboardTextHandler!('${balance}3');
    await tester.pump();
    expect(
      _field(tester, 'editor-sync-balance').controller.text,
      '${balance}3',
    );

    final label = _input('editor-label');
    expect(label, findsNothing, reason: 'a sync has no Label');
    await _tapKind(tester, 'debit');
    await tester.pump(const Duration(milliseconds: 1300));
    final amount = _field(tester, 'editor-amount').controller.text;
    final labelField = _input('editor-label');
    await tester.ensureVisible(labelField);
    await tester.tap(labelField);
    await tester.pump();
    page.softKeyboardTextHandler!('Rent');
    await tester.pump();
    expect(_field(tester, 'editor-label').controller.text, 'Rent');
    expect(_field(tester, 'editor-amount').controller.text, amount);
  });

  // An editor that closes after the next editor's tap started a new
  // keyboard session must not drop that keyboard.
  testWidgets('closing an editor releases only its own keyboard session', (
    tester,
  ) async {
    await pumpEditor(tester, width: 420);
    final released = page.releaseSoftKeyboardCalls;
    page.startSoftKeyboardSessionForTest();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    expect(page.releaseSoftKeyboardCalls, released);

    await pumpEditor(tester, width: 420);
    final own = page.releaseSoftKeyboardCalls;
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    expect(page.releaseSoftKeyboardCalls, own + 1);
  });
}
