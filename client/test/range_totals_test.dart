import 'package:budget_client/data/api_client.dart';
import 'package:budget_client/data/models.dart';
import 'package:budget_client/data/repositories.dart';
import 'package:budget_client/features/events/event_types.dart';
import 'package:budget_client/features/events/events_panel.dart';
import 'package:budget_client/features/events/range_totals.dart';
import 'package:budget_client/features/timeline/date_range.dart';
import 'package:budget_client/state/providers.dart';
import 'package:budget_client/theme/app_theme.dart';
import 'package:clock/clock.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_categories.dart';
import 'support/fake_loans.dart';

BudgetEvent ev(
  String id, {
  String? name,
  DateTime? start,
  EventDirection dir = EventDirection.debit,
  String amount = '10',
  RecurrenceMode mode = RecurrenceMode.once,
  RecurrenceUnit unit = RecurrenceUnit.weeks,
  int interval = 1,
  EndMode end = EndMode.never,
  DateTime? endDate,
  int? count,
  String kind = 'standard',
  bool enabled = true,
  bool categoryHidden = false,
  String? categoryId,
  TransferLink? transfer,
}) => BudgetEvent(
  id: id,
  streamId: 'p',
  name: name ?? id,
  direction: dir,
  amount: Decimal.parse(amount),
  startDate: start ?? DateTime(2026, 1, 1),
  recurrenceMode: mode,
  interval: mode == RecurrenceMode.once ? null : interval,
  unit: mode == RecurrenceMode.once ? null : unit,
  endMode: end,
  endDate: endDate,
  occurrenceCount: count,
  kind: kind,
  enabled: enabled,
  categoryHidden: categoryHidden,
  categoryId: categoryId,
  transfer: transfer,
);

final _today = DateTime(2026, 11, 26);

BudgetStream streamFor() => BudgetStream(
  id: 'p',
  ownerId: 'u1',
  name: 'Everyday',
  seedBalance: Decimal.parse('1000'),
  seedDate: DateTime(2026, 1, 1),
  lossThreshold: Decimal.zero,
  role: Role.owner,
);

class _StreamRepo extends StreamRepository {
  _StreamRepo(this.stream) : super(ApiClient());
  final BudgetStream stream;
  @override
  Future<BudgetStream> get(String id) async => stream;
}

Future<void> pumpPanel(
  WidgetTester tester, {
  required Size size,
  required List<BudgetEvent> items,
  DateRange range = DateRange.allTime,
  FakeLoanEventRepository? events,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final stream = streamFor();
  final repo = events ?? FakeLoanEventRepository({'p': items});
  final rangeN = ValueNotifier(range);
  addTearDown(rangeN.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        streamRepositoryProvider.overrideWithValue(_StreamRepo(stream)),
        eventRepositoryProvider.overrideWithValue(repo),
        categoryRepositoryProvider.overrideWith(
          (ref) => FakeCategoryRepository(ref.watch(eventRepositoryProvider)),
        ),
      ],
      child: MaterialApp(
        theme: AppTheme.dark(),
        home: Scaffold(
          body: EventsPanel(
            stream: stream,
            rangeListenable: rangeN,
            onRangeChanged: (r) => rangeN.value = r,
            skipsFor: (_) => const {},
            onPanelClosed: (_) {},
            onChanged: () {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Rect listViewport(WidgetTester tester) {
  final scrollable = find.descendant(
    of: find.byKey(const ValueKey('events-panel-body')),
    matching: find.byType(Scrollable),
  );
  return tester.getRect(scrollable.first);
}

void main() {
  test('sums occurrences in the range; a weekly credit counts each week', () {
    final salary = ev(
      'sal',
      name: 'Salary',
      dir: EventDirection.credit,
      amount: '1000',
      start: DateTime(2026, 11, 2), // Monday
      mode: RecurrenceMode.every,
      unit: RecurrenceUnit.weeks,
    );
    final rent = ev(
      'rent',
      name: 'Rent',
      amount: '1800',
      start: DateTime(2026, 11, 1),
      mode: RecurrenceMode.once,
    );
    withClock(Clock.fixed(_today), () {
      final month = DateRange.fromPreset(DateRangePreset.thisMonth);
      final t = rangeMoneyTotals(
        [salary, rent],
        rangeStart: month.start,
        rangeEnd: month.end,
      );
      // Mondays in Nov 2026: 2, 9, 16, 23, 30 → 5 × $1,000
      expect(t.inCents, 5000 * 100);
      expect(t.outCents, 1800 * 100);
      expect(t.netCents, 3200 * 100);
    });
  });

  test('excludes Sync, hidden series and skipped dates; transfers count', () {
    final sync = ev(
      'sync',
      name: 'Sync pin',
      dir: EventDirection.credit,
      amount: '50',
      start: DateTime(2026, 11, 10),
      kind: 'sync',
    );
    final hidden = ev(
      'hid',
      name: 'Hidden',
      amount: '99',
      start: DateTime(2026, 11, 10),
      enabled: false,
    );
    final skipped = ev(
      'skip',
      name: 'Skipped once',
      dir: EventDirection.credit,
      amount: '40',
      start: DateTime(2026, 11, 10),
    );
    final xfer = ev(
      'xfer',
      name: 'To savings',
      amount: '25',
      start: DateTime(2026, 11, 10),
      transfer: const TransferLink(peerStreamId: 'other'),
    );
    final month = DateRange.fromPreset(DateRangePreset.thisMonth, _today);
    final t = rangeMoneyTotals(
      [sync, hidden, skipped, xfer],
      rangeStart: month.start,
      rangeEnd: month.end,
      now: _today,
      skipsFor: (id) =>
          id == 'skip' ? {DateTime(2026, 11, 10)} : const <DateTime>{},
    );
    expect(t.inCents, 0);
    expect(t.outCents, 25 * 100);
    expect(t.netCents, -25 * 100);
  });

  test('Daily is a single day; type and category filters are respected', () {
    final thu = ev(
      'thu',
      name: 'Thursday once',
      dir: EventDirection.credit,
      amount: '30',
      start: DateTime(2026, 11, 26),
    );
    final wed = ev(
      'wed',
      name: 'Wednesday once',
      amount: '8',
      start: DateTime(2026, 11, 25),
    );
    final food = ev(
      'food',
      name: 'Lunch',
      amount: '12',
      start: DateTime(2026, 11, 26),
      categoryId: 'c1',
    );
    withClock(Clock.fixed(_today), () {
      final day = DateRange.fromPreset(DateRangePreset.daily);
      final all = rangeMoneyTotals(
        [thu, wed, food],
        rangeStart: day.start,
        rangeEnd: day.end,
      );
      expect(all.inCents, 30 * 100);
      expect(all.outCents, 12 * 100);
      final onlyFood = rangeMoneyTotals(
        filterEvents([thu, wed, food], const {}, category: 'c1'),
        rangeStart: day.start,
        rangeEnd: day.end,
      );
      expect(onlyFood.inCents, 0);
      expect(onlyFood.outCents, 12 * 100);
      final credits = rangeMoneyTotals(
        filterEvents([thu, wed, food], {EventType.credit}),
        rangeStart: day.start,
        rangeEnd: day.end,
      );
      expect(credits.inCents, 30 * 100);
      expect(credits.outCents, 0);
    });
  });

  test('rangeTotalsTextStyle is 1.5× labelSmall for labels and amounts', () {
    const small = TextStyle(fontSize: 11, height: 1.4);
    final style = rangeTotalsTextStyle(small);
    expect(style.fontSize, 11 * rangeTotalsFontScale);
    expect(rangeTotalsFontScale, 1.5);
  });

  testWidgets('the list shows In, Out and Net for the selected range', (
    tester,
  ) async {
    final salary = ev(
      'sal',
      name: 'Salary',
      dir: EventDirection.credit,
      amount: '1000',
      start: DateTime(2026, 11, 2),
      mode: RecurrenceMode.every,
      unit: RecurrenceUnit.weeks,
    );
    final rent = ev(
      'rent',
      name: 'Rent',
      amount: '1800',
      start: DateTime(2026, 11, 1),
    );
    await withClock(Clock.fixed(_today), () async {
      await pumpPanel(
        tester,
        size: const Size(390, 844),
        items: [salary, rent],
        range: DateRange.fromPreset(DateRangePreset.thisMonth),
      );
      final bar = find.byKey(const ValueKey('events-range-totals'));
      expect(bar, findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('events-range-totals-in')))
            .data,
        '+\$5,000',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('events-range-totals-out')))
            .data,
        '−\$1,800',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('events-range-totals-net')))
            .data,
        '+\$3,200',
      );
      expect(
        find.descendant(of: bar, matching: find.text('In')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: bar, matching: find.text('Out')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: bar, matching: find.text('Net')),
        findsOneWidget,
      );
      final expectedSize =
          (Theme.of(tester.element(bar)).textTheme.labelSmall!.fontSize ?? 11) *
          rangeTotalsFontScale;
      final amount = tester.widget<Text>(
        find.byKey(const ValueKey('events-range-totals-in')),
      );
      expect(amount.style?.fontSize, expectedSize);
      final label = tester.widget<Text>(
        find.descendant(of: bar, matching: find.text('In')),
      );
      expect(label.style?.fontSize, expectedSize);
    });
  });

  testWidgets('totals fit at 320px and follow the Daily range', (tester) async {
    final thu = ev(
      'thu',
      name: 'Thursday once',
      dir: EventDirection.credit,
      amount: '30',
      start: DateTime(2026, 11, 26),
    );
    await withClock(Clock.fixed(_today), () async {
      await pumpPanel(
        tester,
        size: const Size(320, 640),
        items: [thu],
        range: DateRange.fromPreset(DateRangePreset.daily),
      );
      expect(tester.takeException(), isNull);
      final bar = tester.getRect(
        find.byKey(const ValueKey('events-range-totals')),
      );
      expect(bar.left, greaterThanOrEqualTo(-0.5));
      expect(bar.right, lessThanOrEqualTo(320.5));
      expect(
        find.byKey(const ValueKey('events-range-totals-in')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('events-range-totals-net')),
        findsOneWidget,
      );
    });
  });

  testWidgets('the last row stays reachable after adding a transaction', (
    tester,
  ) async {
    final items = [
      for (var i = 0; i < 16; i++)
        ev('row-$i', name: 'Row $i', start: DateTime(2026, 1, 1 + i)),
    ];
    final repo = FakeLoanEventRepository({'p': List.of(items)});
    await pumpPanel(
      tester,
      size: const Size(390, 500),
      items: items,
      events: repo,
    );
    expect(find.text('Row 0'), findsOneWidget);
    expect(find.text('Row 15'), findsNothing);

    final added = ev('row-new', name: 'Brand new', start: DateTime(2026, 6, 1));
    final container = ProviderScope.containerOf(
      tester.element(find.byType(EventsPanel)),
    );
    await container.read(eventsProvider('p').notifier).create(added);
    await tester.pumpAndSettle();

    expect(find.text('Brand new'), findsOneWidget);
    final list = listViewport(tester);
    final row = tester.getRect(find.text('Brand new'));
    expect(
      row.bottom,
      lessThanOrEqualTo(list.bottom + 0.5),
      reason: 'new row should be scrolled fully into the list viewport',
    );
    expect(row.top, greaterThanOrEqualTo(list.top - 0.5));

    await tester.scrollUntilVisible(
      find.text('Row 0'),
      -80,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('Brand new'), findsNothing);
    await tester.scrollUntilVisible(
      find.text('Brand new'),
      80,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    final again = tester.getRect(find.text('Brand new'));
    final list2 = listViewport(tester);
    expect(again.bottom, lessThanOrEqualTo(list2.bottom + 0.5));
    expect(again.top, greaterThanOrEqualTo(list2.top - 0.5));
  });
}
