// Narrow phones and large text sizes (the browser's or the OS's text size)
// on the Streams home, its dialogs, the admin page, the View menu and the
// category charts: nothing overflows, is cut off top or bottom, or is
// ellipsized while the row still has room. The test font is wider than the
// app's, so a layout that holds here has margin in the app.
import 'dart:async';

import 'package:budget_client/app.dart';
import 'package:budget_client/boot/page_stub.dart' as page;
import 'package:budget_client/data/models.dart';
import 'package:budget_client/data/sharing.dart';
import 'package:budget_client/features/admin/admin_page.dart';
import 'package:budget_client/features/events/range_totals.dart';
import 'package:budget_client/features/streams/reset_stream_dialog.dart';
import 'package:budget_client/features/streams/stream_home_layout.dart';
import 'package:budget_client/features/streams/streams_page.dart';
import 'package:budget_client/features/timeline/category_charts_sheet.dart';
import 'package:budget_client/features/timeline/category_totals.dart';
import 'package:budget_client/features/timeline/combined.dart';
import 'package:budget_client/features/timeline/date_range.dart';
import 'package:budget_client/features/timeline/view_menu.dart';
import 'package:budget_client/state/auth_providers.dart';
import 'package:budget_client/state/providers.dart';
import 'package:budget_client/theme/app_theme.dart';
import 'package:budget_client/widgets/confirm_dialog.dart';
import 'package:budget_client/widgets/conflict_dialog.dart';
import 'package:budget_client/widgets/date_range_preset_control.dart';
import 'package:budget_client/widgets/money_text.dart';
import 'package:clock/clock.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_auth.dart';
import 'support/fake_streams.dart';

final ThemeData _theme = runZonedGuarded(AppTheme.dark, (_, _) {})!;

void _size(WidgetTester tester, Size size, {double scale = 1}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

/// The text's lines are not cut off at the top or bottom of its box.
void _expectFullHeight(WidgetTester tester, Finder text, String reason) {
  final p = tester.renderObject<RenderParagraph>(text);
  expect(
    p.size.height + 0.5,
    greaterThanOrEqualTo(p.getMinIntrinsicHeight(p.size.width)),
    reason: '$reason is cut off',
  );
}

Future<void> _home(
  WidgetTester tester,
  List<BudgetStream> streams, {
  required String layout,
  Map<String, Decimal>? todayBalances,
}) async {
  page.clearLocal();
  writeStreamHomeLayout(layout);
  final c = ProviderContainer(
    overrides: [
      authRepositoryProvider.overrideWithValue(
        FakeAuthRepository(user: adminUser),
      ),
      streamRepositoryProvider.overrideWithValue(
        FakeStreamRepository(streams: streams, lastStreamId: 'gone'),
      ),
      if (todayBalances != null)
        todayBalanceProvider.overrideWith((ref, id) async => todayBalances[id]),
    ],
  );
  addTearDown(c.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(container: c, child: const BudgetApp()),
  );
  await tester.pumpAndSettle();
}

/// Opens the dialog [open] shows from a plain page.
Future<void> _dialog(
  WidgetTester tester,
  Future<void> Function(BuildContext context) open,
) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: _theme,
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => open(context),
            child: const Text('go'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('go'));
  await tester.pumpAndSettle();
}

void main() {
  setUp(page.clearLocal);

  group('Streams home', () {
    final shared = testStream(
      'b1',
      'Joint',
      shared: true,
      role: Role.editor,
      ownerName: 'Sam',
    );

    for (final scale in const [1.0, 1.3]) {
      testWidgets('grid: a shared card keeps its role chip and name whole '
          'on the name line (text ×$scale)', (tester) async {
        _size(tester, const Size(800, 900), scale: scale);
        await _home(tester, [
          testStream('a1', 'Everyday'),
          shared,
        ], layout: 'grid');
        expect(tester.takeException(), isNull);

        final chip = find.byKey(const ValueKey('role-chip-editor'));
        // Full size (not shrunk to fit) and its label not cut off.
        expect(
          tester.getRect(chip).height,
          closeTo(tester.getSize(chip).height, 0.01),
        );
        _expectFullHeight(
          tester,
          find.descendant(of: chip, matching: find.byType(Text)),
          'role chip',
        );
        _expectFullHeight(tester, find.text('Joint'), 'name');
        _expectFullHeight(tester, find.text('Shared by Sam'), 'owner line');

        final card = tester.getRect(
          find.byKey(const ValueKey('stream-card-b1')),
        );
        expect(
          card.height,
          closeTo(streamCardExtent(TextScaler.linear(scale)), 0.01),
        );
        expect(tester.getRect(chip).right, lessThan(card.right));
      });
    }

    testWidgets('grid at text ×2: the role chip shrinks into the card '
        'instead of overflowing it', (tester) async {
      _size(tester, const Size(1280, 800), scale: 2);
      await _home(tester, [shared], layout: 'grid');
      expect(tester.takeException(), isNull);
      final card = tester.getRect(find.byKey(const ValueKey('stream-card-b1')));
      final chip = tester.getRect(
        find.byKey(const ValueKey('role-chip-editor')),
      );
      expect(chip.right, lessThan(card.right));
      _expectFullHeight(tester, find.text('Joint'), 'name');
    });

    testWidgets('list: a six-figure balance shrinks to fit instead of '
        'losing its last digits', (tester) async {
      _size(tester, const Size(390, 844));
      await _home(
        tester,
        [testStream('a1', 'Everyday')],
        layout: 'list',
        todayBalances: {'a1': Decimal.fromInt(-123456)},
      );
      expect(tester.takeException(), isNull);
      final balance = find.text(formatHomeBalance(-123456));
      expect(balance, findsOneWidget);
      final p = tester.renderObject<RenderParagraph>(balance);
      expect(p.didExceedMaxLines, isFalse);
      expect(tester.getRect(balance).width, lessThanOrEqualTo(88.5));
    });

    testWidgets('list: the name takes the row up to the role chip, which '
        'sits at the row end', (tester) async {
      _size(tester, const Size(600, 900));
      await _home(
        tester,
        [
          testStream(
            'b1',
            'Joint savings for the holiday fund',
            shared: true,
            role: Role.editor,
            ownerName: 'Sam',
          ),
        ],
        layout: 'list',
        todayBalances: {'b1': Decimal.fromInt(12)},
      );
      expect(tester.takeException(), isNull);
      final chip = tester.getRect(
        find.byKey(const ValueKey('role-chip-editor')),
      );
      final name = tester.getRect(
        find.text('Joint savings for the holiday fund'),
      );
      final balance = tester.getRect(
        find
            .ancestor(
              of: find.text(formatHomeBalance(12)),
              matching: find.byType(FittedBox),
            )
            .first,
      );
      // [name][8][chip] fills the row up to the gap before the balance
      // (the chip at its full size, not shrunk into half the row).
      expect(chip.right, closeTo(balance.left - 8, 0.5));
      expect(name.right, closeTo(chip.left - 8, 0.5));
    });

    testWidgets('header at 320 and text ×2: the title is not cut off and '
        'the row does not overflow', (tester) async {
      _size(tester, const Size(320, 640), scale: 2);
      await _home(tester, [
        testStream('a1', 'Everyday'),
        testStream('a2', 'Savings'),
      ], layout: 'list');
      expect(tester.takeException(), isNull);
      final title = find.byKey(const ValueKey('streams-title'));
      _expectFullHeight(tester, title, 'title');
      expect(
        tester.getRect(title).right,
        lessThanOrEqualTo(
          tester.getRect(find.byKey(const ValueKey('new-stream'))).left,
        ),
      );
    });
  });

  group('dialogs at 320 and text ×2 scroll instead of cutting off', () {
    testWidgets('version conflict', (tester) async {
      _size(tester, const Size(320, 640), scale: 2);
      await _dialog(tester, showConflictDialog);
      expect(tester.takeException(), isNull);
      _expectFullHeight(
        tester,
        find.textContaining('This was changed since you opened it'),
        'message',
      );
      expect(
        tester.getRect(find.byKey(const ValueKey('conflict-overwrite'))).bottom,
        lessThanOrEqualTo(640),
      );
    });

    testWidgets('confirm', (tester) async {
      _size(tester, const Size(320, 640), scale: 2);
      await _dialog(
        tester,
        (context) => showConfirmDialog(
          context,
          title: 'Delete category?',
          message:
              'Transactions in this category keep their amounts but lose '
              'the category. This cannot be undone.',
        ),
      );
      expect(tester.takeException(), isNull);
      _expectFullHeight(
        tester,
        find.textContaining('This cannot be undone'),
        'message',
      );
    });

    testWidgets('empty stream', (tester) async {
      _size(tester, const Size(320, 640), scale: 2);
      await _dialog(
        tester,
        (context) => showResetStreamDialog(
          context,
          streamName: 'Household everyday spending',
          transactionCount: 12,
          transferCount: 2,
        ),
      );
      expect(tester.takeException(), isNull);
      _expectFullHeight(
        tester,
        find.textContaining('Household everyday spending'),
        'message',
      );
      expect(
        tester
            .getRect(find.byKey(const ValueKey('reset-stream-confirm')))
            .bottom,
        lessThanOrEqualTo(640),
      );
    });
  });

  testWidgets('admin at 320 and text ×2: a user\'s tags wrap under the name '
      'instead of overflowing', (tester) async {
    _size(tester, const Size(320, 640), scale: 2);
    final ali = UserRef(
      id: 'u9',
      email: 'ali@example.com',
      name: 'Alexandra Featherstone',
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authRepositoryProvider.overrideWithValue(
            FakeAuthRepository(user: adminUser),
          ),
          adminUsersProvider.overrideWith(
            (ref) async => [
              AdminUser(user: ali, isAdmin: true, disabled: true),
            ],
          ),
        ],
        child: MaterialApp(theme: _theme, home: const AdminPage()),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final row = tester.getRect(
      find.byKey(const ValueKey('admin-user-ali@example.com')),
    );
    for (final tag in ['Admin', 'Disabled']) {
      final chip = find.descendant(
        of: find.byKey(const ValueKey('admin-user-ali@example.com')),
        matching: find.text(tag),
      );
      expect(tester.getRect(chip).right, lessThan(row.right));
    }
  });

  testWidgets('View menu at 320 and text ×2: a view-only stream\'s row stays '
      'inside the menu', (tester) async {
    _size(tester, const Size(320, 640), scale: 2);
    await tester.pumpWidget(
      MaterialApp(
        theme: _theme,
        home: Scaffold(
          body: ViewMenu(
            compact: true,
            streams: const [
              CombinedStream(
                id: 's2',
                name: 'Joint savings for the holiday fund',
                color: Colors.teal,
                canEdit: false,
              ),
            ],
            combined: const {},
            onToday: () {},
            onSeed: () {},
            onGoToDate: () {},
            onToggleStream: (_) {},
            builder: (context, open) =>
                TextButton(onPressed: open, child: const Text('view')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('view'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final panel = tester.getRect(find.byKey(const ValueKey('app-menu-panel')));
    expect(tester.getRect(find.text('view only')).right, lessThan(panel.right));
  });

  group('text fitted at the user\'s text size', () {
    testWidgets('the date range shows its dates only when they fit at that '
        'size, and keeps the preset name whole', (tester) async {
      final range = withClock(
        Clock.fixed(DateTime(2026, 11, 26)),
        () => DateRange.fromPreset(DateRangePreset.thisMonth),
      );
      Future<void> pump(double scale) async {
        _size(tester, const Size(800, 600), scale: scale);
        await tester.pumpWidget(
          MaterialApp(
            theme: _theme,
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 600,
                  child: DateRangePresetControl(
                    range: range,
                    onChanged: (_) {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await pump(1);
      expect(
        find.textContaining('Nov 2026', findRichText: true),
        findsOneWidget,
      );
      await pump(2);
      expect(find.textContaining('Nov 2026', findRichText: true), findsNothing);
      final label = tester.renderObject<RenderParagraph>(
        find.textContaining('This month', findRichText: true),
      );
      expect(label.didExceedMaxLines, isFalse);
    });

    testWidgets('the In / Out / Net figures shrink to fit at 320 and text '
        '×1.3 instead of ellipsizing', (tester) async {
      _size(tester, const Size(320, 640), scale: 1.3);
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme,
          home: const Scaffold(
            body: EventsRangeTotals(
              totals: RangeMoneyTotals(
                inCents: 24712345678,
                outCents: 389123456,
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final bar = tester.getRect(
        find.byKey(const ValueKey('events-range-totals')),
      );
      for (final id in ['in', 'out', 'net']) {
        final figure = find.byKey(ValueKey('events-range-totals-$id'));
        final p = tester.renderObject<RenderParagraph>(figure);
        expect(p.didExceedMaxLines, isFalse, reason: id);
        expect(tester.getRect(figure).right, lessThanOrEqualTo(bar.right));
      }
    });

    testWidgets('pie labels are placed at the size they are drawn, so none '
        'is cut off (text ×1.3)', (tester) async {
      _size(tester, const Size(390, 844), scale: 1.3);
      BudgetEvent ev(String id, String cat) => BudgetEvent(
        id: id,
        streamId: 's',
        name: id,
        direction: EventDirection.debit,
        amount: Decimal.fromInt(1),
        startDate: DateTime(2026, 11, 1),
        recurrenceMode: RecurrenceMode.once,
        endMode: EndMode.never,
        categoryId: cat,
      );
      Occurrence o(String id, int cents) => Occurrence(
        eventId: id,
        date: DateTime(2026, 11, 10),
        signedDelta: Decimal.fromInt(cents).shift(-2),
      );
      final totals = summarizeCategories(
        occurrences: [o('g', -6000), o('r', -2500), o('t', -1500)],
        start: DateTime(2026, 11, 1),
        end: DateTime(2026, 11, 30),
        events: {
          'g': ev('g', 'groc'),
          'r': ev('r', 'rent'),
          't': ev('t', 'tran'),
        },
        categories: [
          Category(
            id: 'groc',
            streamId: 's',
            name: 'Groceries',
            color: '#4CAF50',
          ),
          Category(id: 'rent', streamId: 's', name: 'Rent', color: '#2196F3'),
          Category(
            id: 'tran',
            streamId: 's',
            name: 'Transport',
            color: '#FF9800',
          ),
        ],
      );
      final range = withClock(
        Clock.fixed(DateTime(2026, 11, 26)),
        () => DateRange.fromPreset(DateRangePreset.thisMonth),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme,
          home: Scaffold(
            body: CategoryChartsView(
              range: range,
              onRangeChanged: (_) {},
              totals: totals,
              hasEvents: true,
              onClose: () {},
              showHandle: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      for (final id in ['groc', 'rent', 'tran']) {
        final label = find.descendant(
          of: find.byKey(ValueKey('charts-pie-label-$id')),
          matching: find.byType(Text),
        );
        expect(tester.widget<Text>(label).textScaler, TextScaler.noScaling);
        _expectFullHeight(tester, label, id);
      }
    });
  });
}
