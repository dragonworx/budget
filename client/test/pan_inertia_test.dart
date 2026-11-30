import 'package:budget_client/data/models.dart';
import 'package:budget_client/features/timeline/balance_chart.dart';
import 'package:budget_client/features/timeline/chart_geometry.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('pan inertia math', () {
    test('distance grows with velocity and is monotonic', () {
      const slow = 400.0;
      const fast = 2000.0;
      final dSlow = panInertiaFinalDistance(slow);
      final dFast = panInertiaFinalDistance(fast);
      expect(dSlow, greaterThan(0));
      expect(dFast, greaterThan(dSlow * (fast / slow) * 0.9));
      // Asymptote is v / λ ≈ v * 0.4995 s; we stop a little short of it.
      expect(dFast, closeTo(fast / panInertiaDecayLambda, fast * 0.03));
      expect(dFast / fast, closeTo(dSlow / slow, 0.05));

      var prev = 0.0;
      const v = 1500.0;
      final tEnd = panInertiaTimeToStop(v);
      for (var i = 1; i <= 40; i++) {
        final t = tEnd * i / 40;
        final s = panInertiaDisplacement(velocity: v, t: t);
        expect(s, greaterThan(prev));
        prev = s;
      }
      expect(panInertiaDisplacement(velocity: v, t: 0), 0);
      expect(panInertiaDisplacement(velocity: v, t: tEnd + 1), prev);
      expect(panInertiaDisplacement(velocity: v, t: tEnd + 10), prev);
      expect(panInertiaDisplacement(velocity: -v, t: tEnd), -prev);
      expect(panInertiaDisplacement(velocity: 0, t: 0.5), 0);
    });

    test('speed decays smoothly and the tail fades to a stop', () {
      const v = 1500.0;
      final tEnd = panInertiaTimeToStop(v);
      expect(tEnd, greaterThan(1));
      expect(tEnd, lessThan(3));
      expect(panInertiaSpeed(velocity: v, t: 0), v);
      // Initial discrete slope matches v0.
      const dt = 1e-4;
      final initial = panInertiaDisplacement(velocity: v, t: dt) / dt;
      expect(initial, closeTo(v, 1));

      var prevSpeed = v;
      var prevDelta = double.infinity;
      const steps = 50;
      for (var i = 1; i <= steps; i++) {
        final t = tEnd * i / steps;
        final speed = panInertiaSpeed(velocity: v, t: t).abs();
        expect(speed, lessThan(prevSpeed));
        // Deceleration itself eases off (exponential): each step loses
        // a similar fraction, never a hard stop mid-glide.
        final delta = prevSpeed - speed;
        if (i > 2 && i < steps) {
          expect(delta, lessThan(prevDelta * 1.15));
        }
        prevDelta = delta;
        prevSpeed = speed;
      }
      expect(panInertiaSpeed(velocity: v, t: tEnd), 0);
      expect(panInertiaSpeed(velocity: v, t: tEnd + 1), 0);
      // Faster flings last longer; a just-above-minimum flick is short.
      expect(
        panInertiaTimeToStop(4000),
        greaterThan(panInertiaTimeToStop(400)),
      );
    });

    test('slow axes are zeroed so they do not drift, and speed is capped', () {
      expect(panInertiaVelocityPx(const Offset(40, 0)), Offset.zero);
      expect(panInertiaVelocityPx(const Offset(0, -40)), Offset.zero);
      final flick = panInertiaVelocityPx(const Offset(400, 20));
      expect(flick.dx, 400);
      expect(flick.dy, 0);
      final both = panInertiaVelocityPx(const Offset(-250, 250));
      expect(both.dx, -250);
      expect(both.dy, 250);
      final capped = panInertiaVelocityPx(const Offset(20000, 0));
      expect(capped.dx, panInertiaMaxVelocityPx);
      expect(capped.dy, 0);
      final diag = panInertiaVelocityPx(const Offset(8000, 8000));
      expect(diag.distance, closeTo(panInertiaMaxVelocityPx, 1e-6));
    });

    test('release velocity uses a least-squares fit on the last 100ms', () {
      const t0 = Duration.zero;
      const t100 = Duration(milliseconds: 100);
      const t200 = Duration(milliseconds: 200);
      // An early slow segment, then a fast flick in the last 100ms.
      final samples = <(Duration, Offset)>[
        (t0, Offset.zero),
        (t200 - t100, const Offset(10, 0)),
        (t200, const Offset(10 + 50, 0)),
      ];
      final v = panReleaseVelocityPxPerSec(samples)!;
      expect(v.dx, closeTo(50 / 0.10, 1));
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
      'an up that lands on the last move still uses the previous samples',
      () {
        final samples = <(Duration, Offset)>[
          (Duration.zero, Offset.zero),
          (const Duration(milliseconds: 100), const Offset(40, 0)),
          (const Duration(milliseconds: 200), const Offset(80, 0)),
          (const Duration(milliseconds: 201), const Offset(80, 0)), // up
        ];
        final v = panReleaseVelocityPxPerSec(samples)!;
        // The 1ms stall is dropped; the fit sees the 400 px/s flick.
        expect(v.dx, closeTo(400, 20));
        expect(v.dy, 0);
      },
    );

    test('a last-frame slowdown does not kill a fast flick', () {
      // 1000 px/s for 80ms, then 16ms almost stopped, then a 1ms up.
      final samples = <(Duration, Offset)>[
        (Duration.zero, Offset.zero),
        (const Duration(milliseconds: 20), const Offset(20, 0)),
        (const Duration(milliseconds: 40), const Offset(40, 0)),
        (const Duration(milliseconds: 60), const Offset(60, 0)),
        (const Duration(milliseconds: 80), const Offset(80, 0)),
        (const Duration(milliseconds: 96), const Offset(81, 0)),
        (const Duration(milliseconds: 97), const Offset(81, 0)),
      ];
      final v = panReleaseVelocityPxPerSec(samples)!;
      expect(v.dx, greaterThan(600));
      expect(v.dx, lessThan(1200));
      expect(v.dy, 0);
    });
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

    testWidgets('a fast horizontal fling keeps panning and fades to a stop', (
      tester,
    ) async {
      await pump(tester);
      await fling(tester, plotPoint(tester));
      expect(inertiaRunning(tester), isTrue);
      final atRelease = currentStart(tester);
      await tester.pump(const Duration(milliseconds: 80));
      final mid = currentStart(tester);
      expect(dayCoord(mid), greaterThan(dayCoord(atRelease)));
      // Long enough for even a fast fling to decay (cap is ~2.8s).
      await tester.pump(const Duration(seconds: 4));
      expect(inertiaRunning(tester), isFalse);
      final stopped = currentStart(tester);
      expect(dayCoord(stopped), greaterThan(dayCoord(mid)));
      await tester.pump(const Duration(milliseconds: 400));
      expect(currentStart(tester), stopped); // no snap-back
      expect(dayCoord(stopped), greaterThan(dayCoord(atRelease)));
    });

    testWidgets('a faster fling travels farther than a slower one', (
      tester,
    ) async {
      await pump(tester);
      Future<double> travel({
        required Offset perStep,
        required int steps,
      }) async {
        final before = dayCoord(currentStart(tester));
        await fling(tester, plotPoint(tester), perStep: perStep, steps: steps);
        await tester.pump(const Duration(seconds: 4));
        expect(inertiaRunning(tester), isFalse);
        return dayCoord(currentStart(tester)) - before;
      }

      final slow = await travel(perStep: const Offset(-20, 0), steps: 4);
      // Reset the view so both flings start from the same place.
      tester.state<_HostState>(find.byType(_Host)).start = originDay;
      await tester.pump();
      final fast = await travel(perStep: const Offset(-40, 0), steps: 8);
      expect(slow, greaterThan(0));
      expect(fast, greaterThan(slow));
    });

    testWidgets('a slow release does not drift', (tester) async {
      await pump(tester);
      final start = plotPoint(tester);
      final g = await tester.startGesture(start);
      // 8px over 200ms ≈ 40 px/s, under the 50 px/s fling threshold.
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

    testWidgets(
      'a vertical fling carries the balance axis and fades to a stop',
      (tester) async {
        await pump(tester);
        BalanceExtents yOf() =>
            (tester.state(find.byType(BalanceChart)) as dynamic).debugYRange
                as BalanceExtents;
        await fling(tester, plotPoint(tester), perStep: const Offset(0, 40));
        expect(inertiaRunning(tester), isTrue);
        final atReleaseY = yOf();
        await tester.pump(const Duration(milliseconds: 80));
        final mid = yOf();
        expect(mid.min, greaterThan(atReleaseY.min));
        await tester.pump(const Duration(seconds: 4));
        expect(inertiaRunning(tester), isFalse);
        final stopped = yOf();
        expect(stopped.min, greaterThan(mid.min));
        await tester.pump(const Duration(milliseconds: 400));
        expect(yOf().min, stopped.min);
        expect(yOf().max, stopped.max);
      },
    );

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
