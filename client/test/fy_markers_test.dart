import 'package:budget_client/data/models.dart';
import 'package:budget_client/features/timeline/balance_chart.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final _july = DateTime(2026, 7, 1);

BalanceSeries _series() => BalanceSeries(
  points: [
    for (var i = 0; i < 400; i++)
      BalancePoint(
        date: DateTime(2026, 4, 1).add(Duration(days: i)),
        closingBalance: Decimal.fromInt(500 + i),
      ),
  ],
  occurrences: const [],
);

Future<List<(String, String, Rect)>> _paint(
  WidgetTester tester, {
  required Size size,
  required DateTime viewStart,
  required double days,
}) async {
  final labels = <(String, String, Rect)>[];
  debugAxisLabel = (row, text, rect) => labels.add((row, text, rect));
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SizedBox.fromSize(
          size: size,
          child: BalanceChart(
            series: _series(),
            seedDate: DateTime(2026, 4, 1),
            viewStart: viewStart,
            visibleDays: days,
            onViewportChanged: (_, _) {},
            onCreateOnDay: (_) {},
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  debugAxisLabel = null;
  return labels;
}

void main() {
  tearDown(() => debugAxisLabel = null);

  testWidgets('1 July shows End FY26 on the left and FY27 on the right, '
      'with Q1 in the quarter row', (tester) async {
    addTearDown(tester.view.reset);
    // A year-wide view centred so 1 July 2026 sits mid-plot.
    const size = Size(800, 600);
    final start = DateTime(2026, 4, 1);
    const days = 365.0;
    final labels = await _paint(
      tester,
      size: size,
      viewStart: start,
      days: days,
    );
    final layout = ChartLayout.of(size, days);
    final x = layout.xOf(_july, start, days);
    final fy = [
      for (final (row, text, rect) in labels)
        if (row == 'FY') (text, rect),
    ];
    expect(fy.map((e) => e.$1), containsAll(['End FY26', 'FY27']));
    final end = fy.firstWhere((e) => e.$1 == 'End FY26').$2;
    final startLbl = fy.firstWhere((e) => e.$1 == 'FY27').$2;
    expect(end.right, lessThanOrEqualTo(x + 0.5));
    expect(startLbl.left, greaterThanOrEqualTo(x - 0.5));
    expect(end.bottom, lessThanOrEqualTo(layout.fyBand.bottom + 0.5));
    expect(startLbl.top, greaterThanOrEqualTo(layout.fyBand.top - 0.5));

    final q1 = [
      for (final (row, text, rect) in labels)
        if (row == 'Qtr' && text == 'Q1') rect,
    ];
    expect(q1, isNotEmpty);
    final q1Rect = q1.first;
    expect(q1Rect.top, greaterThanOrEqualTo(layout.quarterBand.top - 0.5));
    expect(q1Rect.bottom, lessThanOrEqualTo(layout.quarterBand.bottom + 0.5));
    // Q1 is centred in Jul–Sep, so it sits in a different row than the
    // FY split labels and must not overlap them.
    expect(q1Rect.top, greaterThanOrEqualTo(end.bottom - 0.5));
    expect(q1Rect.top, greaterThanOrEqualTo(startLbl.bottom - 0.5));
  });

  testWidgets('FY and quarter labels stay in their rows at 320px and in '
      'landscape around a 1 July boundary', (tester) async {
    addTearDown(tester.view.reset);
    for (final size in const [Size(320, 600), Size(390, 320), Size(844, 390)]) {
      const days = 365.0;
      final start = DateTime(2026, 4, 1);
      final labels = await _paint(
        tester,
        size: size,
        viewStart: start,
        days: days,
      );
      final layout = ChartLayout.of(size, days);
      expect(layout.fyBand.top, layout.yearBand.bottom);
      expect(layout.quarterBand.top, layout.fyBand.bottom);
      expect(layout.monthBand.top, layout.quarterBand.bottom);
      expect(layout.plot.height, greaterThan(80));
      final nameW = size.width < 600 ? 38.0 : 44.0;
      for (final (row, text, rect) in labels) {
        if (row != 'FY' && row != 'Qtr') continue;
        final band = row == 'FY' ? layout.fyBand : layout.quarterBand;
        final ctx =
            '$row "$text" $rect in $band at ${size.width}x${size.height}';
        expect(rect.top, greaterThanOrEqualTo(band.top - 0.5), reason: ctx);
        expect(rect.bottom, lessThanOrEqualTo(band.bottom + 0.5), reason: ctx);
        expect(
          rect.left,
          greaterThanOrEqualTo(band.left + nameW - 0.5),
          reason: '$ctx (under the row name)',
        );
        expect(rect.right, lessThanOrEqualTo(band.right + 0.5), reason: ctx);
      }
      expect(
        labels.any((e) => e.$1 == 'FY' && e.$2 == 'FY27'),
        isTrue,
        reason: 'FY27 missing at ${size.width}x${size.height}',
      );
      expect(
        labels.any((e) => e.$1 == 'Qtr' && e.$2 == 'Q1'),
        isTrue,
        reason: 'Q1 missing at ${size.width}x${size.height}',
      );
    }
  });

  testWidgets('quarter labels hide when a quarter is too narrow, and FY '
      'labels hide when a year is too narrow', (tester) async {
    addTearDown(tester.view.reset);
    // ~35-year zoom on a phone: quarters are a few pixels, FYs ~9px.
    const size = Size(320, 600);
    const days = 12785.0;
    final start = DateTime(2020, 1, 1);
    final labels = await _paint(
      tester,
      size: size,
      viewStart: start,
      days: days,
    );
    expect([
      for (final (row, text, _) in labels)
        if (row == 'Qtr') text,
    ], isEmpty);
    // FY labels need ~30px for "FY27"; at this zoom they should also hide.
    final fyTexts = [
      for (final (row, text, _) in labels)
        if (row == 'FY') text,
    ];
    expect(fyTexts, isEmpty);
  });

  testWidgets('a 1 July marker tight on the left edge drops End FYxx', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    const size = Size(390, 600);
    const days = 365.0;
    // Start just before 1 July so the marker sits close to the name chip.
    final start = DateTime(2026, 6, 28);
    final labels = await _paint(
      tester,
      size: size,
      viewStart: start,
      days: days,
    );
    final fy = [
      for (final (row, text, _) in labels)
        if (row == 'FY') text,
    ];
    expect(fy, isNot(contains('End FY26')));
    expect(fy, contains('FY27'));
  });
}
