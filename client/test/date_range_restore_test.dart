// The timeline's date range (the Events list dropdown) comes back from the
// server when this browser's storage has lost it (e.g. across a deploy),
// and a range picked here is saved there.
import 'dart:async';

import 'package:budget_client/boot/page_stub.dart' as page;
import 'package:budget_client/data/api_client.dart';
import 'package:budget_client/data/models.dart';
import 'package:budget_client/data/repositories.dart';
import 'package:budget_client/features/timeline/date_range.dart';
import 'package:budget_client/features/timeline/saved_view.dart';
import 'package:budget_client/features/timeline/timeline_page.dart';
import 'package:budget_client/state/auth_providers.dart';
import 'package:budget_client/state/providers.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_auth.dart';
import 'support/fake_categories.dart';

final _now = DateTime.now();
final _today = DateTime(_now.year, _now.month, _now.day);

final _stream = BudgetStream(
  id: 'a',
  ownerId: 'u1',
  name: 'Everyday',
  seedBalance: Decimal.parse('1000'),
  seedDate: _today.subtract(const Duration(days: 40)),
  lossThreshold: Decimal.zero,
  role: Role.owner,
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
  Future<List<BudgetEvent>> listForStream(String streamId) async => const [];
}

/// In-memory `/api/prefs`.
class _Prefs extends PrefsRepository {
  _Prefs(this.server) : super(ApiClient());

  StoredDateRange? server;
  final saves = <StoredDateRange>[];

  /// Holds the server's answer until completed (null: at once).
  Completer<void>? loadGate;

  @override
  Future<StoredDateRange?> loadDateRange() async {
    await loadGate?.future;
    return server;
  }

  @override
  Future<void> saveDateRange(
    StoredDateRange range, {
    bool keepalive = false,
  }) async {
    saves.add(range);
    server = range;
  }
}

Future<void> _open(WidgetTester tester, _Prefs prefs) async {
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
      prefsRepositoryProvider.overrideWithValue(prefs),
    ],
  );
  addTearDown(c.dispose);
  await c.read(authProvider.future);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: TimelinePage(streamId: 'a')),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('open-events')));
  await tester.pumpAndSettle();
}

/// The Events list dropdown's label.
Finder _dropdownShows(String label) => find.descendant(
  of: find.byKey(const ValueKey('date-range-preset')),
  matching: find.textContaining(label, findRichText: true),
);

Future<void> _pick(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(const ValueKey('date-range-preset')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

void main() {
  setUp(page.clearLocal);

  testWidgets('storage wiped: the range comes back from the server', (
    tester,
  ) async {
    final prefs = _Prefs(const StoredDateRange(DateRangePreset.thisWeek));
    await _open(tester, prefs);
    expect(_dropdownShows('This week'), findsOneWidget);
    // Kept in this browser again, and nothing sent back.
    expect(loadDateRange().preset, DateRangePreset.thisWeek);
    expect(prefs.saves, isEmpty);
  });

  testWidgets('a range picked here is saved on the server', (tester) async {
    final prefs = _Prefs(null);
    await _open(tester, prefs);
    expect(_dropdownShows('All time'), findsOneWidget);
    await _pick(tester, 'Last month');
    expect(_dropdownShows('Last month'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(prefs.saves, [const StoredDateRange(DateRangePreset.lastMonth)]);
    expect(prefs.server, const StoredDateRange(DateRangePreset.lastMonth));
  });

  testWidgets('a range picked before the server answers is kept', (
    tester,
  ) async {
    final prefs = _Prefs(const StoredDateRange(DateRangePreset.thisWeek))
      ..loadGate = Completer<void>();
    await _open(tester, prefs);
    await _pick(tester, 'Last month');
    prefs.loadGate!.complete();
    await tester.pumpAndSettle();
    expect(_dropdownShows('Last month'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(prefs.server, const StoredDateRange(DateRangePreset.lastMonth));
  });
}
