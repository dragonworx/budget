import 'package:budget_client/data/models.dart';
import 'package:budget_client/features/timeline/balance_chart.dart';
import 'package:budget_client/features/timeline/chart_geometry.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('pan inertia math', () {
    test('ease-out cubic starts at 0 and finishes at 1', () {
      expect(panInertiaEase(0), 0);
      expect(panInertiaEase(1), 1);
      expect(panInertiaEase(-1), 0);
      expect(panInertiaEase(2), 1);
      // Faster at the start than at the end.
      expect(panInertiaEase(0.25), greaterThan(0.25));
      expect(
        panInertiaEase(0.75) - panInertiaEase(0.5),
        lessThan(panInertiaEase(0.5) - panInertiaEase(0.25)),
      );
    });

    test('displacement lasts exactly 2s and then stops', () {
      const v = 300.0;
      const d = 2.0;
      expect(panInertiaDisplacement(velocity: v, t: 0, duration: d), 0);
      final atEnd = panInertiaDisplacement(velocity: v, t: d, duration: d);
      expect(atEnd, closeTo(v * d / 3, 1e-9));
      expect(panInertiaDisplacement(velocity: v, t: d + 1, duration: d), atEnd);
      expect(
        panInertiaDisplacement(velocity: v, t: d + 10, duration: d),
        atEnd,
      );
      // Initial speed matches the release velocity: s(dt)/dt → v as dt → 0.
      const dt = 1e-4;
      final initial =
          panInertiaDisplacement(velocity: v, t: dt, duration: d) / dt;
      expect(initial, closeTo(v, 0.5));
      expect(panInertiaDisplacement(velocity: 0, t: 0.5, duration: d), 0);
      expect(panInertiaDisplacement(velocity: -v, t: d, duration: d), -atEnd);
    });

    test('slow axes are zeroed so they do not drift', () {
      expect(panInertiaVelocityPx(const Offset(100, 0)), Offset.zero);
      expect(panInertiaVelocityPx(const Offset(0, -100)), Offset.zero);
      final flick = panInertiaVelocityPx(const Offset(400, 20));
      expect(flick.dx, 400);
      expect(flick.dy, 0);
      final both = panInertiaVelocityPx(const Offset(-250, 250));
      expect(both.dx, -250);
      expect(both.dy, 250);
    });

    test('release velocity uses the last 80ms of samples', () {
      const t0 = Duration.zero;
      const t80 = Duration(milliseconds: 80);
      const t200 = Duration(milliseconds: 200);
      // An early slow segment, then a fast flick in the last 80ms.
      final samples = <(Duration, Offset)>[
        (t0, Offset.zero),
        (t200 - t80, const Offset(10, 0)),
        (t200, const Offset(10 + 40, 0)),
      ];
      final v = panReleaseVelocityPxPerSec(samples)!;
      expect(v.dx, closeTo(40 / 0.08, 1e-6));
      expect(v.dy, 0);
      expect(panReleaseVelocityPxPerSec(const []), isNull);
      expect(
        panReleaseVelocityPxPerSec([
          (t0, Offset.zero),
          (const Duration(milliseconds: 4), const Offset(10, 0)),
        ]),
        isNull,
      );
    });

    test(
      'an up that lands on the last move still uses the previous sample',
      () {
        final samples = <(Duration, Offset)>[
          (Duration.zero, Offset.zero),
          (const Duration(milliseconds: 100), const Offset(40, 0)),
          (const Duration(milliseconds: 200), const Offset(80, 0)),
          (const Duration(milliseconds: 201), const Offset(80, 0)), // up
        ];
        final v = panReleaseVelocityPxPerSec(samples)!;
        // Last 80ms would only see the 1ms up; we step back to the 100ms move.
        expect(v.dx, closeTo(40 / 0.101, 0.5));
        expect(v.dy, 0);
      },
    );
  });

  group('chart pan inertia', () {
    late List<(DateTime, double)> log;
    final originDay = DateTime(2031, 3, 1);

    Future<_Host> pump(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      log = [];
      final host = _Host(originDay, log);
      await tester.pumpWidget(host);
      await tester.pump();
      return host;
    }

    Offset plotPoint(WidgetTester tester) {
      final topLeft = tester.getTopLeft(find.byType(BalanceChart));
      return topLeft + const Offset(700, 300);
    }

    Future<void> fling(
      WidgetTester tester,
      Offset start, {
      Offset perStep = const Offset(-40, 0),
      int steps = 6,
      Duration step = const Duration(milliseconds: 16),
    }) async {
      final g = await tester.startGesture(start);
      var t = Duration.zero;
      for (var i = 0; i < steps; i++) {
        await tester.pump(step);
        t += step;
        await g.moveBy(perStep, timeStamp: t);
      }
      await tester.pump(step);
      t += step;
      await g.up(timeStamp: t);
      await tester.pump();
    }

    DateTime currentStart(WidgetTester tester) =>
        tester.state<_HostState>(find.byType(_Host)).start;

    bool inertiaRunning(WidgetTester tester) =>
        (tester.state(
              find.byType(BalanceChart),
            ) as dynamic).debugPanInertiaRunning
            as bool;

    testWidgets('a fast horizontal fling keeps panning and stops at 2s', (
      tester,
    ) async {
      await pump(tester);
      await fling(tester, plotPoint(tester));
      expect(inertiaRunning(tester), isTrue);
      final atRelease = currentStart(tester);
      await tester.pump(const Duration(milliseconds: 500));
      final mid = currentStart(tester);
      expect(dayCoord(mid), greaterThan(dayCoord(atRelease)));
      await tester.pump(const Duration(milliseconds: 1500)); // 2s total
      expect(inertiaRunning(tester), isFalse);
      final stopped = currentStart(tester);
      expect(dayCoord(stopped), greaterThan(dayCoord(mid)));
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentStart(tester), stopped);
      // Travel matches the 2s displacement, in the fling direction.
      expect(dayCoord(stopped), greaterThan(dayCoord(atRelease)));
    });

    testWidgets('a slow release does not drift', (tester) async {
      await pump(tester);
      final start = plotPoint(tester);
      final g = await tester.startGesture(start);
      // 8px over 200ms ≈ 40 px/s, well under the 180 px/s threshold.
      await tester.pump(const Duration(milliseconds: 100));
      await g.moveBy(
        const Offset(-4, 0),
        timeStamp: const Duration(milliseconds: 100),
      );
      await tester.pump(const Duration(milliseconds: 100));
      await g.moveBy(
        const Offset(-4, 0),
        timeStamp: const Duration(milliseconds: 200),
      );
      await tester.pump(const Duration(milliseconds: 20));
      await g.up(timeStamp: const Duration(milliseconds: 220));
      await tester.pump();
      expect(inertiaRunning(tester), isFalse);
      final atRelease = currentStart(tester);
      await tester.pump(const Duration(milliseconds: 2000));
      expect(currentStart(tester), atRelease);
    });

    testWidgets('a new pointer down cancels the glide immediately', (
      tester,
    ) async {
      await pump(tester);
      await fling(tester, plotPoint(tester));
      expect(inertiaRunning(tester), isTrue);
      await tester.pump(const Duration(milliseconds: 300));
      final mid = currentStart(tester);
      final g = await tester.startGesture(plotPoint(tester));
      await tester.pump();
      expect(inertiaRunning(tester), isFalse);
      expect(currentStart(tester), mid);
      await tester.pump(const Duration(milliseconds: 500));
      expect(currentStart(tester), mid);
      await g.up();
      await tester.pump();
      // The cancel press was a tap (no drag), not a new fling.
    });

    testWidgets('a vertical fling carries the balance axis and stops at 2s', (
      tester,
    ) async {
      await pump(tester);
      BalanceExtents yOf() =>
          (tester.state(find.byType(BalanceChart)) as dynamic).debugYRange
              as BalanceExtents;
      await fling(tester, plotPoint(tester), perStep: const Offset(0, 40));
      expect(inertiaRunning(tester), isTrue);
      final atReleaseY = yOf();
      await tester.pump(const Duration(milliseconds: 500));
      final mid = yOf();
      expect(mid.min, greaterThan(atReleaseY.min));
      await tester.pump(const Duration(milliseconds: 1500)); // 2s total
      expect(inertiaRunning(tester), isFalse);
      final stopped = yOf();
      expect(stopped.min, greaterThan(mid.min));
      await tester.pump(const Duration(milliseconds: 400));
      expect(yOf().min, stopped.min);
      expect(yOf().max, stopped.max);
    });

    testWidgets('wheel scroll cancels a glide', (tester) async {
      await pump(tester);
      await fling(tester, plotPoint(tester));
      expect(inertiaRunning(tester), isTrue);
      await tester.pump(const Duration(milliseconds: 200));
      final mid = currentStart(tester);
      final p = TestPointer(7, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(p.hover(plotPoint(tester)));
      await tester.sendEventToBinding(p.scroll(const Offset(80, 0)));
      await tester.pump();
      expect(inertiaRunning(tester), isFalse);
      // The wheel itself pans time; after that the view must stay put.
      final afterWheel = currentStart(tester);
      expect(afterWheel, isNot(mid));
      await tester.pump(const Duration(milliseconds: 500));
      expect(currentStart(tester), afterWheel);
    });
  });
}

class _Host extends StatefulWidget {
  const _Host(this.origin, this.log);
  final DateTime origin;
  final List<(DateTime, double)> log;
  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  late DateTime start = widget.origin;
  double days = 30;

  @override
  Widget build(BuildContext context) => MaterialApp(
    home: Scaffold(
      body: SizedBox(
        width: 1440,
        height: 800,
        child: BalanceChart(
          series: BalanceSeries(
            points: [
              for (var i = 0; i < 400; i++)
                BalancePoint(
                  date: widget.origin.add(Duration(days: i)),
                  closingBalance: Decimal.fromInt(1000 + (i % 30) * 40),
                ),
            ],
          ),
          seedDate: widget.origin.subtract(const Duration(days: 30)),
          viewStart: start,
          visibleDays: days,
          onViewportChanged: (s, d) => setState(() {
            start = s;
            days = d;
            widget.log.add((s, d));
          }),
          onCreateOnDay: (_) {},
        ),
      ),
    ),
  );
}
