// Footer date popup: the pinned day line shows that day's money in (green)
// and out (red) and its closing balance (green / red by the strict alert
// rule), with + and ✂ still working.
import 'package:budget_client/data/models.dart';
import 'package:budget_client/features/timeline/balance_chart.dart';
import 'package:budget_client/theme/app_theme.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final _start = DateTime(2026, 10, 1);
const _days = 30.0;
const _size = Size(1000, 500);

BudgetEvent _t(String id, {bool enabled = true}) => BudgetEvent(
  id: id,
  streamId: 'a',
  name: id,
  direction: EventDirection.debit,
  amount: Decimal.fromInt(10),
  startDate: _start,
  recurrenceMode: RecurrenceMode.every,
  interval: 1,
  unit: RecurrenceUnit.weeks,
  endMode: EndMode.never,
  enabled: enabled,
);

Occurrence _o(String id, int day, int delta, {bool skipped = false}) =>
    Occurrence(
      eventId: id,
      date: DateTime(2026, 10, day),
      signedDelta: Decimal.fromInt(delta),
      skipped: skipped,
    );

Future<List<DateTime>> _pump(
  WidgetTester tester, {
  required int balanceOn5th,
  double threshold = 0,
  Size size = _size,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = 0.75;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  addTearDown(tester.view.reset);
  final created = <DateTime>[];
  final points = [
    for (var i = 0; i < 60; i++)
      BalancePoint(
        date: _start.add(Duration(days: i)),
        closingBalance: Decimal.fromInt(i == 4 ? balanceOn5th : 500),
      ),
  ];
  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SizedBox.fromSize(
          size: size,
          child: BalanceChart(
            series: BalanceSeries(
              points: points,
              occurrences: [
                _o('pay', 5, 2400),
                _o('gift', 5, 50),
                // A once-off override arrives as the occurrence's delta.
                _o('rent', 5, -400),
                _o('coffee', 5, -6),
                _o('skipped', 5, -1000, skipped: true),
                _o('off', 5, -77),
                _o('rent', 12, -180),
              ],
            ),
            events: {
              for (final id in ['pay', 'gift', 'rent', 'coffee', 'skipped'])
                id: _t(id),
              'off': _t('off', enabled: false),
            },
            seedDate: _start,
            lossThreshold: threshold,
            viewStart: _start,
            visibleDays: _days,
            onViewportChanged: (_, _) {},
            onCreateOnDay: created.add,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return created;
}

ChartLayout get _layout => ChartLayout.of(_size, _days);
double _x(int dayIndex) =>
    _layout.plot.left + (dayIndex + 0.5) / _days * _layout.plot.width;

String _plain(WidgetTester tester, String key) =>
    tester.widget<Text>(find.byKey(ValueKey(key))).textSpan!.toPlainText();

Color? _colorOf(WidgetTester tester, String key, String part) {
  Color? found;
  tester.widget<Text>(find.byKey(ValueKey(key))).textSpan!.visitChildren((s) {
    if (s is TextSpan && s.text == part) found = s.style?.color;
    return true;
  });
  return found;
}

void main() {
  testWidgets('pinned day shows gains, losses and balance; + still adds', (
    tester,
  ) async {
    for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
      final created = await _pump(tester, balanceOn5th: 2994);
      await tester.tapAt(Offset(_x(4), _layout.axis.center.dy), kind: kind);
      await tester.pump(const Duration(seconds: 1));
      expect(created, isEmpty, reason: 'a tap never creates');
      // Skipped and disabled occurrences don't count.
      expect(_plain(tester, 'pick-day-totals'), '+\$2,450  ·  −\$406');
      expect(
        _colorOf(tester, 'pick-day-totals', '+\$2,450'),
        AppTheme.creditColor,
      );
      expect(
        _colorOf(tester, 'pick-day-totals', '−\$406'),
        AppTheme.debitColor,
      );
      expect(_plain(tester, 'pick-day-balance'), 'Balance end of day: \$2,994');
      expect(
        _colorOf(tester, 'pick-day-balance', '\$2,994'),
        AppTheme.creditColor,
      );
      await tester.tap(find.byKey(const ValueKey('pick-add')), kind: kind);
      await tester.pump();
      expect(created, [DateTime(2026, 10, 5)]);
    }
  });

  testWidgets('balance colour uses the strict < alert rule', (tester) async {
    Future<Color?> colour(int balance, double threshold) async {
      await _pump(tester, balanceOn5th: balance, threshold: threshold);
      await tester.tapAt(Offset(_x(4), _layout.axis.center.dy));
      await tester.pump();
      final text = _plain(tester, 'pick-day-balance').split(': ').last;
      return _colorOf(tester, 'pick-day-balance', text);
    }

    expect(await colour(0, 0), AppTheme.creditColor, reason: 'equal is fine');
    expect(await colour(-1, 0), AppTheme.debitColor);
    expect(await colour(100, 100), AppTheme.creditColor);
    expect(await colour(99, 100), AppTheme.debitColor);
  });

  testWidgets('a quiet day shows zero totals (faint)', (tester) async {
    await _pump(tester, balanceOn5th: 10);
    await tester.tapAt(Offset(_x(8), _layout.axis.center.dy));
    await tester.pump();
    expect(_plain(tester, 'pick-day-totals'), '+\$0  ·  −\$0');
    expect(_colorOf(tester, 'pick-day-totals', '+\$0'), AppTheme.textFaint);
    expect(_plain(tester, 'pick-day-balance'), 'Balance end of day: \$500');
  });

  testWidgets('totals show from touch-down and update live while dragging', (
    tester,
  ) async {
    for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
      final created = await _pump(tester, balanceOn5th: 2994);
      final y = _layout.axis.center.dy;
      final g = await tester.startGesture(Offset(_x(4), y), kind: kind);
      await tester.pump();
      // Finger still down: the date, the day's totals and balance.
      expect(find.byKey(const ValueKey('pick-bubble')), findsOneWidget);
      expect(_plain(tester, 'pick-day-totals'), '+\$2,450  ·  −\$406');
      expect(_plain(tester, 'pick-day-balance'), 'Balance end of day: \$2,994');
      expect(find.byKey(const ValueKey('pick-close')), findsNothing);
      // The day's + is there from the press on (it acts once released).
      expect(find.byKey(const ValueKey('pick-add')), findsOneWidget);
      // Drag onto a quiet day, then onto the 12th (−$180): updates live.
      await g.moveTo(Offset(_x(8), y));
      await tester.pump();
      expect(_plain(tester, 'pick-day-totals'), '+\$0  ·  −\$0');
      expect(_plain(tester, 'pick-day-balance'), 'Balance end of day: \$500');
      await g.moveTo(Offset(_x(11), y));
      await tester.pump();
      expect(_plain(tester, 'pick-day-totals'), '+\$0  ·  −\$180');
      await g.up();
      await tester.pump();
      // Released: still there, now with + / close; nothing created.
      expect(_plain(tester, 'pick-day-totals'), '+\$0  ·  −\$180');
      expect(find.byKey(const ValueKey('pick-add')), findsOneWidget);
      expect(created, isEmpty);
    }
  });

  testWidgets('dragging up, however far, keeps the totals and the +', (
    tester,
  ) async {
    final created = await _pump(tester, balanceOn5th: 2994);
    final x = _x(4);
    final g = await tester.startGesture(
      Offset(x, _layout.axis.center.dy),
      kind: PointerDeviceKind.touch,
    );
    await tester.pump();
    await g.moveTo(Offset(x, _layout.axis.top - 30));
    await tester.pump();
    expect(find.byKey(const ValueKey('pick-trim')), findsNothing);
    expect(find.byKey(const ValueKey('pick-add')), findsOneWidget);
    expect(_plain(tester, 'pick-day-totals'), '+\$2,450  ·  −\$406');
    expect(_plain(tester, 'pick-day-balance'), 'Balance end of day: \$2,994');
    // Far up the screen: no cancel state; totals and + stay.
    await g.moveTo(Offset(x, _layout.plot.top + 2));
    await tester.pump();
    expect(find.text('Release to cancel'), findsNothing);
    expect(_plain(tester, 'pick-day-totals'), '+\$2,450  ·  −\$406');
    expect(find.byKey(const ValueKey('pick-add')), findsOneWidget);
    await g.up();
    await tester.pump();
    expect(find.byKey(const ValueKey('pick-day-totals')), findsOneWidget);
    expect(find.byKey(const ValueKey('pick-trim-action')), findsNothing);
    expect(created, isEmpty, reason: 'release never creates');
    await tester.tap(find.byKey(const ValueKey('pick-add')));
    await tester.pump();
    expect(created.single.day, 5);
  });

  testWidgets(
    'closing-balance amount is 2× labelSmall; other bubble text is unchanged',
    (tester) async {
      await _pump(tester, balanceOn5th: 2994);
      await tester.tapAt(Offset(_x(4), _layout.axis.center.dy));
      await tester.pump();
      final theme = Theme.of(
        tester.element(find.byKey(const ValueKey('pick-bubble'))),
      );
      final small = theme.textTheme.labelSmall!.fontSize!;
      final title = theme.textTheme.titleSmall?.fontSize;
      expect(small * 2, dayBalanceAmountFontSize(theme.textTheme.labelSmall!));

      final balance =
          tester
                  .widget<Text>(find.byKey(const ValueKey('pick-day-balance')))
                  .textSpan!
              as TextSpan;
      expect(balance.text, 'Balance end of day: ');
      expect(balance.style?.fontSize ?? small, small);
      double? amountSize;
      balance.visitChildren((s) {
        if (s is TextSpan && s.text == '\$2,994') {
          amountSize = s.style?.fontSize;
        }
        return true;
      });
      expect(amountSize, small * 2);

      final date = tester.widget<Text>(find.byKey(const ValueKey('pick-date')));
      expect(date.style?.fontSize ?? title, title);
      final totals = tester
          .widget<Text>(find.byKey(const ValueKey('pick-day-totals')))
          .textSpan!;
      expect(totals.style?.fontSize ?? small, small);

      final bubble = tester.getRect(find.byKey(const ValueKey('pick-bubble')));
      expect(bubble.left, greaterThanOrEqualTo(-0.5));
      expect(bubble.top, greaterThanOrEqualTo(-0.5));
      expect(bubble.right, lessThanOrEqualTo(_size.width + 0.5));
      expect(bubble.bottom, lessThanOrEqualTo(_size.height + 0.5));
    },
  );

  testWidgets('the pick bubble stays on screen at 320px and in landscape', (
    tester,
  ) async {
    for (final size in const [Size(320, 568), Size(568, 320)]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final layout = ChartLayout.of(size, _days);
      final created = await _pump(tester, balanceOn5th: 1234567, size: size);
      final x = layout.plot.left + (4 + 0.5) / _days * layout.plot.width;
      await tester.tapAt(Offset(x, layout.axis.center.dy));
      await tester.pump();
      expect(created, isEmpty, reason: 'a tap never creates');
      expect(find.byKey(const ValueKey('pick-bubble')), findsOneWidget);
      final bubble = tester.getRect(find.byKey(const ValueKey('pick-bubble')));
      expect(bubble.left, greaterThanOrEqualTo(-0.5), reason: '$size');
      expect(bubble.top, greaterThanOrEqualTo(-0.5), reason: '$size');
      expect(
        bubble.right,
        lessThanOrEqualTo(size.width + 0.5),
        reason: '$size',
      );
      expect(
        bubble.bottom,
        lessThanOrEqualTo(size.height + 0.5),
        reason: '$size',
      );
      expect(
        _plain(tester, 'pick-day-balance'),
        contains('Balance end of day:'),
      );
    }
  });
}
