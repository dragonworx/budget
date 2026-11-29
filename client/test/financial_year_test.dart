import 'package:budget_client/features/timeline/chart_geometry.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Australian financial year date math', () {
    test('FY is numbered by the calendar year in which it ends', () {
      expect(financialYearOf(DateTime(2026, 6, 30)), 2026);
      expect(financialYearOf(DateTime(2026, 7, 1)), 2027);
      expect(financialYearOf(DateTime(2026, 12, 31)), 2027);
      expect(financialYearOf(DateTime(2027, 1, 1)), 2027);
      expect(financialYearOf(DateTime(2027, 6, 30)), 2027);
      expect(financialYearOf(DateTime(2027, 7, 1)), 2028);
    });

    test('FY27 runs from 1 Jul 2026 to 30 Jun 2027', () {
      expect(financialYearStart(2027), DateTime(2026, 7, 1));
      expect(startOfFinancialYear(DateTime(2026, 7, 1)), DateTime(2026, 7, 1));
      expect(startOfFinancialYear(DateTime(2027, 6, 30)), DateTime(2026, 7, 1));
      expect(startOfFinancialYear(DateTime(2026, 6, 30)), DateTime(2025, 7, 1));
      expect(financialYearStart(2026), DateTime(2025, 7, 1));
      expect(financialYearStart(2000), DateTime(1999, 7, 1));
    });

    test('quarters are Q1 Jul–Sep, Q2 Oct–Dec, Q3 Jan–Mar, Q4 Apr–Jun', () {
      expect(financialQuarterOf(DateTime(2026, 7, 1)), 1);
      expect(financialQuarterOf(DateTime(2026, 9, 30)), 1);
      expect(financialQuarterOf(DateTime(2026, 10, 1)), 2);
      expect(financialQuarterOf(DateTime(2026, 12, 31)), 2);
      expect(financialQuarterOf(DateTime(2027, 1, 1)), 3);
      expect(financialQuarterOf(DateTime(2027, 3, 31)), 3);
      expect(financialQuarterOf(DateTime(2027, 4, 1)), 4);
      expect(financialQuarterOf(DateTime(2027, 6, 30)), 4);
    });

    test('quarter starts land on 1 Jul, 1 Oct, 1 Jan and 1 Apr', () {
      expect(
        startOfFinancialQuarter(DateTime(2026, 8, 15)),
        DateTime(2026, 7, 1),
      );
      expect(
        startOfFinancialQuarter(DateTime(2026, 11, 2)),
        DateTime(2026, 10, 1),
      );
      expect(
        startOfFinancialQuarter(DateTime(2027, 2, 28)),
        DateTime(2027, 1, 1),
      );
      expect(
        startOfFinancialQuarter(DateTime(2027, 6, 1)),
        DateTime(2027, 4, 1),
      );
    });
  });

  group('FY and quarter labels', () {
    test('FY labels use a two-digit year across century boundaries', () {
      expect(financialYearLabel(2026), 'FY26');
      expect(financialYearLabel(2027), 'FY27');
      expect(financialYearLabel(1999), 'FY99');
      expect(financialYearLabel(2000), 'FY00');
      expect(financialYearEndLabel(2026), 'End FY26');
      expect(financialYearEndLabel(1999), 'End FY99');
    });

    test(
      '1 July boundary labels are End FYxx on the left and FYyy on the right',
      () {
        // 1 Jul 2026: End FY26 | FY27
        const measure = _fixedMeasure;
        final both = fyBoundaryLabels(
          startingFy: 2027,
          leftSpace: 80,
          rightSpace: 80,
          measure: measure,
        );
        expect(both.left, 'End FY26');
        expect(both.right, 'FY27');

        final tightLeft = fyBoundaryLabels(
          startingFy: 2027,
          leftSpace: 20,
          rightSpace: 80,
          measure: measure,
        );
        expect(tightLeft.left, '');
        expect(tightLeft.right, 'FY27');

        final tightRight = fyBoundaryLabels(
          startingFy: 2027,
          leftSpace: 80,
          rightSpace: 10,
          measure: measure,
        );
        expect(tightRight.left, 'End FY26');
        expect(tightRight.right, '');

        final neither = fyBoundaryLabels(
          startingFy: 2028,
          leftSpace: 8,
          rightSpace: 8,
          measure: measure,
        );
        expect(neither.left, '');
        expect(neither.right, '');
      },
    );

    test('quarter labels hide when the band is too narrow', () {
      expect(financialQuarterLabel(1, 80), 'Q1');
      expect(financialQuarterLabel(4, 30), 'Q4');
      expect(financialQuarterLabel(2, 10), '');
      expect(financialQuarterLabel(0, 80), '');
      expect(financialQuarterLabel(5, 80), '');
      expect(financialQuarterLabel(1, 20, measure: (t) => t.length * 20.0), '');
      expect(
        financialQuarterLabel(3, 40, measure: (t) => t.length * 8.0),
        'Q3',
      );
    });
  });

  group('FY and quarter segments', () {
    test('segments follow Australian FY and quarter boundaries', () {
      final years = financialYearSegments(
        DateTime(2026, 6, 15),
        DateTime(2027, 8, 1),
      );
      expect(years.map((s) => s.start).toList(), [
        DateTime(2025, 7, 1),
        DateTime(2026, 7, 1),
        DateTime(2027, 7, 1),
      ]);
      expect(years.map((s) => s.end).toList(), [
        DateTime(2026, 7, 1),
        DateTime(2027, 7, 1),
        DateTime(2028, 7, 1),
      ]);
      expect(years.every((s) => s.lane == AxisLane.financialYear), isTrue);
      // FY26 (even) then FY27 (odd) then FY28 (even): 0, 1, 0
      expect(years.map((s) => s.colorIndex).toList(), [0, 1, 0]);
      expect(financialYearOf(years[1].start), 2027);

      final quarters = financialQuarterSegments(
        DateTime(2026, 8, 1),
        DateTime(2027, 5, 1),
      );
      expect(quarters.map((s) => s.start).toList(), [
        DateTime(2026, 7, 1),
        DateTime(2026, 10, 1),
        DateTime(2027, 1, 1),
        DateTime(2027, 4, 1),
      ]);
      expect(quarters.map((s) => s.colorIndex).toList(), [1, 2, 3, 4]);
      expect(quarters.every((s) => s.lane == AxisLane.quarter), isTrue);
    });

    test('empty or inverted ranges produce no segments', () {
      final d = DateTime(2026, 7, 1);
      expect(financialYearSegments(d, d), isEmpty);
      expect(financialYearSegments(d, DateTime(2026, 6, 1)), isEmpty);
      expect(financialQuarterSegments(d, d), isEmpty);
    });

    test(
      'neighbouring FY colours alternate and quarter colours cycle Q1–Q4',
      () {
        final years = financialYearSegments(
          DateTime(2024, 7, 1),
          DateTime(2028, 7, 1),
        );
        expect(years.map((s) => financialYearOf(s.start)).toList(), [
          2025,
          2026,
          2027,
          2028,
        ]);
        final colours = years.map((s) => s.colorIndex).toList();
        for (var i = 1; i < colours.length; i++) {
          expect(colours[i], isNot(colours[i - 1]));
        }

        final quarters = financialQuarterSegments(
          DateTime(2026, 7, 1),
          DateTime(2028, 7, 1),
        );
        expect(quarters.map((s) => s.colorIndex).toList(), [
          1,
          2,
          3,
          4,
          1,
          2,
          3,
          4,
        ]);
      },
    );
  });
}

/// Rough character width used only to test the fit/hide rules.
double _fixedMeasure(String text) => text.length * 7.0;
