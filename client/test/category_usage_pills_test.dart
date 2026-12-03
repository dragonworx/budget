// Category usage pills in the event editor: most used first, flattened
// leaves, tap selects the category (and the dropdown) without saving,
// hidden when the type is Sync, omitted reserved Sync category.
import 'package:budget_client/data/category_tree.dart';
import 'package:budget_client/features/categories/category_usage_pills.dart';
import 'package:budget_client/data/models.dart';
import 'package:budget_client/features/events/event_editor.dart';
import 'package:budget_client/state/providers.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_categories.dart';
import 'support/fake_loans.dart';
import 'support/fake_streams.dart';

Category _cat(String name, {String? parent, String color = '#3D6FD8'}) =>
    Category(
      id: fakeCategoryId(name),
      streamId: 'acc',
      name: name,
      color: color,
      parentId: parent == null ? null : fakeCategoryId(parent),
      depth: parent == null ? 0 : 1,
    );

late FakeCategoryRepository cats;
late FakeLoanStreamRepository streams;
late FakeLoanEventRepository events;

Future<void> pumpPills(
  WidgetTester tester, {
  BudgetEvent? existing,
  double width = 1200,
  bool readOnly = false,
  Map<String, CategoryUse>? usage,
  List<Category>? extra,
}) async {
  tester.view.physicalSize = Size(width, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final acc = testStream('acc', 'Everyday');
  streams = FakeLoanStreamRepository(
    streams: [acc],
    summary: loanSummaryJson(),
  );
  events = FakeLoanEventRepository({
    'acc': existing == null ? [] : [existing],
  });
  cats = FakeCategoryRepository(events);
  cats.extra['acc'] =
      extra ??
      [
        _cat('Rent', color: '#5B7A2A'),
        _cat('Fuel', color: '#B36A12'),
        _cat('Zoo', color: '#9250C8'),
        _cat('Home'),
        _cat('Bills', parent: 'Home', color: '#2B8AA8'),
        _cat('Sync', color: '#5AA9A3'),
      ];
  if (usage != null) cats.usage['acc'] = usage;
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        streamRepositoryProvider.overrideWithValue(streams),
        eventRepositoryProvider.overrideWithValue(events),
        categoryRepositoryProvider.overrideWith((ref) => cats),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: EventEditor(
            streamId: 'acc',
            existing: existing,
            readOnly: readOnly,
            initialDate: DateTime(2026, 12, 3),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  test('categoriesByUsage puts most used first, unused A–Z, drops Sync', () {
    final all = [
      _cat('Zoo'),
      _cat('Rent'),
      _cat('Fuel'),
      _cat('Home'),
      _cat('Bills', parent: 'Home'),
      _cat('Sync'),
    ];
    final ordered = categoriesByUsage(
      all,
      usage: {
        fakeCategoryId('Fuel'): CategoryUse(
          count: 3,
          lastUsedAt: DateTime.utc(2026, 1, 1),
        ),
        fakeCategoryId('Rent'): CategoryUse(
          count: 1,
          lastUsedAt: DateTime.utc(2026, 6, 1),
        ),
      },
    );
    expect(ordered.map((c) => c.name), ['Fuel', 'Rent', 'Bills', 'Zoo']);
  });

  testWidgets('pills sit between the type row and the category dropdown', (
    tester,
  ) async {
    await pumpPills(
      tester,
      usage: {
        fakeCategoryId('Rent'): const CategoryUse(count: 2),
        fakeCategoryId('Fuel'): const CategoryUse(count: 1),
      },
    );
    expect(find.byKey(const ValueKey('editor-category-pills')), findsOneWidget);
    final type = tester.getRect(find.byKey(const ValueKey('editor-kind')));
    final pills = tester.getRect(
      find.byKey(const ValueKey('editor-category-pills')),
    );
    final dropdown = tester.getRect(
      find.byKey(const ValueKey('editor-category')),
    );
    expect(pills.top, greaterThan(type.bottom - 0.5));
    expect(dropdown.top, greaterThan(pills.bottom - 0.5));
    // Single row.
    expect(pills.height, lessThan(48));
  });

  testWidgets('most used is on the left; subcategories are flattened', (
    tester,
  ) async {
    await pumpPills(
      tester,
      usage: {
        fakeCategoryId('Bills'): const CategoryUse(count: 5),
        fakeCategoryId('Rent'): const CategoryUse(count: 1),
      },
    );
    final row = find.byKey(const ValueKey('editor-category-pills'));
    final ids = tester
        .widgetList<Material>(
          find.descendant(
            of: row,
            matching: find.byWidgetPredicate(
              (w) =>
                  w is Material &&
                  w.key is ValueKey &&
                  (w.key as ValueKey).value.toString().startsWith(
                    'editor-category-pill-',
                  ),
            ),
          ),
        )
        .map((w) => (w.key as ValueKey).value as String)
        .toList();
    expect(ids.first, 'editor-category-pill-${fakeCategoryId('Bills')}');
    expect(ids, contains('editor-category-pill-${fakeCategoryId('Rent')}'));
    expect(ids, contains('editor-category-pill-${fakeCategoryId('Fuel')}'));
    expect(ids, contains('editor-category-pill-${fakeCategoryId('Zoo')}'));
    // Folder itself is not a pill; its leaf is.
    expect(
      ids,
      isNot(contains('editor-category-pill-${fakeCategoryId('Home')}')),
    );
    expect(
      ids,
      isNot(contains('editor-category-pill-${fakeCategoryId('Sync')}')),
    );
  });

  testWidgets('tapping a pill selects it in the dropdown and does not save', (
    tester,
  ) async {
    await pumpPills(
      tester,
      usage: {fakeCategoryId('Rent'): const CategoryUse(count: 2)},
    );
    expect(events.created, isEmpty);
    final before = events.created.length + events.updated.length;
    await tester.tap(
      find.byKey(ValueKey('editor-category-pill-${fakeCategoryId('Fuel')}')),
    );
    await tester.pumpAndSettle();
    expect(events.created.length + events.updated.length, before);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('editor-category-field')),
        matching: find.text('Fuel'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('pills hide when the type is Sync, including when editing', (
    tester,
  ) async {
    await pumpPills(tester);
    expect(find.byKey(const ValueKey('editor-category-pills')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('editor-kind-sync')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('editor-category-pills')), findsNothing);
    expect(find.byKey(const ValueKey('editor-category')), findsNothing);

    final sync = BudgetEvent(
      id: 'sync-1',
      streamId: 'acc',
      name: 'Sync',
      direction: EventDirection.credit,
      amount: Decimal.parse('100'),
      startDate: DateTime(2026, 1, 5),
      recurrenceMode: RecurrenceMode.once,
      endMode: EndMode.never,
      kind: 'sync',
    );
    await pumpPills(tester, existing: sync);
    expect(find.byKey(const ValueKey('editor-category-pills')), findsNothing);
  });

  testWidgets('pills stay on one row at 320px and when editing', (
    tester,
  ) async {
    final existing = BudgetEvent(
      id: 'e1',
      streamId: 'acc',
      name: 'Rent',
      categoryId: fakeCategoryId('Rent'),
      direction: EventDirection.debit,
      amount: Decimal.parse('10'),
      startDate: DateTime(2026, 1, 1),
      recurrenceMode: RecurrenceMode.once,
      endMode: EndMode.never,
    );
    await pumpPills(
      tester,
      existing: existing,
      width: 320,
      usage: {
        fakeCategoryId('Rent'): const CategoryUse(count: 4),
        fakeCategoryId('Fuel'): const CategoryUse(count: 2),
      },
    );
    final pills = tester.getRect(
      find.byKey(const ValueKey('editor-category-pills')),
    );
    expect(pills.height, lessThan(48));
    expect(pills.left, greaterThanOrEqualTo(-0.5));
    expect(pills.right, lessThanOrEqualTo(320.5));
    // Selected pill is present.
    expect(
      find.byKey(ValueKey('editor-category-pill-${fakeCategoryId('Rent')}')),
      findsOneWidget,
    );
  });

  test('categoryPillFill darkens light colours so white text has contrast', () {
    final dark = categoryPillFill(const Color(0xFF5B7A2A));
    expect(dark, const Color(0xFF5B7A2A));
    final yellow = categoryPillFill(const Color(0xFFFFFF00));
    expect(yellow, isNot(const Color(0xFFFFFF00)));
    expect(
      (1.05) / (yellow.computeLuminance() + 0.05),
      greaterThanOrEqualTo(4.5),
    );
    final white = categoryPillFill(Colors.white);
    expect(
      (1.05) / (white.computeLuminance() + 0.05),
      greaterThanOrEqualTo(4.5),
    );
  });

  testWidgets(
    'pill labels are white on solid fills, selected has a white ring',
    (tester) async {
      await pumpPills(
        tester,
        usage: {fakeCategoryId('Rent'): const CategoryUse(count: 2)},
      );
      await tester.tap(
        find.byKey(ValueKey('editor-category-pill-${fakeCategoryId('Fuel')}')),
      );
      await tester.pumpAndSettle();

      final row = find.byKey(const ValueKey('editor-category-pills'));
      final labels = tester.widgetList<Text>(
        find.descendant(of: row, matching: find.byType(Text)),
      );
      expect(labels, isNotEmpty);
      for (final t in labels) {
        expect(t.style?.color, Colors.white);
      }

      final boxes = tester.widgetList<AnimatedContainer>(
        find.descendant(of: row, matching: find.byType(AnimatedContainer)),
      );
      expect(boxes.length, labels.length);
      var sawSelected = false;
      var sawUnselected = false;
      for (final box in boxes) {
        final d = box.decoration! as BoxDecoration;
        expect(d.color, isNotNull);
        expect(d.color!.a, greaterThan(0.99));
        final border = d.border! as Border;
        if (border.top.width >= 2) {
          sawSelected = true;
          expect(border.top.color, Colors.white);
        } else {
          sawUnselected = true;
          expect(border.top.width, 1);
        }
      }
      expect(sawSelected, isTrue);
      expect(sawUnselected, isTrue);
    },
  );

  testWidgets('pill labels are vertically centred in each pill', (
    tester,
  ) async {
    await pumpPills(
      tester,
      usage: {fakeCategoryId('Rent'): const CategoryUse(count: 2)},
    );
    for (final name in ['Rent', 'Fuel', 'Zoo', 'Bills']) {
      final pill = find.byKey(
        ValueKey('editor-category-pill-${fakeCategoryId(name)}'),
      );
      expect(pill, findsOneWidget, reason: name);
      final pillRect = tester.getRect(pill);
      expect(pillRect.height, categoryPillHeight);
      final label = find.descendant(of: pill, matching: find.byType(Text));
      expect(label, findsOneWidget, reason: name);
      final labelRect = tester.getRect(label);
      expect(
        (labelRect.center.dy - pillRect.center.dy).abs(),
        lessThanOrEqualTo(1.0),
        reason:
            '$name label cy=${labelRect.center.dy} pill cy=${pillRect.center.dy} '
            'label=$labelRect pill=$pillRect',
      );
      final text = tester.widget<Text>(label);
      expect(text.textHeightBehavior?.applyHeightToFirstAscent, isFalse);
      expect(text.textHeightBehavior?.applyHeightToLastDescent, isFalse);
      expect(text.style?.leadingDistribution, TextLeadingDistribution.even);
      expect(text.strutStyle?.forceStrutHeight, isTrue);
    }
  });
}
