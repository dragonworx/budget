import 'package:budget_client/data/category_tree.dart';
import 'package:budget_client/data/models.dart';
import 'package:budget_client/theme/app_theme.dart';
import 'package:budget_client/widgets/category_dropdown.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Category _c(String id, String name, {String? parentId, int sortOrder = 0}) =>
    Category(
      id: id,
      streamId: 's',
      name: name,
      color: '#3D6FD8',
      parentId: parentId,
      depth: parentId == null ? 0 : 1,
      sortOrder: sortOrder,
    );

BudgetEvent _ev(
  String id,
  String? categoryId, {
  DateTime? createdAt,
  DateTime? updatedAt,
  DateTime? startDate,
}) => BudgetEvent(
  id: id,
  streamId: 's',
  name: categoryId ?? 'none',
  categoryId: categoryId,
  direction: EventDirection.debit,
  amount: Decimal.fromInt(10),
  startDate: startDate ?? DateTime(2030, 1, 1),
  recurrenceMode: RecurrenceMode.once,
  endMode: EndMode.never,
  createdAt: createdAt,
  updatedAt: updatedAt,
);

final _t0 = DateTime.utc(2026, 1, 1, 10);
final _t1 = DateTime.utc(2026, 1, 2, 10);
final _t2 = DateTime.utc(2026, 1, 3, 10);

/// Housing / Rent, Power; then Groceries; then Insurance (manual order).
final _cats = [
  _c('house', 'Housing', sortOrder: 0),
  _c('rent', 'Rent', parentId: 'house', sortOrder: 0),
  _c('power', 'Power', parentId: 'house', sortOrder: 1),
  _c('groc', 'Groceries', sortOrder: 1),
  _c('ins', 'Insurance', sortOrder: 2),
];

void main() {
  test('parseTimestamp keeps the time; parseDate would drop it', () {
    const raw = '2026-01-02T15:30:00.000Z';
    final ts = parseTimestamp(raw)!;
    expect(ts, DateTime.utc(2026, 1, 2, 15, 30));
    expect(parseDate(raw), DateTime(2026, 1, 2));
    expect(parseTimestamp(null), isNull);
  });

  test('fromJson reads createdAt and updatedAt', () {
    final e = BudgetEvent.fromJson({
      'id': 'e1',
      'streamId': 's',
      'name': 'Rent',
      'direction': 'debit',
      'amount': '10',
      'startDate': '2030-01-01',
      'recurrenceMode': 'once',
      'endMode': 'never',
      'categoryId': 'rent',
      'createdAt': '2026-01-01T10:00:00.000Z',
      'updatedAt': '2026-01-03T12:00:00.000Z',
    });
    expect(e.createdAt, DateTime.utc(2026, 1, 1, 10));
    expect(e.updatedAt, DateTime.utc(2026, 1, 3, 12));
    expect(e.lastUsedAt, DateTime.utc(2026, 1, 3, 12));
    expect(e.toCreateJson().containsKey('createdAt'), isFalse);
    expect(e.toCreateJson().containsKey('updatedAt'), isFalse);
  });

  test('lastUsedAt prefers updatedAt and ignores startDate', () {
    final events = [
      _ev(
        'old',
        'rent',
        createdAt: _t0,
        updatedAt: _t0,
        startDate: DateTime(2035, 6, 1),
      ),
      _ev(
        'edit',
        'power',
        createdAt: _t0,
        updatedAt: _t2,
        startDate: DateTime(2020, 1, 1),
      ),
      _ev('uncat', null, createdAt: _t2, updatedAt: _t2),
    ];
    final used = lastUsedAtByCategory(events);
    expect(used.keys, unorderedEquals(['rent', 'power']));
    expect(used['rent'], _t0);
    expect(used['power'], _t2);
  });

  test('unused categories keep manual order after used ones', () {
    final used = lastUsedAtByCategory([
      _ev('e', 'ins', createdAt: _t1, updatedAt: _t1),
    ]);
    expect(
      pickerRootCategories(_cats, lastUsed: used).map((c) => c.id).toList(),
      ['ins', 'house', 'groc'],
    );
  });

  test('folders sort by most recently used child; children by recency', () {
    final used = lastUsedAtByCategory([
      _ev('r', 'rent', createdAt: _t0, updatedAt: _t0),
      _ev('p', 'power', createdAt: _t2, updatedAt: _t2),
      _ev('g', 'groc', createdAt: _t1, updatedAt: _t1),
    ]);
    expect(
      pickerRootCategories(_cats, lastUsed: used).map((c) => c.id).toList(),
      ['house', 'groc', 'ins'],
    );
    expect(
      pickerChildCategories(
        _cats,
        'house',
        lastUsed: used,
      ).map((c) => c.id).toList(),
      ['power', 'rent'],
    );

    // Groceries used more recently than any Housing child.
    final later = lastUsedAtByCategory([
      _ev('r', 'rent', createdAt: _t0, updatedAt: _t0),
      _ev('p', 'power', createdAt: _t1, updatedAt: _t1),
      _ev('g', 'groc', createdAt: _t2, updatedAt: _t2),
    ]);
    expect(
      pickerRootCategories(_cats, lastUsed: later).map((c) => c.id).toList(),
      ['groc', 'house', 'ins'],
    );
  });

  test('without lastUsed, picker order matches the manual tree', () {
    expect(
      pickerRootCategories(_cats).map((c) => c.id),
      rootCategories(_cats).map((c) => c.id),
    );
    expect(
      pickerChildCategories(_cats, 'house').map((c) => c.id),
      childCategories(_cats, 'house').map((c) => c.id),
    );
  });

  testWidgets(
    'editor picker tree lists recently used first; favourites stay put',
    (tester) async {
      final used = lastUsedAtByCategory([
        _ev('r', 'rent', createdAt: _t0, updatedAt: _t0),
        _ev('p', 'power', createdAt: _t2, updatedAt: _t2),
        _ev('i', 'ins', createdAt: _t1, updatedAt: _t1),
      ]);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 360,
              child: CategoryDropdown(
                categories: _cats,
                selectedId: 'ins',
                onSelected: (_) {},
                triggerKey: const ValueKey('field'),
                itemKeyPrefix: 'row-',
                lastUsedAt: used,
                favoriteIds: const ['groc'],
                onToggleFavorite: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('field')));
      await tester.pumpAndSettle();

      // Favourites still list Groceries (star order), not recency.
      expect(
        find.byKey(const ValueKey('row-favorites-header')),
        findsOneWidget,
      );
      final fav = tester.getTopLeft(
        find.byKey(const ValueKey('row-groc')).first,
      );

      double y(String id) =>
          tester.getTopLeft(find.byKey(ValueKey('row-$id')).last).dy;

      await tester.tap(find.byKey(const ValueKey('row-expand-house')));
      await tester.pumpAndSettle();

      // Categories tree: Housing (by Power @ t2), Insurance (@ t1), Groceries
      // (unused). Children: Power then Rent.
      expect(y('house'), lessThan(y('ins')));
      expect(y('ins'), lessThan(y('groc')));
      expect(y('power'), lessThan(y('rent')));
      expect(y('rent'), lessThan(y('ins')));
      // Favourite Groceries sits above the Categories tree.
      expect(fav.dy, lessThan(y('house')));
    },
  );
}
