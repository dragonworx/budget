// Categories (per stream): the model helpers, the manager table
// (drag handle, leaf colour / folder icon, single-line name, ⋮ menu with
// Delete N events / Delete category; dashed new-category row; opened from
// the View menu), the editor's read-only picker, the eye menu's Categories
// section, the Events list's category filter, and a plan's own (unique)
// category name.
import 'dart:math' as math;

import 'package:budget_client/data/api_client.dart';
import 'package:budget_client/data/models.dart';
import 'package:budget_client/data/repositories.dart';
import 'package:budget_client/features/categories/categories_manager.dart';
import 'package:budget_client/widgets/category_dropdown.dart';
import 'package:budget_client/features/events/event_type_buttons.dart';
import 'package:budget_client/features/events/event_types.dart';
import 'package:budget_client/features/events/solve_sheet.dart';
import 'package:budget_client/features/timeline/stack_lanes.dart';
import 'package:budget_client/features/timeline/timeline_page.dart';
import 'package:budget_client/state/providers.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:budget_client/boot/page_stub.dart';
import 'package:budget_client/widgets/app_menu_anchor.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/category_dropdown.dart';
import 'support/fake_categories.dart';

final _now = DateTime.now();
final _day = DateTime(_now.year, _now.month, _now.day);

BudgetEvent _ev(String id, String name, {String? color, int amount = 50}) =>
    BudgetEvent(
      id: id,
      streamId: 'acc',
      name: name,
      categoryId: fakeCategoryId(name),
      direction: EventDirection.debit,
      amount: Decimal.fromInt(amount),
      startDate: _day.subtract(const Duration(days: 14)),
      recurrenceMode: RecurrenceMode.every,
      interval: 1,
      unit: RecurrenceUnit.weeks,
      endMode: EndMode.never,
      enabled: true,
      color: color,
    );

class _Store {
  final txs = <String, BudgetEvent>{
    'wages': _ev('wages', 'Wages', color: '#5B7A2A', amount: 900),
    'rent': _ev('rent', 'Rent', color: '#3D6FD8'),
    'g1': _ev('g1', 'Groceries', color: '#B36A12', amount: 80),
    'g2': _ev('g2', 'Groceries', color: '#B36A12', amount: 20),
  };
  Role role = Role.owner;
  final calls = <String>[];
  Map<String, BudgetEvent>? before;
}

class _StreamRepo extends StreamRepository {
  _StreamRepo(this.s) : super(ApiClient());
  final _Store s;

  @override
  Future<BudgetStream> get(String id) async => BudgetStream(
    id: 'acc',
    ownerId: 'u',
    name: 'Everyday',
    seedBalance: Decimal.fromInt(1000),
    seedDate: _day.subtract(const Duration(days: 30)),
    lossThreshold: Decimal.zero,
    currencyScale: 100,
    role: s.role,
    eventOrder: s.txs.keys.toList(),
  );

  @override
  Future<BalanceSeries> balance(
    String streamId, {
    required DateTime from,
    required DateTime to,
  }) async => BalanceSeries(
    points: [
      for (var d = from; !d.isAfter(to); d = d.add(const Duration(days: 1)))
        BalancePoint(date: d, closingBalance: Decimal.fromInt(1000)),
    ],
    occurrences: const [],
  );
}

class _EventRepo extends EventRepository {
  _EventRepo(this.s) : super(ApiClient());
  final _Store s;

  @override
  Future<List<BudgetEvent>> listForStream(String streamId) async =>
      s.txs.values.toList();

  @override
  Future<BudgetEvent> create(
    String streamId,
    BudgetEvent draft, {
    ({String name, String? color})? newCategory,
  }) async {
    s.calls.add(
      'create ${draft.name} ${draft.categoryId} '
      '${newCategory == null ? '' : 'new:${newCategory.name}'}',
    );
    final id = 'n${s.txs.length}';
    final name = newCategory?.name ?? draft.name;
    return s.txs[id] = draft.copyWith(
      id: id,
      name: name,
      categoryId: newCategory == null
          ? draft.categoryId
          : fakeCategoryId(newCategory.name),
    );
  }

  @override
  Future<void> undoEndAllOn(String streamId, String batchId) async {
    s.calls.add('undo $batchId');
    s.txs
      ..clear()
      ..addAll(s.before!);
  }
}

class _Cats extends FakeCategoryRepository {
  _Cats(this.s, EventRepository events) : super(events);
  final _Store s;

  @override
  Future<({String? batchId, List<String> deleted})> deleteEvents(
    String streamId,
    String id,
  ) async {
    s.before = {...s.txs};
    final c = (await list(streamId)).where((c) => c.id == id).firstOrNull;
    final gone = [
      for (final e in s.txs.values)
        if (e.categoryId == id) e.id,
    ];
    gone.forEach(s.txs.remove);
    // Keep the (now empty) category listed.
    calls.add('deleteEvents $id');
    if (c != null) {
      (extra[streamId] ??= []).add(
        Category(id: c.id, streamId: c.streamId, name: c.name, color: c.color),
      );
    }
    return (batchId: 'batch-$id', deleted: gone);
  }

  @override
  Future<void> delete(String streamId, String id) async {
    final ids = subtreeIds(await list(streamId), id);
    s.txs.removeWhere(
      (_, e) => e.categoryId != null && ids.contains(e.categoryId),
    );
    await super.delete(streamId, id);
  }
}

Future<(_Store, _Cats)> _pump(
  WidgetTester tester, {
  Size size = const Size(1440, 900),
  Role role = Role.owner,
  List<Category> extra = const [],
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = 0.75;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final store = _Store()..role = role;
  final events = _EventRepo(store);
  final cats = _Cats(store, events);
  if (extra.isNotEmpty) cats.extra['acc'] = [...extra];
  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        streamRepositoryProvider.overrideWithValue(_StreamRepo(store)),
        eventRepositoryProvider.overrideWithValue(events),
        categoryRepositoryProvider.overrideWithValue(cats),
      ],
      child: const MaterialApp(home: TimelinePage(streamId: 'acc')),
    ),
  );
  await tester.pumpAndSettle();
  return (store, cats);
}

Future<void> _openManager(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('fit-menu')));
  await tester.pumpAndSettle();
  final manage = find.byKey(const ValueKey('view-manage-categories'));
  await tester.ensureVisible(manage);
  await tester.pumpAndSettle();
  await tester.tap(manage);
  await tester.pumpAndSettle();
  expect(find.byKey(const ValueKey('categories-manager')), findsOneWidget);
}

Future<void> _openRowMenu(WidgetTester tester, String id) async {
  final more = find.byKey(ValueKey('category-more-$id'));
  await tester.ensureVisible(more);
  await tester.pumpAndSettle();
  await tester.tap(more);
  await tester.pumpAndSettle();
}

Future<void> _closeRowMenu(WidgetTester tester) async {
  final sheet = find.byKey(const ValueKey('categories-manager'));
  if (sheet.evaluate().isEmpty) return;
  final s = tester.getRect(sheet);
  Rect? menu;
  for (final el in find.byType(MenuItemButton).evaluate()) {
    final r = tester.getRect(find.byWidget(el.widget));
    menu = menu == null ? r : menu.expandToInclude(r);
  }
  if (menu == null) return;
  final pad = menu.inflate(8);
  final candidates = <Offset>[
    Offset(s.left + 16, s.top + 18),
    Offset(s.center.dx, s.top + 18),
    Offset(s.left + 16, s.bottom - 16),
  ];
  final p = candidates.firstWhere(
    (o) => s.contains(o) && !pad.contains(o),
    orElse: () => Offset(s.left + 8, s.top + 8),
  );
  await tester.tapAt(p);
  await tester.pumpAndSettle();
}

Finder _field(String key) => find.descendant(
  of: find.byKey(ValueKey(key)),
  matching: find.byType(TextField),
  matchRoot: true,
);

final _wages = fakeCategoryId('Wages');
final _rent = fakeCategoryId('Rent');
final _groc = fakeCategoryId('Groceries');

void main() {
  setUp(clearLocal);
  test('names: trimmed, single-spaced, unique ignoring case, ≤60; a free '
      'default; new colours prefer unused palette ones', () {
    expect(normalizeCategoryName('  Big   shop '), 'Big Shop');
    final list = [
      const Category(id: 'a', streamId: 's', name: 'Rent', color: '#3D6FD8'),
      const Category(id: 'b', streamId: 's', name: 'Goal', color: '#9250C8'),
    ];
    expect(categoryNameProblem('rent ', list), isNotNull);
    expect(categoryNameProblem('RENT', list, except: 'a'), isNull);
    expect(categoryNameProblem('   ', list), isNotNull);
    expect(categoryNameProblem('x' * 61, list), isNotNull);
    expect(categoryNameProblem('Wages', list), isNull);
    expect(freeCategoryName('Goal', list), 'Goal 2');
    expect(freeCategoryName('Trip', list), 'Trip');
    for (var seed = 0; seed < 100; seed++) {
      final c = pickCategoryColor(list, math.Random(seed));
      expect(laneColors.map(colorToHex), contains(c));
      expect(['#3D6FD8', '#9250C8'], isNot(contains(c)));
    }
    final j = Category.fromJson({
      'id': 'c',
      'streamId': 's',
      'name': 'Wages',
      'color': '#5b7a2a',
      'hidden': true,
      'eventCount': 3,
    });
    expect((j.name, j.hidden, j.eventCount), ('Wages', true, 3));
  });

  for (final (label, size) in const [
    ('desktop', Size(1440, 900)),
    ('phone', Size(390, 844)),
    ('phone 320', Size(320, 640)),
  ]) {
    testWidgets('$label: the manager is a table (handle, colour, name, '
        'more) with a dashed new-category row last; no overflow', (
      tester,
    ) async {
      await _pump(tester, size: size);
      await _openManager(tester);
      expect(find.byKey(const ValueKey('categories-table')), findsOneWidget);
      expect(find.text('NAME'), findsOneWidget);
      expect(find.text('EVENTS'), findsNothing);
      final dialog = tester.getRect(
        find.byKey(const ValueKey('categories-manager')),
      );
      for (final id in [_wages, _rent, _groc]) {
        final row = find.byKey(ValueKey('category-row-$id'));
        expect(row, findsOneWidget);
        expect(find.byKey(ValueKey('category-count-$id')), findsNothing);
        expect(find.byKey(ValueKey('category-drag-$id')), findsOneWidget);
        expect(find.byKey(ValueKey('category-color-$id')), findsOneWidget);
        expect(find.byKey(ValueKey('category-more-$id')), findsOneWidget);
        expect(find.byKey(ValueKey('category-delete-$id')), findsNothing);
        expect(
          find.byKey(ValueKey('category-delete-events-$id')),
          findsNothing,
        );
        for (final k in [
          'category-drag-$id',
          'category-color-$id',
          'category-name-$id',
          'category-more-$id',
        ]) {
          final r = tester.getRect(find.byKey(ValueKey(k)));
          expect(r.right, lessThanOrEqualTo(dialog.right + 0.5), reason: k);
        }
        expect(
          tester.getRect(find.byKey(ValueKey('category-color-$id'))).left,
          greaterThan(
            tester.getRect(find.byKey(ValueKey('category-drag-$id'))).right -
                0.5,
          ),
        );
        expect(
          tester.getRect(find.byKey(ValueKey('category-more-$id'))).left,
          greaterThan(
            tester.getRect(find.byKey(ValueKey('category-name-$id'))).right -
                0.5,
          ),
        );
        expect(
          tester.getSize(find.byKey(ValueKey('category-more-$id'))).width,
          greaterThanOrEqualTo(36),
        );
      }
      await _openRowMenu(tester, _groc);
      expect(find.text('Delete 2 transactions'), findsOneWidget);
      expect(find.text('Delete 1 transaction'), findsNothing);
      expect(find.text('Delete category'), findsOneWidget);
      expect(find.byKey(const ValueKey('category-new-row')), findsOneWidget);
      expect(
        tester.getRect(find.byKey(const ValueKey('category-new-row'))).top,
        greaterThan(
          tester.getRect(find.byKey(ValueKey('category-row-$_groc'))).bottom,
        ),
      );
      expect(find.byType(Scrollable).evaluate().length, greaterThan(0));
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is AppMenuAnchor &&
              w.key is ValueKey &&
              (w.key! as ValueKey).value.toString().startsWith(
                'category-menu-',
              ),
        ),
        findsNWidgets(3),
        reason: 'each row has a ⋮ menu',
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('the View menu has "Manage categories…"; the '
      'Events list has no categories button; the header has no avatar menu', (
    tester,
  ) async {
    await _pump(tester, size: const Size(390, 844));
    expect(find.byKey(const ValueKey('user-menu')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('open-events')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('panel-categories')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('panel-close')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('fit-menu')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('view-manage-categories')),
      findsOneWidget,
    );
    expect(find.text('Manage categories…'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('view-manage-categories')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('categories-manager')), findsOneWidget);
    expect(find.textContaining('belong to this stream'), findsWidgets);
  });

  testWidgets('a name is renamed in place: tap, type, Enter / check / blur '
      'commit, Escape cancels, a duplicate is rejected inline', (tester) async {
    final (_, cats) = await _pump(tester);
    await _openManager(tester);
    Future<void> edit() async {
      await tester.tap(find.byKey(ValueKey('category-name-$_rent')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('category-name-field-$_rent')),
        findsOneWidget,
      );
    }

    // Escape cancels.
    await edit();
    await tester.enterText(_field('category-name-field-$_rent'), 'Nope');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('category-name-field-$_rent')), findsNothing);
    expect(cats.calls.where((c) => c.startsWith('update')), isEmpty);
    expect(find.byKey(const ValueKey('categories-manager')), findsOneWidget);

    // A duplicate (any case) shows an error and saves nothing.
    await edit();
    await tester.enterText(_field('category-name-field-$_rent'), ' wages ');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.textContaining('already exists'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('category-name-save-$_rent')));
    await tester.pumpAndSettle();
    expect(cats.calls.where((c) => c.startsWith('update')), isEmpty);
    expect(find.byKey(ValueKey('category-name-field-$_rent')), findsOneWidget);

    // Enter commits.
    await tester.enterText(_field('category-name-field-$_rent'), 'Housing');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(cats.calls, contains(startsWith('update $_rent Housing')));
    expect(find.byKey(ValueKey('category-name-field-$_rent')), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(ValueKey('category-name-$_rent')),
        matching: find.text('Housing'),
      ),
      findsOneWidget,
    );

    // The check button commits.
    await tester.tap(find.byKey(ValueKey('category-name-$_groc')));
    await tester.pumpAndSettle();
    await tester.enterText(_field('category-name-field-$_groc'), 'Food');
    await tester.tap(find.byKey(ValueKey('category-name-save-$_groc')));
    await tester.pumpAndSettle();
    expect(cats.calls, contains(startsWith('update $_groc Food')));

    // Blur (tapping elsewhere) commits.
    await tester.tap(find.byKey(ValueKey('category-name-$_wages')));
    await tester.pumpAndSettle();
    await tester.enterText(_field('category-name-field-$_wages'), 'Salary');
    await tester.tap(find.byKey(const ValueKey('categories-description')));
    await tester.pumpAndSettle();
    expect(cats.calls, contains(startsWith('update $_wages Salary')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the leaf colour swatch recolours from the palette', (
    tester,
  ) async {
    final (_, cats) = await _pump(tester);
    await _openManager(tester);
    expect(find.byKey(ValueKey('category-color-$_rent')), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('category-color-$_rent')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('category-swatch-5')));
    await tester.pumpAndSettle();
    expect(
      cats.calls,
      contains('update $_rent  ${colorToHex(laneColors[5])} '),
    );
  });

  testWidgets('category colour dots are a plain fill with no ring', (
    tester,
  ) async {
    await _pump(tester);
    await _openManager(tester);

    BoxDecoration? circleOf(Finder root) {
      for (final w in tester.widgetList<Container>(
        find.descendant(of: root, matching: find.byType(Container)),
      )) {
        final d = w.decoration;
        if (d is BoxDecoration && d.shape == BoxShape.circle) return d;
      }
      return null;
    }

    void expectPlainFill(Finder root, {required String because}) {
      final d = circleOf(root);
      expect(d, isNotNull, reason: because);
      expect(d!.color, isNotNull, reason: because);
      final b = d.border;
      expect(
        b == null || b.dimensions == EdgeInsets.zero,
        isTrue,
        reason: '$because: $b',
      );
    }

    expectPlainFill(
      find.byKey(ValueKey('category-color-$_rent')),
      because: 'manager row',
    );
    expectPlainFill(
      find.byKey(const ValueKey('category-new-color')),
      because: 'new-category row',
    );

    await tester.tap(find.byKey(ValueKey('category-color-$_rent')));
    await tester.pumpAndSettle();
    var checks = 0;
    for (var i = 0; i < laneColors.length; i++) {
      final swatch = find.byKey(ValueKey('category-swatch-$i'));
      expect(swatch, findsOneWidget);
      expectPlainFill(swatch, because: 'swatch $i');
      if (find
          .descendant(of: swatch, matching: find.byIcon(Icons.check_rounded))
          .evaluate()
          .isNotEmpty) {
        checks++;
      }
    }
    expect(checks, 1, reason: 'selected swatch keeps a check, not a ring');
  });

  testWidgets('the last row creates: add is disabled until the name is '
      'valid and unique; Enter creates; colour defaults random, changeable', (
    tester,
  ) async {
    categoryColorRandom = math.Random(1);
    addTearDown(() => categoryColorRandom = null);
    final (_, cats) = await _pump(tester, size: const Size(390, 844));
    await _openManager(tester);
    IconButton add() => tester.widget<IconButton>(
      find.byKey(const ValueKey('category-new-save')),
    );
    expect(add().onPressed, isNull, reason: 'empty');
    await tester.enterText(_field('category-new-name'), ' rent ');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('category-new-error')), findsOneWidget);
    expect(add().onPressed, isNull, reason: 'taken');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(cats.calls.where((c) => c.startsWith('create')), isEmpty);
    await tester.enterText(_field('category-new-name'), 'Fuel');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('category-new-error')), findsNothing);
    expect(add().onPressed, isNotNull);
    await tester.tap(find.byKey(const ValueKey('category-new-color')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('category-swatch-7')));
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(cats.calls, contains('create Fuel'));
    final fuel = fakeCategoryId('Fuel');
    expect(find.byKey(ValueKey('category-row-$fuel')), findsOneWidget);
    expect(
      (cats.extra['acc'] ?? []).firstWhere((c) => c.id == fuel).color,
      colorToHex(laneColors[7]),
    );
    // Cleared for the next one; the add button tap works too.
    expect(
      tester.widget<TextField>(_field('category-new-name')).controller!.text,
      '',
    );
    await tester.enterText(_field('category-new-name'), 'Gym');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('category-new-save')));
    await tester.pumpAndSettle();
    expect(cats.calls, contains('create Gym'));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Delete N transactions confirms (this stream), keeps the category, '
    'the menu item is hidden at 0, and Undo restores',
    (tester) async {
      final (store, cats) = await _pump(tester);
      await _openManager(tester);
      await _openRowMenu(tester, _groc);
      final btn = find.byKey(ValueKey('category-delete-events-$_groc'));
      expect(find.text('Delete 2 transactions'), findsOneWidget);
      await tester.tap(btn);
      await tester.pumpAndSettle();
      expect(find.text('Delete 2 transactions?'), findsOneWidget);
      expect(find.textContaining('in this stream'), findsOneWidget);
      expect(find.textContaining('The category stays.'), findsOneWidget);
      await tester.tap(find.text('Delete 2 transactions').last);
      await tester.pumpAndSettle();
      expect(cats.calls, contains('deleteEvents $_groc'));
      expect(store.txs.keys, isNot(contains('g1')));
      expect(find.byKey(ValueKey('category-row-$_groc')), findsOneWidget);
      await _openRowMenu(tester, _groc);
      expect(
        find.byKey(ValueKey('category-delete-events-$_groc')),
        findsNothing,
      );
      expect(find.text('Delete 2 transactions'), findsNothing);
      await _closeRowMenu(tester);
      expect(find.byKey(const ValueKey('category-undo')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('category-undo-button')));
      await tester.pumpAndSettle();
      expect(store.calls, contains('undo batch-$_groc'));
      expect(store.txs.keys, containsAll(['g1', 'g2']));
      await _openRowMenu(tester, _groc);
      expect(find.text('Delete 2 transactions'), findsOneWidget);
    },
  );

  testWidgets('Delete category: the confirmation names it and its event '
      'count in all streams; Cancel keeps it, confirming deletes both', (
    tester,
  ) async {
    final (store, cats) = await _pump(tester);
    await _openManager(tester);
    await _openRowMenu(tester, _groc);
    await tester.tap(find.byKey(ValueKey('category-delete-$_groc')));
    await tester.pumpAndSettle();
    expect(find.text('Delete category "Groceries"?'), findsOneWidget);
    expect(
      find.textContaining('all 2 of its transactions in this stream'),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel').last);
    await tester.pumpAndSettle();
    expect(cats.calls.where((c) => c.startsWith('delete')), isEmpty);
    await _openRowMenu(tester, _groc);
    await tester.tap(find.byKey(ValueKey('category-delete-$_groc')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete category and events'));
    await tester.pumpAndSettle();
    expect(cats.calls, contains('delete $_groc'));
    expect(store.txs.keys, isNot(contains('g2')));
    expect(find.byKey(ValueKey('category-row-$_groc')), findsNothing);
  });

  testWidgets('Delete folder: confirmation names the subtree and its '
      'transactions; Cancel keeps them, confirming deletes all', (
    tester,
  ) async {
    const housingId = 'cat-housing';
    const ratesId = 'cat-rates';
    const bodyId = 'cat-body-corp';
    final (store, cats) = await _pump(
      tester,
      extra: [
        const Category(
          id: housingId,
          streamId: 'acc',
          name: 'Housing',
          color: '#3D6FD8',
        ),
        const Category(
          id: ratesId,
          streamId: 'acc',
          name: 'Rates',
          color: '#B36A12',
          parentId: housingId,
          depth: 1,
        ),
        const Category(
          id: bodyId,
          streamId: 'acc',
          name: 'Body corp',
          color: '#5B7A2A',
          parentId: housingId,
          depth: 1,
        ),
      ],
    );
    store.txs['rates1'] = _ev(
      'rates1',
      'Rates',
      amount: 40,
    ).copyWith(categoryId: ratesId);
    store.txs['rates2'] = _ev(
      'rates2',
      'Rates',
      amount: 20,
    ).copyWith(categoryId: ratesId);
    store.txs['body1'] = _ev(
      'body1',
      'Body corp',
      amount: 15,
    ).copyWith(categoryId: bodyId);
    await _openManager(tester);
    await _openRowMenu(tester, housingId);
    await tester.tap(find.byKey(const ValueKey('category-delete-$housingId')));
    await tester.pumpAndSettle();
    expect(
      find.text('Delete Housing and its 2 subcategories?'),
      findsOneWidget,
    );
    expect(
      find.textContaining('all 3 of their transactions in this stream'),
      findsOneWidget,
    );
    expect(find.textContaining("This can't be undone."), findsOneWidget);
    await tester.tap(find.text('Cancel').last);
    await tester.pumpAndSettle();
    expect(cats.calls.where((c) => c.startsWith('delete')), isEmpty);
    expect(
      find.byKey(const ValueKey('category-row-$housingId')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('category-row-$ratesId')), findsOneWidget);
    expect(store.txs.keys, containsAll(['rates1', 'rates2', 'body1']));
    await _openRowMenu(tester, housingId);
    await tester.tap(find.byKey(const ValueKey('category-delete-$housingId')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete categories and events'));
    await tester.pumpAndSettle();
    expect(cats.calls, contains('delete $housingId'));
    expect(store.txs.keys, isNot(contains('rates1')));
    expect(store.txs.keys, isNot(contains('body1')));
    expect(find.byKey(const ValueKey('category-row-$housingId')), findsNothing);
    expect(find.byKey(const ValueKey('category-row-$ratesId')), findsNothing);
    expect(find.byKey(const ValueKey('category-row-$bodyId')), findsNothing);
  });

  testWidgets('viewers: the table is read-only (no actions, no rename, no '
      'new row)', (tester) async {
    await _pump(tester, role: Role.viewer);
    await _openManager(tester);
    expect(find.byKey(ValueKey('category-row-$_rent')), findsOneWidget);
    expect(find.byKey(ValueKey('category-delete-$_rent')), findsNothing);
    expect(find.byKey(ValueKey('category-delete-events-$_rent')), findsNothing);
    expect(find.byKey(ValueKey('category-color-$_rent')), findsNothing);
    expect(find.byKey(const ValueKey('category-new-row')), findsNothing);
    await tester.tap(find.byKey(ValueKey('category-name-$_rent')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('category-name-field-$_rent')), findsNothing);
  });

  testWidgets('editors: may add, rename and delete on this stream', (
    tester,
  ) async {
    await _pump(tester, role: Role.editor);
    await _openManager(tester);
    expect(find.byKey(const ValueKey('category-new-row')), findsOneWidget);
    expect(find.byKey(ValueKey('category-color-$_rent')), findsOneWidget);
    expect(find.textContaining('belong to this stream'), findsOneWidget);
    expect(find.textContaining('only the owner'), findsNothing);
    await _openRowMenu(tester, _rent);
    expect(find.byKey(ValueKey('category-delete-$_rent')), findsOneWidget);
  });

  Future<void> openEditor(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('open-events')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('panel-new-event')));
    await tester.pumpAndSettle();
  }

  String fieldText(WidgetTester tester) => tester
      .widgetList<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('editor-category-field')),
          matching: find.byType(Text),
        ),
      )
      .map((t) => t.data)
      .join('|');

  testWidgets('the editor: category is one full-width drop-down after the '
      'type (no pills); picking recolours the header and saves; the last '
      'used is the default next time', (tester) async {
    final (store, _) = await _pump(tester);
    await openEditor(tester);
    final picker = find.byKey(const ValueKey('editor-category'));
    expect(picker, findsOneWidget);
    expect(
      find.descendant(of: picker, matching: find.byType(TextField)),
      findsNothing,
    );
    // No pills: the rows exist only in the open menu.
    expect(find.byKey(ValueKey('editor-category-$_groc')), findsNothing);
    final field = find.byKey(const ValueKey('editor-category-field'));
    final amount = find.byKey(const ValueKey('editor-amount'));
    expect(
      tester.getSize(field).width,
      closeTo(tester.getSize(amount).width, 1),
    );
    expect(
      tester.getTopLeft(picker).dy,
      greaterThan(
        tester.getTopLeft(find.byKey(const ValueKey('editor-kind'))).dy,
      ),
    );
    expect(
      find.descendant(of: field, matching: find.text('Category')),
      findsOneWidget,
    );
    await pickCategory(tester, _groc);
    expect(fieldText(tester), contains('Groceries'));
    final header = tester.widget<AnimatedContainer>(
      find.byKey(const ValueKey('editor-header')),
    );
    expect(
      (header.decoration! as BoxDecoration).color,
      colorFromHex('#B36A12'),
    );
    await tester.enterText(_field('editor-amount'), '12');
    await tester.tap(find.byKey(const ValueKey('editor-save')));
    await tester.pumpAndSettle();
    expect(store.calls.last, startsWith('create Groceries $_groc'));
    await tester.pump(const Duration(seconds: 6));
    // Next time: the last used category is the default (checked in the
    // menu).
    await tester.tap(find.byKey(const ValueKey('panel-new-event')));
    await tester.pumpAndSettle();
    expect(fieldText(tester), contains('Groceries'));
    await openCategoryMenu(tester);
    expect(
      find.descendant(
        of: find.byKey(ValueKey('editor-category-$_groc')).last,
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(ValueKey('editor-category-$_rent')).last,
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsNothing,
    );
  });

  testWidgets('the default: the event\'s own category, else the last used, '
      'else the previous transaction, else the first visible', (tester) async {
    final (store, _) = await _pump(tester);
    await openEditor(tester);
    // Nothing stored yet: the most recently created event (last in the
    // list; the fake ends with Groceries).
    expect(fieldText(tester), contains('Groceries'));
    await pickCategory(tester, _wages);
    await tester.enterText(_field('editor-amount'), '3');
    await tester.tap(find.byKey(const ValueKey('editor-save')));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 6));
    // A new one: the last used.
    await tester.tap(find.byKey(const ValueKey('panel-new-event')));
    await tester.pumpAndSettle();
    expect(fieldText(tester), contains('Wages'));
    await tester.tap(find.byKey(const ValueKey('editor-close')));
    await tester.pumpAndSettle();
    // An existing event: its own (Rent), not the last used.
    expect(store.txs['rent'], isNotNull);
    if (find.byKey(const ValueKey('row-line1-rent')).evaluate().isEmpty) {
      await tester.tap(find.byKey(const ValueKey('open-events')));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.byKey(const ValueKey('row-line1-rent')).first);
    await tester.pumpAndSettle();
    expect(fieldText(tester), contains('Rent'));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('"Create category" is the menu\'s last row (after a '
      'divider); creating one Title Cases the name, closes the dialog '
      'and selects it', (tester) async {
    final (_, cats) = await _pump(tester, size: const Size(390, 844));
    await openEditor(tester);
    await openCategoryMenu(tester);
    final create = find.byKey(const ValueKey('editor-create-category-item'));
    expect(create, findsOneWidget);
    expect(find.text('Create category'), findsOneWidget);
    expect(find.text('Manage categories…'), findsNothing);
    // It opens a dialog with a Name field: a touch on the row primes the
    // phone keyboard inside the tap (the item acts a frame later).
    expect(_touchPrimes(tester, 'editor-create-category-item', create), 'text');
    for (final id in [_wages, _rent, _groc]) {
      expect(
        tester.getTopLeft(create).dy,
        greaterThan(
          tester
              .getTopLeft(find.byKey(ValueKey('editor-category-$id')).last)
              .dy,
        ),
      );
    }
    // A divider sits between the last category row and Create.
    final wagesBottom = tester
        .getRect(find.byKey(ValueKey('editor-category-$_wages')).last)
        .bottom;
    final createTop = tester.getTopLeft(create).dy;
    expect(
      find.byType(Divider).evaluate().any((e) {
        final box = e.renderObject! as RenderBox;
        final y = box.localToGlobal(Offset.zero).dy;
        return y >= wagesBottom - 1 && y <= createTop + 1;
      }),
      isTrue,
    );
    await tester.tap(create);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('create-category-dialog')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('categories-manager')), findsNothing);
    await tester.enterText(_field('create-category-name'), 'car insurance');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(cats.calls, contains('create Car Insurance'));
    expect(find.byKey(const ValueKey('create-category-dialog')), findsNothing);
    expect(fieldText(tester), contains('Car Insurance'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Esc closes only the open menu, not the editor; Enter / '
      'Space open it, arrows move, Enter picks', (tester) async {
    await _pump(tester);
    await openEditor(tester);
    final menuRow = find.byKey(ValueKey('editor-category-$_rent'));
    await pickCategory(tester, _groc);
    await openCategoryMenu(tester);
    expect(menuRow, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(menuRow, findsNothing, reason: 'menu closed');
    expect(
      find.byKey(const ValueKey('editor-save')),
      findsOneWidget,
      reason: 'editor open',
    );
    // Keyboard: focus the field, Enter opens, ↓ moves, Enter picks.
    final field = find.byKey(const ValueKey('editor-category-field'));
    Focus.of(
      tester.element(
        find.descendant(of: field, matching: find.byType(InputDecorator)),
      ),
    ).requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(menuRow, findsOneWidget, reason: 'Enter opens');
    // The chosen row (Groceries) has focus; ↓ moves to Rent.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(menuRow, findsNothing);
    expect(fieldText(tester), contains('Rent'));
    // Space opens too; Esc again closes only the menu.
    Focus.of(
      tester.element(
        find.descendant(of: field, matching: find.byType(InputDecorator)),
      ),
    ).requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(menuRow, findsOneWidget, reason: 'Space opens');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(menuRow, findsNothing);
    expect(find.byKey(const ValueKey('editor-save')), findsOneWidget);
    expect(fieldText(tester), contains('Rent'));
  });

  testWidgets('no categories: the field is a "Create a category" prompt '
      'that opens the create dialog and selects the new category', (
    tester,
  ) async {
    final (store, cats) = await _pump(tester);
    store.txs.clear();
    ProviderScope.containerOf(tester.element(find.byType(TimelinePage)))
        .invalidate(categoriesProvider);
    await tester.pumpAndSettle();
    await openEditor(tester);
    expect(find.byKey(const ValueKey('editor-category-field')), findsNothing);
    final create = find.byKey(const ValueKey('editor-create-category'));
    expect(create, findsOneWidget);
    expect(find.text('Create a category'), findsOneWidget);
    // It opens a dialog with a Name field: a touch on it primes the
    // phone keyboard inside the tap.
    expect(_touchPrimes(tester, 'editor-create-category', create), 'text');
    // Saving without one keeps the error.
    await tester.enterText(_field('editor-amount'), '5');
    await tester.tap(find.byKey(const ValueKey('editor-save')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('editor-category-error')), findsOneWidget);
    expect(store.calls.where((c) => c.startsWith('create')), isEmpty);
    await tester.tap(create);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('create-category-dialog')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('categories-manager')), findsNothing);
    await tester.enterText(_field('create-category-name'), 'food');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(cats.calls, contains('create Food'));
    expect(find.byKey(const ValueKey('create-category-dialog')), findsNothing);
    expect(fieldText(tester), contains('Food'));
    expect(find.byKey(const ValueKey('editor-category-error')), findsNothing);
  });

  testWidgets('viewers: the field shows the category, read-only, no menu', (
    tester,
  ) async {
    await _pump(tester, role: Role.viewer);
    await tester.tap(find.byKey(const ValueKey('open-events')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('row-line1-rent')).first);
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('editor-category-field'));
    expect(field, findsOneWidget);
    expect(fieldText(tester), contains('Rent'));
    expect(tester.widget<InkWell>(field).onTap, isNull);
    await tester.tap(field, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('editor-category-$_groc')), findsNothing);
    expect(
      find.byKey(const ValueKey('editor-create-category-item')),
      findsNothing,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });

  for (final (label, size) in const [
    ('desktop', Size(1440, 900)),
    ('phone 320', Size(320, 640)),
  ]) {
    testWidgets('$label: long names ellipsise in the field and the menu; '
        'many categories scroll', (tester) async {
      final (_, cats) = await _pump(tester, size: size);
      final long = 'A very long category name ${'that keeps going ' * 3}'
          .trim();
      final names = [long, for (var i = 1; i <= 30; i++) 'Cat $i'];
      for (final n in names) {
        await cats.create('acc', name: n.substring(0, n.length.clamp(0, 60)));
      }
      ProviderScope.containerOf(tester.element(find.byType(TimelinePage)))
          .invalidate(categoriesProvider);
      await tester.pumpAndSettle();
      await openEditor(tester);
      final longId = fakeCategoryId(
        long.substring(0, long.length.clamp(0, 60)),
      );
      await pickCategory(tester, longId);
      final field = find.byKey(const ValueKey('editor-category-field'));
      final screen = tester.view.physicalSize.width;
      expect(tester.getRect(field).right, lessThanOrEqualTo(screen));
      await openCategoryMenu(tester);
      final row = find.byKey(ValueKey('editor-category-$longId')).last;
      expect(
        tester.getRect(row).width,
        closeTo(tester.getSize(field).width, 1),
      );
      final scrollables = find.ancestor(
        of: row,
        matching: find.byType(Scrollable),
      );
      expect(scrollables, findsWidgets);
      // The last rows are reachable by scrolling; nothing overflows.
      final last = find
          .byKey(ValueKey('editor-category-${fakeCategoryId('Wages')}'))
          .last;
      await tester.scrollUntilVisible(last, 100, scrollable: scrollables.first);
      expect(last.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('eye menu: a Categories section (apart from streams) toggles '
      'a category\'s visibility', (tester) async {
    final (_, cats) = await _pump(tester);
    await tester.tap(find.byKey(const ValueKey('fit-menu')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('categories-heading')), findsOneWidget);
    final toggle = find.descendant(
      of: find.byKey(ValueKey('view-category-$_rent')),
      matching: find.byType(CheckboxMenuButton),
    );
    expect(tester.widget<CheckboxMenuButton>(toggle).value, isTrue);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(cats.calls, contains('update $_rent   true'));
    expect(tester.widget<CheckboxMenuButton>(toggle).value, isFalse);
    expect(
      find.byKey(const ValueKey('view-manage-categories')),
      findsOneWidget,
    );
  });

  testWidgets('eye menu: viewers see the categories but can\'t toggle', (
    tester,
  ) async {
    await _pump(tester, role: Role.viewer);
    await tester.tap(find.byKey(const ValueKey('fit-menu')));
    await tester.pumpAndSettle();
    final toggle = find.descendant(
      of: find.byKey(ValueKey('view-category-$_rent')),
      matching: find.byType(CheckboxMenuButton),
    );
    expect(tester.widget<CheckboxMenuButton>(toggle).onChanged, isNull);
  });

  for (final (label, size) in const [
    ('desktop', Size(1440, 900)),
    ('phone 390', Size(390, 844)),
    ('phone 320', Size(320, 640)),
  ]) {
    testWidgets('$label: type filter is Credit, Debit, Transfer, Sync (no '
        'All), none selected by default (shows all); a selection is a '
        'union and any chip turns off; the editor offers the same types in '
        'the same order, Debit first selected', (tester) async {
      await _pump(tester, size: size);
      tester.platformDispatcher.textScaleFactorTestValue = 1;
      await tester.tap(find.byKey(const ValueKey('open-events')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('filter-all')), findsNothing);
      expect(find.byKey(const ValueKey('filter-disabled')), findsNothing);
      EventTypeButtons<EventType> bar() =>
          tester.widget<EventTypeButtons<EventType>>(
            find.byKey(const ValueKey('events-type-filter')),
          );
      final names = ['credit', 'debit', 'transfer', 'sync'];
      bool selected(String n) =>
          bar().selected.contains(EventType.values.byName(n));
      expect(
        [for (final b in bar().buttons) b.label],
        ['Credit', 'Debit', 'Transfer', 'Sync'],
      );
      expect(
        [for (final n in names) selected(n)],
        [false, false, false, false],
      );
      // One row inside the panel (no wrap, no overflow at 320px).
      final panel = tester.getRect(
        find.byKey(const ValueKey('events-panel-body')),
      );
      final tops = <double>{};
      for (final n in names) {
        final r = tester.getRect(find.byKey(ValueKey('filter-$n')));
        expect(r.right, lessThanOrEqualTo(panel.right));
        tops.add(r.top);
      }
      expect(tops, hasLength(1));
      bool row(String id) =>
          find.byKey(ValueKey('dismiss-$id')).evaluate().isNotEmpty ||
          find.byKey(ValueKey('row-delete-$id')).evaluate().isNotEmpty;
      expect(row('wages') && row('rent'), isTrue);
      Future<void> tap(String n) async {
        await tester.tap(find.byKey(ValueKey('filter-$n')));
        await tester.pumpAndSettle();
      }

      // Credit alone: the (debit) Rent row leaves.
      await tap('credit');
      expect(selected('credit'), isTrue);
      expect(row('rent'), isFalse);
      // Credit + Debit: the union, every row back.
      await tap('debit');
      expect([for (final n in names) selected(n)], [true, true, false, false]);
      expect(row('wages') && row('rent'), isTrue);
      // Any chip turns off; none left shows everything again.
      await tap('credit');
      await tap('debit');
      expect(
        [for (final n in names) selected(n)],
        [false, false, false, false],
      );
      expect(row('wages') && row('rent'), isTrue);
      // Transfer alone matches nothing here; Clear filter goes back to none.
      await tap('transfer');
      expect(row('wages') || row('rent'), isFalse);
      expect(find.byKey(const ValueKey('events-no-matches')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('events-clear-filters')));
      await tester.pumpAndSettle();
      expect(
        [for (final n in names) selected(n)],
        [false, false, false, false],
      );
      expect(row('wages') && row('rent'), isTrue);
      // The new event screen: same labels, same order (Loan after
      // Transfer where offered).
      await tester.tap(find.byKey(const ValueKey('panel-new-event')));
      await tester.pumpAndSettle();
      final seg = tester.widget<EventTypeButtons<Object?>>(
        find.byKey(const ValueKey('editor-kind')),
      );
      expect(
        [for (final b in seg.buttons) b.label],
        ['Credit', 'Debit', 'Transfer', 'Loan', 'Sync'],
      );
      // The same colours and icons as the filter (and the list's badges).
      for (final (i, t) in EventType.values.indexed) {
        final b = seg.buttons[i < 3 ? i : 4];
        expect((b.color, b.icon), (t.color, t.icon), reason: t.label);
      }
      expect([for (final k in seg.selected) (k as Enum).name], ['debit']);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 2));
    });
  }

  for (final (label, size) in const [
    ('desktop', Size(1440, 900)),
    ('phone', Size(390, 844)),
  ]) {
    testWidgets('$label: a full-width category dropdown (no text search) '
        'filters the list; All categories clears; the empty state says so', (
      tester,
    ) async {
      await _pump(tester, size: size);
      await tester.tap(find.byKey(const ValueKey('open-events')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('events-search')), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('events-panel-body')),
          matching: find.byType(TextField),
        ),
        findsNothing,
      );
      final dd = find.byKey(const ValueKey('events-category-filter'));
      expect(dd, findsOneWidget);
      expect(find.text('All categories'), findsWidgets);
      // Full width: as wide as the filter chips' row allows (the panel
      // minus its 20px gutters).
      final panel = tester.getRect(
        find.byKey(const ValueKey('events-panel-body')),
      );
      expect(tester.getSize(dd).width, closeTo(panel.width - 40, 1));
      Future<void> pick(String key) async {
        await tester.tap(dd);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(ValueKey(key)).last);
        await tester.pumpAndSettle();
      }

      bool row(String id) =>
          find.byKey(ValueKey('dismiss-$id')).evaluate().isNotEmpty ||
          find.byKey(ValueKey('row-delete-$id')).evaluate().isNotEmpty;
      // The open menu: All categories plus each category with its dot.
      await tester.tap(dd);
      await tester.pumpAndSettle();
      for (final id in [_wages, _rent, _groc]) {
        expect(find.byKey(ValueKey('filter-category-$id')), findsWidgets);
      }
      await tester.tap(find.byKey(ValueKey('filter-category-$_groc')).last);
      await tester.pumpAndSettle();
      expect(row('g1') && row('g2'), isTrue);
      expect(row('rent') || row('wages'), isFalse);
      // One at a time: choosing Rent replaces Groceries.
      await pick('filter-category-$_rent');
      expect(row('rent'), isTrue);
      expect(row('g1') || row('wages'), isFalse);
      // Credit only: nothing in Rent matches; the empty state names the
      // category and Clear filters resets both.
      await tester.tap(find.byKey(const ValueKey('filter-credit')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('events-no-matches')), findsOneWidget);
      expect(find.textContaining('category Rent'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('events-clear-filters')));
      await tester.pumpAndSettle();
      expect(row('wages') && row('rent') && row('g1'), isTrue);
      expect(find.text('All categories'), findsOneWidget);
      // All categories clears a selection.
      await pick('filter-category-$_wages');
      expect(row('rent'), isFalse);
      await pick('filter-category-all');
      expect(row('wages') && row('rent') && row('g1'), isTrue);
      expect(tester.takeException(), isNull);
    });
  }

  for (final (label, size) in const [
    ('desktop', Size(1440, 900)),
    ('phone 390', Size(390, 844)),
    ('phone 320', Size(320, 640)),
  ]) {
    testWidgets('$label: every type label is fully visible (also with '
        'Transfer selected), at full text size', (tester) async {
      await _pump(tester, size: size);
      tester.platformDispatcher.textScaleFactorTestValue = 1;
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('open-events')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('panel-new-event')));
      await tester.pumpAndSettle();
      void check() {
        final kind = tester.getRect(find.byKey(const ValueKey('editor-kind')));
        final tops = <double>{};
        for (final (k, t) in const [
          ('credit', 'Credit'),
          ('debit', 'Debit'),
          ('transfer', 'Transfer'),
          ('loan', 'Loan'),
          ('sync', 'Sync'),
        ]) {
          final btn = find.byKey(ValueKey('editor-kind-$k'));
          final r = tester.getRect(btn);
          tops.add(r.top);
          expect(r.left, greaterThanOrEqualTo(kind.left - 0.5), reason: t);
          expect(r.right, lessThanOrEqualTo(kind.right + 0.5), reason: t);
          final f = find.descendant(of: btn, matching: find.text(t));
          if (f.evaluate().isEmpty) {
            // Icon only: the label is its tooltip.
            expect(
              find.descendant(of: btn, matching: find.byType(Tooltip)),
              findsOneWidget,
              reason: t,
            );
            expect(
              tester
                  .widget<Tooltip>(
                    find.descendant(of: btn, matching: find.byType(Tooltip)),
                  )
                  .message,
              startsWith(t),
            );
            continue;
          }
          final p = tester.renderObject<RenderParagraph>(f);
          expect(
            p.textSize.width,
            lessThanOrEqualTo(p.size.width + 0.5),
            reason: '$t is cut',
          );
          // Readable: never shrunk much to fit. (The test font draws every
          // glyph a full em wide, ~1.5x real text, so this bound is loose;
          // real widths are checked in the browser.)
          expect(
            tester.getRect(f).width / p.size.width,
            greaterThan(0.65),
            reason: '$t is tiny',
          );
        }
        // One row.
        expect(tops, hasLength(1), reason: '$tops');
        expect(tester.takeException(), isNull);
      }

      check();
      await tester.tap(find.byKey(const ValueKey('editor-kind-transfer')));
      await tester.pumpAndSettle();
      check();
    });
  }

  testWidgets('confirmations are singular for one event, plural for more '
      '(never "all 1 transaction")', (tester) async {
    await _pump(tester);
    await _openManager(tester);
    // Rent has 1 transaction.
    await _openRowMenu(tester, _rent);
    await tester.tap(find.byKey(ValueKey('category-delete-$_rent')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('"Rent" and its 1 transaction in this stream.'),
      findsOneWidget,
    );
    expect(find.textContaining('all 1'), findsNothing);
    await tester.tap(find.text('Cancel').last);
    await tester.pumpAndSettle();
    await _openRowMenu(tester, _rent);
    expect(find.text('Delete 1 transaction'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('category-delete-events-$_rent')));
    await tester.pumpAndSettle();
    expect(find.text('Delete 1 transaction?'), findsOneWidget);
    expect(
      find.textContaining(
        'The 1 transaction in "Rent" is deleted in this stream.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('All 1'), findsNothing);
    await tester.tap(find.text('Cancel').last);
    await tester.pumpAndSettle();
    // Groceries has 2.
    await _openRowMenu(tester, _groc);
    expect(find.text('Delete 2 transactions'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('category-delete-events-$_groc')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining(
        'All 2 transactions in "Groceries" are deleted in this stream.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('plans: the name makes a new category; a taken name is '
      'flagged inline and blocks the commit before any save', (tester) async {
    final store = _Store();
    final events = _EventRepo(store);
    final cats = _Cats(store, events);
    final c = ProviderContainer(
      overrides: [
        streamRepositoryProvider.overrideWithValue(_StreamRepo(store)),
        eventRepositoryProvider.overrideWithValue(events),
        categoryRepositoryProvider.overrideWithValue(cats),
      ],
    );
    addTearDown(c.dispose);
    await c.read(categoriesProvider('acc').future);
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SolveSheet(
                streamId: 'acc',
                initial: const SolveRequest(
                  name: 'Rent',
                  direction: EventDirection.credit,
                  unit: RecurrenceUnit.weeks,
                ),
                creditOnly: true,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final name = tester.widget<TextField>(_field('plan-name'));
    expect(name.controller!.text, 'Rent 2', reason: 'a free default');
    await tester.enterText(_field('plan-name'), 'groceries');
    await tester.pumpAndSettle();
    expect(find.textContaining('already exists'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const ValueKey('solve-commit')))
          .onPressed,
      isNull,
    );
    await tester.enterText(_field('plan-name'), 'Holiday');
    await tester.pumpAndSettle();
    expect(find.textContaining('already exists'), findsNothing);
  });

  group('sorted by name', () {
    test('natural, case-insensitive order', () {
      final names = ['Cat 10', 'banana', 'Cat 2', 'apple', 'Apple', 'cat 1'];
      names.sort(compareCategoryNames);
      expect(names, ['Apple', 'apple', 'banana', 'cat 1', 'Cat 2', 'Cat 10']);
      final cats = sortedCategories([
        const Category(id: 'w', streamId: 's', name: 'Wages', color: '#000'),
        const Category(id: 'g', streamId: 's', name: 'groceries', color: '#0'),
      ]);
      expect(cats.map((c) => c.id), ['g', 'w']);
    });

    /// Adds categories (created in this, unsorted, order) and reloads.
    Future<void> addCats(
      WidgetTester tester,
      _Cats cats,
      List<String> n,
    ) async {
      for (final name in n) {
        await cats.create('acc', name: name);
      }
      ProviderScope.containerOf(tester.element(find.byType(TimelinePage)))
          .invalidate(categoriesProvider);
      await tester.pumpAndSettle();
    }

    void inOrder(WidgetTester tester, List<Finder> finders) {
      final ys = [for (final f in finders) tester.getTopLeft(f.last).dy];
      for (var i = 1; i < ys.length; i++) {
        expect(ys[i], greaterThan(ys[i - 1]), reason: 'item $i out of order');
      }
    }

    final order = ['apple', 'Cat 2', 'Cat 10', 'Groceries', 'Rent', 'Wages'];
    String idOf(String n) => fakeCategoryId(n);

    testWidgets('the manager lists rows by name with the new row last; a '
        'rename re-sorts on commit (not while typing) and stays in view; a '
        'created one lands in its place', (tester) async {
      final (_, cats) = await _pump(tester, size: const Size(320, 640));
      await addCats(tester, cats, ['Cat 10', 'apple', 'Cat 2']);
      await _openManager(tester);
      final scroll = find
          .descendant(
            of: find.byKey(const ValueKey('categories-manager')),
            matching: find.byType(Scrollable),
          )
          .first;
      Rect view() => tester.getRect(scroll);
      Future<void> show(String key) async {
        await tester.scrollUntilVisible(
          find.byKey(ValueKey(key)),
          60,
          scrollable: scroll,
        );
        await tester.pumpAndSettle();
      }

      final rows = [
        for (final n in order) find.byKey(ValueKey('category-row-${idOf(n)}')),
      ];
      for (final r in rows) {
        expect(r, findsOneWidget);
      }
      inOrder(tester, [
        ...rows,
        find.byKey(const ValueKey('category-new-row')),
      ]);

      // Typing doesn't move the row; commit does.
      final a = idOf('apple');
      await tester.tap(find.byKey(ValueKey('category-name-$a')));
      await tester.pumpAndSettle();
      await tester.enterText(_field('category-name-field-$a'), 'Zucchini');
      await tester.pumpAndSettle();
      inOrder(tester, [
        find.byKey(ValueKey('category-row-$a')),
        find.byKey(ValueKey('category-row-${idOf('Cat 2')}')),
      ]);
      expect(_field('category-name-field-$a'), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(cats.calls, contains(startsWith('update $a Zucchini')));
      inOrder(tester, [
        find.byKey(ValueKey('category-row-${idOf('Wages')}')),
        find.byKey(ValueKey('category-row-$a')),
        find.byKey(const ValueKey('category-new-row')),
      ]);
      // Scrolled to where it went.
      final r = tester.getRect(find.byKey(ValueKey('category-row-$a')));
      expect(view().top, lessThanOrEqualTo(r.top + 0.5));
      expect(view().bottom, greaterThanOrEqualTo(r.bottom - 0.5));

      // A new one appears in its sorted place, the new row stays last.
      await show('category-new-row');
      await tester.enterText(_field('category-new-name'), 'Hobbies');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(cats.calls, contains('create Hobbies'));
      inOrder(tester, [
        find.byKey(ValueKey('category-row-${idOf('Groceries')}')),
        find.byKey(ValueKey('category-row-${idOf('Hobbies')}')),
        find.byKey(ValueKey('category-row-${idOf('Rent')}')),
        find.byKey(const ValueKey('category-new-row')),
      ]);
      expect(tester.takeException(), isNull);
    });

    for (final size in const [
      Size(1440, 900),
      Size(412, 915),
      Size(320, 640),
    ]) {
      testWidgets('${size.width.toInt()}px: the new-category row is pinned '
          'below the rows; only the rows scroll; a created one is revealed', (
        tester,
      ) async {
        final (_, cats) = await _pump(tester, size: size);
        await addCats(tester, cats, [for (var i = 1; i <= 30; i++) 'Extra $i']);
        await _openManager(tester);
        final scroll = find
            .descendant(
              of: find.byKey(const ValueKey('categories-manager')),
              matching: find.byType(Scrollable),
            )
            .first;
        final newRow = find.byKey(const ValueKey('category-new-row'));
        expect(newRow, findsOneWidget);
        // Not inside the scrolling table, and below it.
        expect(find.descendant(of: scroll, matching: newRow), findsNothing);
        final view = tester.getRect(scroll);
        final before = tester.getRect(newRow);
        expect(before.top, greaterThanOrEqualTo(view.bottom - 0.5));
        expect(before.bottom, lessThanOrEqualTo(size.height));
        // Scrolling the rows leaves it where it is.
        final first = tester.getRect(
          find.byKey(ValueKey('category-row-${idOf('Extra 1')}')),
        );
        await tester.drag(scroll, const Offset(0, -2000));
        await tester.pumpAndSettle();
        expect(tester.getRect(newRow), before);
        expect(
          tester
              .getRect(find.byKey(ValueKey('category-row-${idOf('Extra 1')}')))
              .top,
          lessThan(first.top),
        );
        // Create from the pinned row (scrolled to the end): the new one,
        // sorted near the top, is scrolled into view.
        await tester.enterText(_field('category-new-name'), 'Aardvark');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(cats.calls, contains('create Aardvark'));
        final created = tester.getRect(
          find.byKey(ValueKey('category-row-${idOf('Aardvark')}')),
        );
        expect(created.top, greaterThanOrEqualTo(view.top - 0.5));
        expect(created.bottom, lessThanOrEqualTo(view.bottom + 0.5));
        expect(tester.getRect(newRow).top, closeTo(before.top, 1));
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('a short list keeps the manager compact, the new row right '
        'under the last row', (tester) async {
      await _pump(tester);
      await _openManager(tester);
      final last = tester.getRect(
        find.byKey(ValueKey('category-row-${idOf('Wages')}')),
      );
      final newRow = tester.getRect(
        find.byKey(const ValueKey('category-new-row')),
      );
      expect(newRow.top - last.bottom, lessThan(20));
      final scroll = find
          .descendant(
            of: find.byKey(const ValueKey('categories-manager')),
            matching: find.byType(Scrollable),
          )
          .first;
      expect(tester.state<ScrollableState>(scroll).position.maxScrollExtent, 0);
    });

    testWidgets('the editor picker, the list filter and the eye menu are '
        'sorted the same way', (tester) async {
      final (_, cats) = await _pump(tester);
      await addCats(tester, cats, ['Cat 10', 'apple', 'Cat 2']);
      // Eye menu.
      await tester.tap(find.byKey(const ValueKey('fit-menu')));
      await tester.pumpAndSettle();
      inOrder(tester, [
        for (final n in order) find.byKey(ValueKey('view-category-${idOf(n)}')),
      ]);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      // Events list dropdown.
      await tester.tap(find.byKey(const ValueKey('open-events')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('events-category-filter')));
      await tester.pumpAndSettle();
      inOrder(tester, [
        find.byKey(const ValueKey('filter-category-all')),
        for (final n in order)
          find.byKey(ValueKey('filter-category-${idOf(n)}')),
      ]);
      await tester.tap(find.byKey(const ValueKey('filter-category-all')).last);
      await tester.pumpAndSettle();
      // Editor picker: the drop-down's rows, Create last.
      await tester.tap(find.byKey(const ValueKey('panel-new-event')));
      await tester.pumpAndSettle();
      await openCategoryMenu(tester);
      inOrder(tester, [
        for (final n in order)
          find.byKey(ValueKey('editor-category-${idOf(n)}')),
        find.byKey(const ValueKey('editor-create-category-item')),
      ]);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('editor-save')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 10));
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('drag handle reorders siblings and shows a drop line', (
    tester,
  ) async {
    final (_, cats) = await _pump(tester);
    await _openManager(tester);
    // Default order is name-sorted: Groceries, Rent, Wages.
    final groc = tester.getRect(find.byKey(ValueKey('category-row-$_groc')));
    final wages = tester.getRect(find.byKey(ValueKey('category-row-$_wages')));
    expect(groc.top, lessThan(wages.top));
    final handle = find.byKey(ValueKey('category-drag-$_groc'));
    final gesture = await tester.startGesture(tester.getCenter(handle));
    await tester.pump();
    await gesture.moveTo(wages.center + const Offset(0, 24));
    await tester.pump();
    expect(find.byKey(const ValueKey('category-drop-line')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('category-drag-feedback')),
      findsOneWidget,
    );
    await gesture.up();
    await tester.pumpAndSettle();
    expect(cats.calls, contains('reorder top $_rent,$_wages,$_groc'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('viewers have no drag handle', (tester) async {
    await _pump(tester, role: Role.viewer);
    await _openManager(tester);
    expect(find.byKey(ValueKey('category-drag-$_rent')), findsNothing);
  });

  testWidgets('a long name stays on one line and ellipsises at 320px', (
    tester,
  ) async {
    const name =
        'Household subscription for streaming and digital media services';
    final id = fakeCategoryId(name);
    await _pump(
      tester,
      size: const Size(320, 640),
      extra: [Category(id: id, streamId: 'acc', name: name, color: '#3D6FD8')],
    );
    await _openManager(tester);
    final label = find.byKey(ValueKey('category-name-$id'));
    final text = tester.widget<Text>(
      find.descendant(of: label, matching: find.byType(Text)),
    );
    expect(text.maxLines, 1);
    expect(text.overflow, TextOverflow.ellipsis);
    expect(text.softWrap, isFalse);
    final para = tester.renderObject<RenderParagraph>(
      find.descendant(of: label, matching: find.byType(RichText)),
    );
    expect(para.didExceedMaxLines, isTrue);
    expect(para.size.height, lessThan(28));
    expect(tester.takeException(), isNull);
  });

  testWidgets('tapping a folder row or its chevron expands and collapses', (
    tester,
  ) async {
    const housingId = 'cat-housing';
    const mortId = 'cat-mortgage';
    await _pump(
      tester,
      extra: [
        const Category(
          id: housingId,
          streamId: 'acc',
          name: 'Housing',
          color: '#3D6FD8',
        ),
        const Category(
          id: mortId,
          streamId: 'acc',
          name: 'Mortgage repayment',
          color: '#B36A12',
          parentId: housingId,
          depth: 1,
        ),
      ],
    );
    await _openManager(tester);
    expect(
      find.byKey(const ValueKey('category-folder-$housingId')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('category-color-$housingId')),
      findsNothing,
    );
    FolderGlyph folderIcon() => tester.widget<FolderGlyph>(
      find.byKey(const ValueKey('category-folder-$housingId')),
    );
    // Roots start expanded, so the leaf is already visible; the
    // folder mark uses the category's own colour (not muted grey).
    expect(folderIcon().open, isTrue);
    expect(folderIcon().color, const Color(0xFF3D6FD8));
    expect(folderIcon().size, kCategoryManagerFolderSize);
    // The glyph stays the colour-dot size, not stretched to the row
    // hit target; a gap remains before the name, like the leaves.
    final mark = tester.getRect(
      find.descendant(
        of: find.byKey(const ValueKey('category-folder-$housingId')),
        matching: find.byType(CustomPaint),
      ),
    );
    expect(mark.width, kCategoryManagerFolderSize);
    expect(mark.height, kCategoryManagerFolderSize);
    final nameBox = tester.getRect(
      find.byKey(const ValueKey('category-name-$housingId')),
    );
    expect(nameBox.left - mark.right, greaterThanOrEqualTo(8));
    expect(find.byKey(const ValueKey('category-row-$mortId')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('category-color-$mortId')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('category-name-$housingId')));
    await tester.pumpAndSettle();
    expect(folderIcon().open, isFalse);
    expect(folderIcon().color, const Color(0xFF3D6FD8));
    expect(find.byKey(const ValueKey('category-row-$mortId')), findsNothing);
    expect(
      find.byKey(const ValueKey('category-name-field-$housingId')),
      findsNothing,
    );
    await tester.tap(find.byKey(const ValueKey('category-expand-$housingId')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('category-row-$mortId')), findsOneWidget);
  });

  testWidgets('Sync is a transaction type, not a visible category in picker, '
      'manager, view menu or the events filter', (tester) async {
    const sync = Category(
      id: 'cat-sync',
      streamId: 'acc',
      name: 'Sync',
      color: '#5AA9A3',
    );
    await _pump(tester, extra: [sync]);
    await openEditor(tester);
    await openCategoryMenu(tester);
    expect(find.text('Create category'), findsOneWidget);
    expect(find.text('Wages'), findsWidgets);
    expect(
      find.byKey(const ValueKey('editor-category-cat-sync')),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byType(CategoryDropdown),
        matching: find.text('Sync'),
      ),
      findsNothing,
    );
    // The type selector still offers Sync as a kind (icon + tooltip;
    // the visible label may be omitted at this width).
    expect(find.byKey(const ValueKey('editor-kind-sync')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('editor-close')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('fit-menu')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('view-category-cat-sync')), findsNothing);
    expect(find.text('Wages'), findsWidgets);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await _openManager(tester);
    expect(find.byKey(const ValueKey('category-row-cat-sync')), findsNothing);
    expect(find.byKey(const ValueKey('category-name-cat-sync')), findsNothing);
    expect(find.text('Wages'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('categories-close')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('open-events')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('events-category-filter')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('filter-category-cat-sync')),
      findsNothing,
    );
    expect(find.text('All categories'), findsWidgets);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('a stream with only the reserved Sync category still shows '
      'the create-category prompt', (tester) async {
    final (store, _) = await _pump(tester);
    store.txs.clear();
    final cats = ProviderScope.containerOf(
      tester.element(find.byType(TimelinePage)),
    ).read(categoryRepositoryProvider);
    if (cats is FakeCategoryRepository) {
      cats.extra['acc'] = [
        const Category(
          id: 'cat-sync',
          streamId: 'acc',
          name: 'Sync',
          color: '#5AA9A3',
        ),
      ];
    }
    ProviderScope.containerOf(tester.element(find.byType(TimelinePage)))
        .invalidate(categoriesProvider);
    await tester.pumpAndSettle();
    await openEditor(tester);
    expect(find.byKey(const ValueKey('editor-category-field')), findsNothing);
    expect(
      find.byKey(const ValueKey('editor-create-category')),
      findsOneWidget,
    );
    expect(find.text('Create a category'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets(
    'Create category from the picker focuses Name so typing starts immediately',
    (tester) async {
      await _pump(tester);
      await openEditor(tester);
      await openCategoryMenu(tester);
      await tester.tap(
        find.byKey(const ValueKey('editor-create-category-item')),
      );
      await tester.pumpAndSettle();
      final name = tester.widget<TextField>(
        find.byKey(const ValueKey('create-category-name')),
      );
      expect(name.focusNode?.hasFocus, isTrue);
      // Type without tapping the field first.
      await tester.enterText(_field('create-category-name'), 'fuel');
      expect(
        tester
            .widget<TextField>(
              find.byKey(const ValueKey('create-category-name')),
            )
            .controller
            ?.text,
        'fuel',
      );
    },
  );

  testWidgets(
    'Categories manager focuses the new-name field; New subcategory does too',
    (tester) async {
      await _pump(tester);
      await _openManager(tester);
      final name = tester.widget<TextField>(
        find.byKey(const ValueKey('category-new-name')),
      );
      expect(name.focusNode?.hasFocus, isTrue);
      await tester.enterText(_field('category-new-name'), 'top level');
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('category-new-name')))
            .controller
            ?.text,
        'top level',
      );

      await _openRowMenu(tester, _rent);
      await tester.tap(find.byKey(ValueKey('category-add-child-$_rent')));
      await tester.pumpAndSettle();
      final sub = tester.widget<TextField>(
        find.byKey(const ValueKey('category-new-name')),
      );
      expect(sub.focusNode?.hasFocus, isTrue);
      expect(find.textContaining('New subcategory of Rent'), findsOneWidget);
    },
  );
}

/// The keyboard kind a touch at the centre of [target] primes through
/// hotspot [id], or null when it would not prime.
String? _touchPrimes(WidgetTester tester, String id, Finder target) {
  final hotspot = kbHotspots[id];
  if (hotspot == null) return null;
  final c = tester.getCenter(target);
  return hotspot.hitArea(c.dx, c.dy) == null ? null : hotspot.kind;
}
