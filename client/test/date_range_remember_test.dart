// The timeline's date range (the Events list dropdown) reopens after a
// reload on the preset last picked from the dropdown. Everything else that
// moves the range (a chart selection, Daily's day arrows, "Clear filter")
// is shown until the reload, and carries over to another stream's page in
// the same session, but is never remembered.
import 'package:budget_client/boot/page_stub.dart' as page;
import 'package:budget_client/data/api_client.dart';
import 'package:budget_client/data/models.dart';
import 'package:budget_client/data/repositories.dart';
import 'package:budget_client/features/timeline/balance_chart.dart';
import 'package:budget_client/features/timeline/date_range.dart';
import 'package:budget_client/features/timeline/saved_view.dart';
import 'package:budget_client/features/timeline/timeline_page.dart';
import 'package:budget_client/state/app_prefs.dart';
import 'package:budget_client/state/auth_providers.dart';
import 'package:budget_client/state/providers.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';

import 'support/fake_auth.dart';
import 'support/fake_categories.dart';

final _now = DateTime.now();
final _today = DateTime(_now.year, _now.month, _now.day);
final _yesterday = DateTime(_today.year, _today.month, _today.day - 1);

final _stream = BudgetStream(
  id: 'a',
  ownerId: 'u1',
  name: 'Everyday',
  seedBalance: Decimal.parse('1000'),
  seedDate: _today.subtract(const Duration(days: 40)),
  lossThreshold: Decimal.zero,
  role: Role.owner,
);

/// One payment ten days ago: none today, so Daily shows "No matches".
final _rent = BudgetEvent(
  id: 'rent',
  streamId: 'a',
  name: 'Rent',
  direction: EventDirection.debit,
  amount: Decimal.fromInt(10),
  startDate: _today.subtract(const Duration(days: 10)),
  recurrenceMode: RecurrenceMode.once,
  endMode: EndMode.never,
);

class _Streams extends StreamRepository {
  _Streams() : super(ApiClient());

  @override
  Future<StreamList> list() async => StreamList([_stream]);

  @override
  Future<BudgetStream> get(String id) async => _stream;

  @override
  Future<void> markOpened(String id) async {}

  @override
  Future<SavedView?> loadView(String id) async => null;

  @override
  Future<void> saveView(
    String id,
    SavedView view, {
    bool keepalive = false,
  }) async {}

  @override
  Future<BalanceSeries> balance(
    String streamId, {
    required DateTime from,
    required DateTime to,
  }) async => BalanceSeries(
    points: [
      BalancePoint(date: from, closingBalance: Decimal.parse('1000')),
      BalancePoint(date: to, closingBalance: Decimal.parse('1000')),
    ],
    occurrences: const [],
  );
}

class _Events extends EventRepository {
  _Events() : super(ApiClient());
  @override
  Future<List<BudgetEvent>> listForStream(String streamId) async => [_rent];
}

/// A fresh app session (as after a reload); browser storage is kept.
Future<ProviderContainer> _session(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final c = ProviderContainer(
    overrides: [
      authRepositoryProvider.overrideWithValue(
        FakeAuthRepository(user: adminUser),
      ),
      streamRepositoryProvider.overrideWithValue(_Streams()),
      categoryRepositoryProvider.overrideWith(
        (ref) => FakeCategoryRepository(ref.watch(eventRepositoryProvider)),
      ),
      eventRepositoryProvider.overrideWithValue(_Events()),
    ],
  );
  addTearDown(c.dispose);
  await c.read(authProvider.future);
  return c;
}

/// Opens a new timeline page in session [c] (closing any open one) and,
/// if [list], its Events list.
Future<void> _open(
  WidgetTester tester,
  ProviderContainer c, {
  bool list = true,
}) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: TimelinePage(streamId: 'a')),
    ),
  );
  await tester.pumpAndSettle();
  if (list) await _openList(tester);
}

Future<void> _openList(WidgetTester tester) async {
  if (find.byKey(const ValueKey('date-range-preset')).evaluate().isEmpty) {
    await tester.tap(find.byKey(const ValueKey('open-events')));
    await tester.pumpAndSettle();
  }
}

/// A reload: a new session over the same browser storage.
Future<void> _reload(WidgetTester tester) async =>
    _open(tester, await _session(tester));

/// The Events list dropdown's label.
Finder _dropdownShows(String label) => find.descendant(
  of: find.byKey(const ValueKey('date-range-preset')),
  matching: find.textContaining(label, findRichText: true),
);

/// Daily's date label shows [day].
Finder _dailyDate(DateTime day) => find.descendant(
  of: find.byKey(const ValueKey('date-range-daily-date')),
  matching: find.textContaining(DateFormat('EEE d MMM y').format(day)),
  matchRoot: true,
);

Future<void> _pick(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(const ValueKey('date-range-preset')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

String? get _remembered => appPrefs.getString(PrefKeys.dateRangePreset);

void main() {
  setUp(page.clearLocal);

  testWidgets('a dropdown pick is remembered across a reload', (tester) async {
    await _open(tester, await _session(tester));
    expect(_dropdownShows('All time'), findsOneWidget);
    await _pick(tester, 'Last month');
    expect(_dropdownShows('Last month'), findsOneWidget);
    expect(_remembered, 'lastMonth');

    await _reload(tester);
    expect(_dropdownShows('Last month'), findsOneWidget);
  });

  testWidgets('Daily reopens on today; the day arrows are not remembered', (
    tester,
  ) async {
    await _open(tester, await _session(tester));
    await _pick(tester, 'Daily');
    expect(_remembered, 'daily');
    await tester.tap(find.byKey(const ValueKey('date-range-prev-day')));
    await tester.pumpAndSettle();
    expect(_dailyDate(_yesterday), findsOneWidget);
    expect(_remembered, 'daily');

    await _reload(tester);
    expect(_dropdownShows('Daily'), findsOneWidget);
    expect(_dailyDate(_today), findsOneWidget);
  });

  testWidgets('"Clear filter" shows All time but is not remembered', (
    tester,
  ) async {
    saveDateRangePreset(DateRangePreset.daily);
    await _open(tester, await _session(tester));
    expect(find.text('No transactions on this day.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('events-clear-filters')));
    await tester.pumpAndSettle();
    expect(_dropdownShows('All time'), findsOneWidget);
    expect(find.text('Rent'), findsWidgets);
    expect(_remembered, 'daily');

    await _reload(tester);
    expect(_dropdownShows('Daily'), findsOneWidget);
  });

  testWidgets('a chart selection is shown but not remembered', (tester) async {
    saveDateRangePreset(DateRangePreset.thisMonth);
    await _open(tester, await _session(tester), list: false);

    // A selection on the chart (press-and-hold, see selection_mode_test)
    // reports its days to the page: here one day, which shows as Daily.
    tester.widget<BalanceChart>(find.byType(BalanceChart)).onRangeChanged!(
      DateRange.fromDates(_yesterday, _yesterday),
    );
    await tester.pumpAndSettle();
    await _openList(tester);
    expect(_dropdownShows('Daily'), findsOneWidget);
    expect(_remembered, 'thisMonth');

    await _reload(tester);
    expect(_dropdownShows('This month'), findsOneWidget);
  });

  testWidgets('another stream page in the same session keeps the shown range', (
    tester,
  ) async {
    final c = await _session(tester);
    await _open(tester, c);
    await _pick(tester, 'Daily');
    await tester.tap(find.byKey(const ValueKey('date-range-prev-day')));
    await tester.pumpAndSettle();

    // Another stream's timeline: this page closes, a new one opens.
    await _open(tester, c);
    expect(_dailyDate(_yesterday), findsOneWidget);
    expect(_remembered, 'daily');
  });
}
