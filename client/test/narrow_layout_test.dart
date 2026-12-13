// Narrow phones, large text and the soft keyboard: panels, managers and
// fields keep their content visible (no overflow, no clipped words).
import 'package:budget_client/data/api_client.dart';
import 'package:budget_client/data/models.dart';
import 'package:budget_client/data/repositories.dart';
import 'package:budget_client/features/categories/categories_manager.dart';
import 'package:budget_client/features/events/solve_sheet.dart';
import 'package:budget_client/state/providers.dart';
import 'package:budget_client/widgets/frequency_picker.dart';
import 'package:budget_client/widgets/recurrence_interval_field.dart';
import 'package:budget_client/widgets/ui.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formula/plain_golden_support.dart' show testTheme;
import 'support/fake_categories.dart';
import 'variables/manager_support.dart' show pumpManager;

Finder _k(String key) => find.byKey(ValueKey(key));

/// A phone of [size] with [scale] text and a [keyboard] tall soft keyboard.
void _phone(
  WidgetTester tester,
  Size size, {
  double scale = 1,
  double keyboard = 0,
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

/// The text shows in full: one line, neither clipped nor ellipsized.
void _expectWhole(WidgetTester tester, Finder text) {
  final p = tester.renderObject<RenderParagraph>(text);
  expect(p.didExceedMaxLines, isFalse);
  expect(
    p.size.width,
    greaterThanOrEqualTo(p.getMaxIntrinsicWidth(double.infinity) - 0.5),
  );
}

Future<void> _host(
  WidgetTester tester,
  Future<void> Function(BuildContext context) open, {
  List<Override> overrides = const [],
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: overrides,
      child: MaterialApp(
        theme: testTheme,
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: TextButton(
                key: const ValueKey('open'),
                onPressed: () => open(context),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(_k('open'));
  await tester.pumpAndSettle();
}

class _Solver extends StreamRepository {
  _Solver() : super(ApiClient());

  @override
  Future<SolveResult> solve(String streamId, SolveRequest request) async =>
      SolveResult.fromJson({
        'status': 'incomplete',
        'solved': <String>[],
        'values': {'startDate': '2026-10-12', 'total': '1000', 'interval': 1},
        'needsMore': 1,
        'needsOneOf': ['endDate', 'amount', 'count'],
      });
}

void main() {
  testWidgets('a side panel ends above the keyboard (its footer shows)', (
    tester,
  ) async {
    _phone(tester, const Size(390, 844), keyboard: 336);
    late EdgeInsets inner;
    await _host(
      tester,
      (context) => showSidePanel<void>(
        context,
        builder: (context) {
          inner = MediaQuery.viewInsetsOf(context);
          return Column(
            children: [
              const Expanded(child: SizedBox()),
              TextButton(
                key: const ValueKey('footer'),
                onPressed: () {},
                child: const Text('Save'),
              ),
            ],
          );
        },
      ),
    );
    expect(tester.getRect(_k('footer')).bottom, lessThanOrEqualTo(844 - 336));
    // Not avoided twice (e.g. by a Scaffold inside).
    expect(inner.bottom, 0);
  });

  testWidgets('variables manager: large text, keyboard up: no overflow', (
    tester,
  ) async {
    _phone(tester, const Size(390, 844), scale: 2, keyboard: 336);
    await pumpManager(tester, width: 390, height: 844);
    expect(tester.takeException(), isNull);
    expect(_k('variables-table'), findsOneWidget);
  });

  testWidgets('categories manager and new category: large text, keyboard up', (
    tester,
  ) async {
    _phone(tester, const Size(360, 640), scale: 2, keyboard: 300);
    final cats = FakeCategoryRepository(null, ['Rent', 'Food', 'Car']);
    final overrides = [categoryRepositoryProvider.overrideWithValue(cats)];
    await _host(
      tester,
      (context) =>
          showCategoriesManager(context, streamId: 'acc', canEdit: true),
      overrides: overrides,
    );
    expect(tester.takeException(), isNull);
    expect(_k('categories-table'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await _host(
      tester,
      (context) => showCreateCategoryDialog(context, streamId: 'acc'),
      overrides: overrides,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('solve sheet: the rounding choice fits a narrow phone', (
    tester,
  ) async {
    _phone(tester, const Size(320, 2400), scale: 2);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [streamRepositoryProvider.overrideWithValue(_Solver())],
        child: MaterialApp(
          theme: testTheme,
          home: Scaffold(
            body: SolveSheet(
              streamId: 'acc',
              initial: SolveRequest(
                name: 'Planned event',
                direction: EventDirection.debit,
                unit: RecurrenceUnit.weeks,
                interval: 1,
                startDate: DateTime(2026, 10, 12),
                targetTotal: Decimal.parse('1000'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  Future<void> pumpInterval(WidgetTester tester) async {
    final c = TextEditingController(text: '2');
    addTearDown(c.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme,
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: RecurrenceIntervalField(
              keyPrefix: 'plan',
              controller: c,
              unit: RecurrenceUnit.months,
              onChanged: () {},
              onUnitChanged: (_) {},
              onClear: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  testWidgets('every N: a narrow row puts the whole unit on its own line', (
    tester,
  ) async {
    _phone(tester, const Size(320, 640), scale: 2);
    await pumpInterval(tester);
    _expectWhole(tester, _k('plan-unit-months'));
    expect(
      tester.getRect(_k('plan-unit')).top,
      greaterThan(tester.getRect(_k('plan-interval-plus')).bottom),
    );
  });

  testWidgets('every N: a wide row keeps "Every" and the unit inline', (
    tester,
  ) async {
    _phone(tester, const Size(800, 640));
    await pumpInterval(tester);
    expect(find.text('Every'), findsOneWidget);
    _expectWhole(tester, _k('plan-unit-months'));
    expect(
      tester.getCenter(_k('plan-unit')).dy,
      moreOrLessEquals(tester.getCenter(_k('plan-interval-plus')).dy, epsilon: 1),
    );
  });

  testWidgets('weekday chips: whole labels on a narrow phone, large text', (
    tester,
  ) async {
    _phone(tester, const Size(320, 640), scale: 2);
    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme,
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: DayChips(
              monthDays: false,
              selected: const {1, 3},
              onChanged: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    for (final (d, day) in [(1, 'Mon'), (3, 'Wed'), (7, 'Sun')]) {
      _expectWhole(tester, find.text(day));
      // Inside its chip.
      final chip = tester.getRect(_k('editor-day-$d'));
      final label = tester.getRect(find.text(day));
      expect(label.left, greaterThanOrEqualTo(chip.left));
      expect(label.right, lessThanOrEqualTo(chip.right));
    }
  });
}
