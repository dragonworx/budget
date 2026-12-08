// Own transaction writes must refresh today's balance (Home) and every
// kept-alive balance window (timeline), not only the window on screen.
// The live echo of our own write is dropped (same X-Client-Id), so the
// notifier itself has to invalidate the balance family.
import 'package:budget_client/data/api_client.dart';
import 'package:budget_client/data/models.dart';
import 'package:budget_client/data/repositories.dart';
import 'package:budget_client/state/providers.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Streams extends StreamRepository {
  _Streams() : super(ApiClient());

  /// Balance returned by /balance. Starts at the seed; a saved debit lowers it.
  Decimal closing = Decimal.fromInt(6400);
  int balanceCalls = 0;

  @override
  Future<BalanceSeries> balance(
    String streamId, {
    required DateTime from,
    required DateTime to,
  }) async {
    balanceCalls++;
    return BalanceSeries(
      points: [BalancePoint(date: from, closingBalance: closing)],
    );
  }
}

class _Events extends EventRepository {
  _Events() : super(ApiClient());
  final items = <BudgetEvent>[];

  @override
  Future<List<BudgetEvent>> listForStream(String streamId) async =>
      List.of(items);

  @override
  Future<BudgetEvent> create(
    String streamId,
    BudgetEvent draft, {
    ({String name, String? color})? newCategory,
  }) async {
    final saved = draft.copyWith(id: 'e${items.length + 1}');
    items.add(saved);
    return saved;
  }

  @override
  Future<void> delete(String id) async {
    items.removeWhere((e) => e.id == id);
  }
}

BudgetEvent _debit(String name, int amount) => BudgetEvent(
  id: '',
  streamId: 's1',
  name: name,
  direction: EventDirection.debit,
  amount: Decimal.fromInt(amount),
  startDate: DateTime(2026, 12, 8),
  recurrenceMode: RecurrenceMode.once,
  endMode: EndMode.never,
);

void main() {
  test(
    'a new debit refreshes today\'s balance and other cached windows',
    () async {
      final streams = _Streams();
      final events = _Events();
      final c = ProviderContainer(
        overrides: [
          streamRepositoryProvider.overrideWithValue(streams),
          eventRepositoryProvider.overrideWithValue(events),
        ],
      );
      addTearDown(c.dispose);

      final today = DateTime(2026, 12, 8);
      final todayQuery = BalanceQuery(streamId: 's1', from: today, to: today);
      final wideQuery = BalanceQuery(
        streamId: 's1',
        from: DateTime(2026, 11, 1),
        to: DateTime(2027, 3, 1),
      );

      // Home's today's balance, and a wider timeline window, both cached.
      expect(
        await c.read(todayBalanceProvider('s1').future),
        Decimal.fromInt(6400),
      );
      expect(
        (await c.read(balanceProvider(wideQuery).future))
            .points
            .single
            .closingBalance,
        Decimal.fromInt(6400),
      );
      final callsBefore = streams.balanceCalls;

      streams.closing = Decimal.fromInt(6300);
      await c.read(eventsProvider('s1').notifier).create(_debit('Coffee', 100));

      expect(
        await c.read(todayBalanceProvider('s1').future),
        Decimal.fromInt(6300),
        reason: 'Home today balance must reflect the new debit',
      );
      expect(
        (await c.read(balanceProvider(todayQuery).future))
            .points
            .single
            .closingBalance,
        Decimal.fromInt(6300),
      );
      expect(
        (await c.read(balanceProvider(wideQuery).future))
            .points
            .single
            .closingBalance,
        Decimal.fromInt(6300),
        reason: 'timeline window kept alive must refetch too',
      );
      expect(streams.balanceCalls, greaterThan(callsBefore));

      streams.closing = Decimal.fromInt(6400);
      await c.read(eventsProvider('s1').notifier).delete('e1');
      expect(
        await c.read(todayBalanceProvider('s1').future),
        Decimal.fromInt(6400),
        reason: 'deleting the debit restores today\'s balance',
      );
    },
  );
}
