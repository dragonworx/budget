import 'package:budget_client/boot/page_stub.dart' as page;
import 'package:budget_client/features/timeline/date_range.dart';
import 'package:budget_client/state/app_prefs.dart';
import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:budget_client/widgets/date_range_preset_control.dart';

DateTime d(int y, int m, int day) => DateTime(y, m, day);

void main() {
  setUp(page.clearLocal);

  test('preset table for Thursday 26 Nov 2026', () {
    withClock(Clock.fixed(d(2026, 11, 26)), () {
      expect(DateRange.fromPreset(DateRangePreset.allTime), DateRange.allTime);
      expect(DateRange.allTime.start, isNull);
      expect(DateRange.allTime.end, isNull);

      final daily = DateRange.fromPreset(DateRangePreset.daily);
      expect(daily.start, d(2026, 11, 26));
      expect(daily.end, d(2026, 11, 26));
      expect(daily.preset, DateRangePreset.daily);
      expect(DateRange.forDay(d(2026, 11, 10)).preset, DateRangePreset.daily);

      final thisWeek = DateRange.fromPreset(DateRangePreset.thisWeek);
      expect(thisWeek.start, d(2026, 11, 23));
      expect(thisWeek.end, d(2026, 11, 29));
      expect(thisWeek.preset, DateRangePreset.thisWeek);

      final lastWeek = DateRange.fromPreset(DateRangePreset.lastWeek);
      expect(lastWeek.start, d(2026, 11, 16));
      expect(lastWeek.end, d(2026, 11, 22));

      final thisMonth = DateRange.fromPreset(DateRangePreset.thisMonth);
      expect(thisMonth.start, d(2026, 11, 1));
      expect(thisMonth.end, d(2026, 11, 30));

      final lastMonth = DateRange.fromPreset(DateRangePreset.lastMonth);
      expect(lastMonth.start, d(2026, 10, 1));
      expect(lastMonth.end, d(2026, 10, 31));

      final last3 = DateRange.fromPreset(DateRangePreset.lastThreeMonths);
      expect(last3.start, d(2026, 8, 1));
      expect(last3.end, d(2026, 10, 31));
    });
  });

  test('This week and Last week when today is Monday or Sunday', () {
    // Monday 23 Nov 2026.
    withClock(Clock.fixed(d(2026, 11, 23)), () {
      final w = DateRange.fromPreset(DateRangePreset.thisWeek);
      expect(w.start, d(2026, 11, 23));
      expect(w.end, d(2026, 11, 29));
      final last = DateRange.fromPreset(DateRangePreset.lastWeek);
      expect(last.start, d(2026, 11, 16));
      expect(last.end, d(2026, 11, 22));
    });
    // Sunday 29 Nov 2026.
    withClock(Clock.fixed(d(2026, 11, 29)), () {
      final w = DateRange.fromPreset(DateRangePreset.thisWeek);
      expect(w.start, d(2026, 11, 23));
      expect(w.end, d(2026, 11, 29));
      final last = DateRange.fromPreset(DateRangePreset.lastWeek);
      expect(last.start, d(2026, 11, 16));
      expect(last.end, d(2026, 11, 22));
    });
  });

  test('month ends: 28/29 Feb, 31 Jan, 31 Oct', () {
    withClock(Clock.fixed(d(2026, 3, 10)), () {
      final last = DateRange.fromPreset(DateRangePreset.lastMonth);
      expect(last.start, d(2026, 2, 1));
      expect(last.end, d(2026, 2, 28));
    });
    withClock(Clock.fixed(d(2028, 3, 10)), () {
      final last = DateRange.fromPreset(DateRangePreset.lastMonth);
      expect(last.start, d(2028, 2, 1));
      expect(last.end, d(2028, 2, 29));
    });
    withClock(Clock.fixed(d(2026, 2, 10)), () {
      final last = DateRange.fromPreset(DateRangePreset.lastMonth);
      expect(last.start, d(2026, 1, 1));
      expect(last.end, d(2026, 1, 31));
    });
    withClock(Clock.fixed(d(2026, 11, 26)), () {
      final last = DateRange.fromPreset(DateRangePreset.lastMonth);
      expect(last.end, d(2026, 10, 31));
    });
  });

  test('Last three months from 1 Jan and from 1 Mar in a leap year', () {
    withClock(Clock.fixed(d(2027, 1, 1)), () {
      final r = DateRange.fromPreset(DateRangePreset.lastThreeMonths);
      expect(r.start, d(2026, 10, 1));
      expect(r.end, d(2026, 12, 31));
    });
    withClock(Clock.fixed(d(2028, 3, 1)), () {
      final r = DateRange.fromPreset(DateRangePreset.lastThreeMonths);
      expect(r.start, d(2027, 12, 1));
      expect(r.end, d(2028, 2, 29));
    });
  });

  test('fromDates reports thisMonth when exact, custom when a day off', () {
    withClock(Clock.fixed(d(2026, 11, 26)), () {
      final exact = DateRange.fromDates(d(2026, 11, 1), d(2026, 11, 30));
      expect(exact.preset, DateRangePreset.thisMonth);
      final off = DateRange.fromDates(d(2026, 11, 1), d(2026, 11, 29));
      expect(off.preset, DateRangePreset.custom);
      expect(off.start, d(2026, 11, 1));
      expect(off.end, d(2026, 11, 29));
      // Unordered edges are ordered.
      final swapped = DateRange.fromDates(d(2026, 11, 30), d(2026, 11, 1));
      expect(swapped.preset, DateRangePreset.thisMonth);

      final today = DateRange.fromDates(d(2026, 11, 26), d(2026, 11, 26));
      expect(today.preset, DateRangePreset.daily);
      expect(today.start, d(2026, 11, 26));
      final other = DateRange.fromDates(d(2026, 11, 10), d(2026, 11, 10));
      expect(other.preset, DateRangePreset.daily);
      expect(other.start, d(2026, 11, 10));
    });
  });

  test('persistence: the picked preset is remembered and worked out again', () {
    withClock(Clock.fixed(d(2026, 11, 26)), () {
      saveDateRangePreset(DateRangePreset.thisMonth);
      expect(appPrefs.getString(PrefKeys.dateRangePreset), 'thisMonth');
    });
    withClock(Clock.fixed(d(2026, 12, 5)), () {
      final r = loadDateRange();
      expect(r.preset, DateRangePreset.thisMonth);
      expect(r.start, d(2026, 12, 1));
      expect(r.end, d(2026, 12, 31));
    });

    saveDateRangePreset(DateRangePreset.allTime);
    expect(loadDateRange(), DateRange.allTime);
  });

  test('persistence: Daily reopens on today, whatever day was shown', () {
    withClock(Clock.fixed(d(2026, 11, 26)), () {
      saveDateRangePreset(DateRangePreset.daily);
      expect(appPrefs.getString(PrefKeys.dateRangePreset), 'daily');
    });
    withClock(Clock.fixed(d(2026, 12, 5)), () {
      expect(loadDateRange(), DateRange.forDay(d(2026, 12, 5)));
    });
  });

  test('persistence: Custom is never remembered; an old one is All time', () {
    expect(
      () => saveDateRangePreset(DateRangePreset.custom),
      throwsArgumentError,
    );
    // Stored by an earlier version (with its dates), or unreadable.
    appPrefs.setString(PrefKeys.dateRangePreset, 'custom');
    appPrefs.setString('timeline.dateRangeCustomFrom', '2026-09-03');
    appPrefs.setString('timeline.dateRangeCustomTo', '2026-09-10');
    expect(loadDateRange(), DateRange.allTime);
    appPrefs.setString(PrefKeys.dateRangePreset, 'someday');
    expect(loadDateRange(), DateRange.allTime);
    appPrefs.remove(PrefKeys.dateRangePreset);
    expect(loadDateRange(), DateRange.allTime);
  });

  testWidgets('a menu pick goes to onPicked; the Daily arrows to onChanged', (
    tester,
  ) async {
    await withClock(Clock.fixed(d(2026, 11, 26)), () async {
      DateRange range = DateRange.allTime;
      final picked = <DateRange>[];
      final changed = <DateRange>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => DateRangePresetControl(
                range: range,
                onChanged: (r) => setState(() {
                  changed.add(r);
                  range = r;
                }),
                onPicked: (r) => setState(() {
                  picked.add(r);
                  range = r;
                }),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('date-range-preset')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Daily').last);
      await tester.pumpAndSettle();
      expect(picked, [DateRange.forDay(d(2026, 11, 26))]);
      expect(changed, isEmpty);

      await tester.tap(find.byKey(const ValueKey('date-range-prev-day')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('date-range-today')));
      await tester.pumpAndSettle();
      expect(changed, [
        DateRange.forDay(d(2026, 11, 25)),
        DateRange.forDay(d(2026, 11, 26)),
      ]);
      expect(picked, hasLength(1));
    });
  });

  testWidgets(
    'the dropdown lists the named presets, including Daily, not Custom',
    (tester) async {
      DateRange current = DateRange.allTime;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => DateRangePresetControl(
                range: current,
                onChanged: (r) => setState(() => current = r),
              ),
            ),
          ),
        ),
      );
      expect(find.text('All time'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('date-range-preset')));
      await tester.pumpAndSettle();
      for (final p in DateRangePreset.menu) {
        expect(find.text(p.label), findsWidgets);
      }
      expect(find.text('Custom'), findsNothing);
      await tester.tap(find.text('Last month').last);
      await tester.pumpAndSettle();
      expect(current.preset, DateRangePreset.lastMonth);
    },
  );

  testWidgets(
    'the menu stays inside the viewport when opened at the bottom of a 320×568 screen',
    (tester) async {
      const size = Size(320, 568);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomRight,
              child: DateRangePresetControl(
                range: DateRange.allTime,
                onChanged: _ignore,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('date-range-preset')));
      await tester.pumpAndSettle();
      final panel = find.byKey(const ValueKey('app-menu-panel'));
      expect(panel, findsOneWidget);
      final r = tester.getRect(panel);
      expect(r.left, greaterThanOrEqualTo(8 - 0.5));
      expect(r.top, greaterThanOrEqualTo(8 - 0.5));
      expect(r.right, lessThanOrEqualTo(size.width - 8 + 0.5));
      expect(r.bottom, lessThanOrEqualTo(size.height - 8 + 0.5));
      final anchor = tester.getRect(
        find.byKey(const ValueKey('date-range-preset')),
      );
      expect(r.bottom, lessThanOrEqualTo(anchor.top + 0.5));
    },
  );

  testWidgets('Daily shows the date and prev/next/Today navigate', (
    tester,
  ) async {
    late DateRange current;
    await withClock(Clock.fixed(d(2026, 11, 26)), () async {
      current = DateRange.fromPreset(DateRangePreset.daily);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => DateRangePresetControl(
                range: current,
                onChanged: (r) => setState(() => current = r),
              ),
            ),
          ),
        ),
      );
      expect(find.text('Daily'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('date-range-daily-date')),
        findsOneWidget,
      );
      expect(find.text('Today · Thu 26 Nov 2026'), findsOneWidget);
      // Already today: the Today button is present but disabled.
      final todayBtn = tester.widget<TextButton>(
        find.byKey(const ValueKey('date-range-today')),
      );
      expect(todayBtn.onPressed, isNull);

      await tester.tap(find.byKey(const ValueKey('date-range-prev-day')));
      await tester.pumpAndSettle();
      expect(current, DateRange.forDay(d(2026, 11, 25)));
      expect(find.text('Wed 25 Nov 2026'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('date-range-today')));
      await tester.pumpAndSettle();
      expect(current, DateRange.fromPreset(DateRangePreset.daily));
      expect(find.text('Today · Thu 26 Nov 2026'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('date-range-next-day')));
      await tester.pumpAndSettle();
      expect(current, DateRange.forDay(d(2026, 11, 27)));
      expect(find.text('Fri 27 Nov 2026'), findsOneWidget);
    });
  });

  testWidgets('Daily date stays visible at 320px', (tester) async {
    const size = Size(320, 568);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await withClock(Clock.fixed(d(2026, 11, 26)), () async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DateRangePresetControl(
              range: DateRange.fromPreset(DateRangePreset.daily),
              onChanged: _ignore,
            ),
          ),
        ),
      );
      final date = tester.getRect(
        find.byKey(const ValueKey('date-range-daily-date')),
      );
      expect(find.text('Today · Thu 26 Nov 2026'), findsOneWidget);
      expect(date.left, greaterThanOrEqualTo(-0.5));
      expect(date.right, lessThanOrEqualTo(320.5));
      expect(tester.takeException(), isNull);
    });
  });
}

void _ignore(DateRange _) {}
