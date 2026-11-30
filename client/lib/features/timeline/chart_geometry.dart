import 'dart:math' as math;
import 'dart:ui';

import '../../data/models.dart';
import 'zoom_level.dart';

/// Closest zoom the wheel can reach, in days across the viewport.
const double minVisibleDays = 1;

/// Farthest zoom the wheel can reach, in days across the viewport.
const double maxVisibleDays = 12785;

/// Day of month with an English ordinal suffix: 1st, 2nd, 3rd, 4th, 11th, 22nd.
String ordinalDay(int day) {
  final teen = day % 100 >= 11 && day % 100 <= 13;
  final suffix = teen
      ? 'th'
      : switch (day % 10) {
          1 => 'st',
          2 => 'nd',
          3 => 'rd',
          _ => 'th',
        };
  return '$day$suffix';
}

/// Continuous day coordinate of [date]'s wall-clock time: whole days since
/// 1970-01-01 plus the fraction of the day elapsed.
///
/// Every calendar day is exactly 1.0 wide, even across daylight-saving
/// changes where a local day lasts 23 or 25 hours. All chart X math goes
/// through this, so day cells, occurrence dots and axis labels agree.
double dayCoord(DateTime date) {
  final midnightUtc = DateTime.utc(date.year, date.month, date.day);
  final whole =
      midnightUtc.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
  final micros =
      date.hour * Duration.microsecondsPerHour +
      date.minute * Duration.microsecondsPerMinute +
      date.second * Duration.microsecondsPerSecond +
      date.millisecond * Duration.microsecondsPerMillisecond +
      date.microsecond;
  return whole + micros / Duration.microsecondsPerDay;
}

/// Local wall-clock time at day coordinate [coord] (inverse of [dayCoord]).
DateTime dateFromDayCoord(double coord) {
  final whole = coord.floor();
  final micros = ((coord - whole) * Duration.microsecondsPerDay).round();
  final day = DateTime.utc(1970).add(Duration(days: whole));
  return DateTime(
    day.year,
    day.month,
    day.day,
    micros ~/ Duration.microsecondsPerHour,
    micros % Duration.microsecondsPerHour ~/ Duration.microsecondsPerMinute,
    micros % Duration.microsecondsPerMinute ~/ Duration.microsecondsPerSecond,
    micros %
        Duration.microsecondsPerSecond ~/
        Duration.microsecondsPerMillisecond,
    micros % Duration.microsecondsPerMillisecond,
  );
}

/// Adds a fractional number of calendar days without snapping to midnight.
///
/// Uses calendar days, not 24-hour durations, so a DST change inside the
/// span does not shift the result by an hour (and onto the wrong date).
DateTime addDays(DateTime date, double days) =>
    dateFromDayCoord(dayCoord(date) + days);

/// Left edge of a [days]-wide window whose Today line ([day]'s start)
/// sits at the horizontal centre of the date window (the chart / plot,
/// not the whole screen).
DateTime viewStartCenteredOn(DateTime day, double days) =>
    addDays(dateOnly(day), -days / 2);

/// [date] moved by whole calendar days, at local midnight.
DateTime addCalendarDays(DateTime date, int days) =>
    DateTime(date.year, date.month, date.day + days);

/// Min and max closing balances that are actually on screen.
class BalanceExtents {
  const BalanceExtents(this.min, this.max);

  final double min;
  final double max;

  bool get isFlat => (max - min).abs() < 0.005;
}

/// Samples that intersect `[viewStart, viewEnd]`, including the balance
/// carried in from the latest close at or before [viewStart].
class VisibleBalance {
  VisibleBalance({required List<BalancePoint> samples, required this.extents})
    : _samples = samples,
      index = null,
      lo = 0,
      hi = samples.length;

  VisibleBalance._indexed(
    PointIndex this.index,
    this.lo,
    this.hi,
    this.extents,
  );

  /// Ordered closes. The first sample may fall before [viewStart]. Built
  /// on first use (the level-of-detail path reads [index] / [lo] / [hi]
  /// instead, so a coarse frame copies no per-day list).
  List<BalancePoint> get samples => _samples ??= index!.sorted.sublist(lo, hi);
  List<BalancePoint>? _samples;
  final BalanceExtents extents;

  /// The points' index, and the sample range `[lo, hi)` within it (null
  /// index: [samples] were given directly).
  final PointIndex? index;
  final int lo;
  final int hi;
}

VisibleBalance? visibleBalance({
  required List<BalancePoint> points,
  required DateTime viewStart,
  required DateTime viewEnd,
  required DateTime seedDate,
}) {
  if (!viewStart.isBefore(viewEnd) || points.isEmpty) return null;
  final ix = pointIndexOf(points);
  // First point on/after the seed, then the last one on/before viewStart
  // (the carry) and those in (viewStart, viewEnd].
  final from = ix.lowerBound(dateOnly(seedDate).microsecondsSinceEpoch);
  final startUs = viewStart.microsecondsSinceEpoch;
  final endUs = viewEnd.microsecondsSinceEpoch;
  final firstIn = math.max(from, ix.upperBound(startUs));
  final lo = firstIn > from ? firstIn - 1 : firstIn;
  final hi = ix.upperBound(endUs);
  if (hi <= lo) return null;
  return VisibleBalance._indexed(ix, lo, hi, ix.rangeExtents(lo, hi));
}

/// Points sorted by day with their days (µs since epoch, local midnight)
/// and closes as doubles, computed once per points list (the painter used
/// to re-sort and convert every Decimal on every frame). Lists are not
/// mutated once a series is built, so identity is the cache key.
class PointIndex {
  PointIndex(List<BalancePoint> points)
    : sorted = [...points]..sort((a, b) => a.date.compareTo(b.date)) {
    days = [for (final p in sorted) dateOnly(p.date).microsecondsSinceEpoch];
    values = [for (final p in sorted) p.closingBalance.toDouble()];
  }

  final List<BalancePoint> sorted;
  late final List<int> days;
  late final List<double> values;

  /// Close by local day (`dateOnly(d).millisecondsSinceEpoch`), last wins.
  late final Map<int, double> closeByDayMs = {
    for (var i = 0; i < days.length; i++) days[i] ~/ 1000: values[i],
  };

  final _extentsFrom = <int, BalanceExtents?>{};

  static const _block = 64;

  /// Min / max of [values] per block of [_block] points (range queries in
  /// O(n / 64 + 128) instead of a scan of every day in view).
  late final (List<double>, List<double>) _blocks = () {
    final nb = (values.length + _block - 1) ~/ _block;
    final mins = List<double>.filled(nb, 0), maxs = List<double>.filled(nb, 0);
    for (var b = 0; b < nb; b++) {
      final s = b * _block, e = math.min(values.length, s + _block);
      var mn = values[s], mx = mn;
      for (var i = s + 1; i < e; i++) {
        final v = values[i];
        if (v < mn) mn = v;
        if (v > mx) mx = v;
      }
      mins[b] = mn;
      maxs[b] = mx;
    }
    return (mins, maxs);
  }();

  /// Indices of the first minimum and first maximum of `values[lo, hi)`
  /// (`lo < hi`), via the block extremes: O(n / 64 + 128).
  (int, int) rangeArgExtents(int lo, int hi) {
    final (mins, maxs) = _blocks;
    final e = rangeExtents(lo, hi);
    int find(double v, List<double> blocks) {
      var i = lo;
      while (i < hi) {
        final b = i ~/ _block;
        final bEnd = math.min(hi, (b + 1) * _block);
        if (i == b * _block && bEnd == (b + 1) * _block && blocks[b] != v) {
          i = bEnd;
          continue;
        }
        for (; i < bEnd; i++) {
          if (values[i] == v) return i;
        }
      }
      return lo;
    }

    return (find(e.min, mins), find(e.max, maxs));
  }

  final _crossings = <double, List<(int, bool)>>{};

  /// Where the balance goes below [isLow] (true) or back (false): point
  /// indices, computed once per threshold.
  List<(int, bool)> alertCrossings(double key, bool Function(double) isLow) =>
      _crossings[key] ??= () {
        final out = <(int, bool)>[];
        var low = false;
        for (var i = 0; i < values.length; i++) {
          final l = isLow(values[i]);
          if (l != low) out.add((i, l));
          low = l;
        }
        return out;
      }();

  final _runMarks = <(double, int), List<(int, bool)>>{};

  /// [alertCrossings] thinned for coarse zoom (spec 006 §4): crossings
  /// at most [gapDays] apart form one run, and a run keeps only its first
  /// breach and its first recovery. Runs are found over the whole series
  /// (not the view), so a pan never changes which crossings are kept.
  List<(int, bool)> alertRunMarks(
    double key,
    bool Function(double) isLow,
    int gapDays,
  ) => _runMarks[(key, gapDays)] ??= () {
    final all = alertCrossings(key, isLow);
    final gapUs = gapDays * Duration.microsecondsPerDay;
    final out = <(int, bool)>[];
    var last = -1;
    var low = false, high = false;
    for (final c in all) {
      final (i, l) = c;
      if (last < 0 || days[i] - days[last] > gapUs) low = high = false;
      last = i;
      if (l ? low : high) continue;
      if (l) {
        low = true;
      } else {
        high = true;
      }
      out.add(c);
    }
    return out;
  }();

  /// Exact min and max of `values[lo, hi)` (`lo < hi`).
  BalanceExtents rangeExtents(int lo, int hi) {
    var minV = values[lo], maxV = minV;
    void scan(int a, int z) {
      for (var i = a; i < z; i++) {
        final v = values[i];
        if (v < minV) minV = v;
        if (v > maxV) maxV = v;
      }
    }

    final b0 = (lo + _block - 1) ~/ _block, b1 = hi ~/ _block;
    if (b0 >= b1) {
      scan(lo, hi);
    } else {
      scan(lo, b0 * _block);
      final (mins, maxs) = _blocks;
      for (var b = b0; b < b1; b++) {
        if (mins[b] < minV) minV = mins[b];
        if (maxs[b] > maxV) maxV = maxs[b];
      }
      scan(b1 * _block, hi);
    }
    return BalanceExtents(minV, maxV);
  }

  /// First index whose day is >= [us].
  int lowerBound(int us) {
    var lo = 0, hi = days.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (days[mid] < us) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  /// First index whose day is > [us].
  int upperBound(int us) {
    var lo = 0, hi = days.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (days[mid] <= us) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  BalanceExtents? extentsFrom(DateTime seedDate) {
    final key = dateOnly(seedDate).microsecondsSinceEpoch;
    return _extentsFrom.putIfAbsent(key, () {
      double? minV, maxV;
      for (var i = lowerBound(key); i < values.length; i++) {
        final v = values[i];
        if (minV == null || v < minV) minV = v;
        if (maxV == null || v > maxV) maxV = v;
      }
      return minV == null ? null : BalanceExtents(minV, maxV!);
    });
  }
}

final _pointIndexes = Expando<PointIndex>('PointIndex');

/// The cached [PointIndex] of [points].
PointIndex pointIndexOf(List<BalancePoint> points) =>
    _pointIndexes[points] ??= PointIndex(points);

/// Headroom around a scale that always includes zero.
///
/// The top fits the data max (or zero, when every balance is negative).
/// The bottom fits whichever of the data min and zero is lower. Padding
/// keeps those edges off the plot border, so zero stays on screen.
/// Balance range that fits [min]..[max] with breathing room. Values in
/// [include] (e.g. zero or the loss threshold) are pulled in only when the
/// caller asks, so fits follow the data instead of being squashed.
BalanceExtents paddedRange(
  double min,
  double max, {
  Iterable<double> include = const [],
}) {
  var low = min;
  var high = max;
  for (final v in include) {
    low = math.min(low, v);
    high = math.max(high, v);
  }
  final span = high - low;
  if (span.abs() < 1e-9) {
    final pad = math.max(1.0, high.abs() * 0.1);
    return BalanceExtents(low - pad, high + pad);
  }
  final pad = span * 0.12;
  return BalanceExtents(low - pad, high + pad);
}

/// Smallest and largest balance span the vertical zoom allows.
const double minBalanceSpan = 0.05;
const double maxBalanceSpan = 1e13;

/// Vertical view [range] after dragging the content down by [dyPx] pixels
/// (negative drags up) on a plot [plotHeight] tall. The span is unchanged.
BalanceExtents panBalanceRange(
  BalanceExtents range,
  double dyPx,
  double plotHeight,
) {
  if (plotHeight <= 0 || dyPx == 0) return range;
  final shift = dyPx / plotHeight * (range.max - range.min);
  return BalanceExtents(range.min + shift, range.max + shift);
}

/// iOS [UIScrollView.DecelerationRate.normal]: each millisecond, velocity
/// is multiplied by this rate, so v(t) = v0 * r^{t} with t in milliseconds.
/// The equivalent Flutter fluid drag (per second) is r^1000 ≈ 0.135, the
/// coefficient [BouncingScrollSimulation] uses in [FrictionSimulation].
const double panInertiaDecelerationPerMs = 0.998;

/// Decay constant λ (1/s) in v(t) = v0 · e^{-λ t} (t in seconds).
/// λ = −1000 · ln(r) ≈ 2.002, so the total distance is v0 / λ ≈ v0 · 0.4995 s.
final double panInertiaDecayLambda =
    -1000 * math.log(panInertiaDecelerationPerMs);

/// Window of recent pointer samples used to estimate release velocity
/// (Flutter's [VelocityTracker] horizon is 100ms).
const Duration panInertiaSampleWindow = Duration(milliseconds: 100);

/// How long samples are kept on the chart; slightly longer than the fit
/// window so a lift that lands on the last move still has history.
const Duration panInertiaSampleKeep = Duration(milliseconds: 160);

/// A release slower than this (logical px / second) does not glide, so a
/// careful stop does not drift. Matches Flutter's [kMinFlingVelocity].
const double panInertiaMinVelocityPx = 50;

/// Caps a pathological estimate (logical px / second).
const double panInertiaMaxVelocityPx = 8000;

/// The glide ends when speed falls below this. 0.5 px/frame at 60 Hz is
/// visually still; the last pixels fade out instead of hitting a wall.
const double panInertiaStopVelocityPx = 30;

/// Time (seconds) until |velocity| has decayed to [panInertiaStopVelocityPx].
double panInertiaTimeToStop(double velocity) {
  final v = velocity.abs();
  if (v <= panInertiaStopVelocityPx) return 0;
  return math.log(v / panInertiaStopVelocityPx) / panInertiaDecayLambda;
}

/// Duration of a glide at [velocity] px/s, including one frame of slack
/// so the last tick can settle on the final position.
Duration panInertiaDurationFor(double velocity) {
  final seconds = panInertiaTimeToStop(velocity);
  if (seconds <= 0) return Duration.zero;
  return Duration(microseconds: (seconds * 1e6).ceil() + 16000);
}

/// Speed at time [t] (seconds) for a release [velocity] (units / second).
/// Zero once the glide has reached the stop threshold.
double panInertiaSpeed({required double velocity, required double t}) {
  if (velocity == 0) return 0;
  if (t <= 0) return velocity;
  final tEnd = panInertiaTimeToStop(velocity);
  if (t >= tEnd) return 0;
  return velocity * math.exp(-panInertiaDecayLambda * t);
}

/// Distance travelled at time [t] (seconds) for a release [velocity]
/// (units / second). Exponential decay: s(t) = v0 / λ · (1 − e^{-λ t}),
/// held at the value reached when speed hits [panInertiaStopVelocityPx].
/// The initial speed is [velocity]; there is no snap back after stop.
double panInertiaDisplacement({required double velocity, required double t}) {
  if (t <= 0 || velocity == 0) return 0;
  final lambda = panInertiaDecayLambda;
  final tEnd = panInertiaTimeToStop(velocity);
  if (tEnd <= 0) return 0;
  final u = t >= tEnd ? tEnd : t;
  return velocity / lambda * (1 - math.exp(-lambda * u));
}

/// Final distance (same units as [velocity] · seconds) once the glide
/// has faded to the stop threshold.
double panInertiaFinalDistance(double velocity) => panInertiaDisplacement(
  velocity: velocity,
  t: panInertiaTimeToStop(velocity),
);

/// Zeroes any axis whose speed is below [min], so a mostly-horizontal
/// flick does not also drift vertically (and vice versa), then caps the
/// vector length at [max].
Offset panInertiaVelocityPx(
  Offset pxPerSec, {
  double min = panInertiaMinVelocityPx,
  double max = panInertiaMaxVelocityPx,
}) {
  var v = Offset(
    pxPerSec.dx.abs() < min ? 0 : pxPerSec.dx,
    pxPerSec.dy.abs() < min ? 0 : pxPerSec.dy,
  );
  final speed = v.distance;
  if (speed > max && speed > 0) v = v * (max / speed);
  return v;
}

/// Release velocity in px/s from recent pointer samples (oldest first).
///
/// Fits a least-squares line to the last [panInertiaSampleWindow], after
/// dropping a trailing stall (pointer-up on the last move, or a last-frame
/// slowdown) so a quick flick still reports full speed. Null when there
/// is not enough time span to estimate.
Offset? panReleaseVelocityPxPerSec(
  List<(Duration time, Offset pos)> samples, {
  Duration window = panInertiaSampleWindow,
}) {
  if (samples.length < 2) return null;
  // Drop a trailing cluster that barely moved first, then take the
  // window, so a lift on the last move is not the only point left
  // inside a tight 100ms horizon.
  final trimmed = List<(Duration, Offset)>.from(samples);
  while (trimmed.length >= 3) {
    final a = trimmed[trimmed.length - 2];
    final b = trimmed.last;
    final dt = (b.$1 - a.$1).inMicroseconds / 1e6;
    if (dt > 0.04) break;
    if ((b.$2 - a.$2).distance > 2) break;
    trimmed.removeLast();
  }
  final endTime = trimmed.last.$1;
  var cut = endTime - window;
  var windowed = [
    for (final s in trimmed)
      if (s.$1 >= cut) s,
  ];
  // If the trimmed lift left too little time in the window, reach back.
  if (windowed.length < 2 ||
      (windowed.last.$1 - windowed.first.$1).inMicroseconds / 1e6 < 0.008) {
    cut = endTime - const Duration(milliseconds: 200);
    windowed = [
      for (final s in trimmed)
        if (s.$1 >= cut) s,
    ];
  }
  if (windowed.length < 2) return null;
  final t0 = windowed.last.$1;
  final times = <double>[
    for (final s in windowed) (s.$1 - t0).inMicroseconds / 1e6,
  ];
  final dt = times.first.abs();
  if (dt < 0.008) return null;
  final dx = _axisVelocityLs(times, [for (final s in windowed) s.$2.dx]);
  final dy = _axisVelocityLs(times, [for (final s in windowed) s.$2.dy]);
  if (dx == null || dy == null) return null;
  return Offset(dx, dy);
}

/// Least-squares velocity (units / second) at the newest sample (t = 0).
/// [times] are seconds relative to that sample (≤ 0). Uses a degree-2
/// fit when there are at least 3 points, otherwise the two-point slope.
double? _axisVelocityLs(List<double> times, List<double> values) {
  final n = times.length;
  if (n < 2 || n != values.length) return null;
  if (n == 2) {
    final dt = times[1] - times[0];
    if (dt.abs() < 1e-6) return null;
    return (values[1] - values[0]) / dt;
  }
  // Degree 2: y = c0 + c1 t + c2 t^2. Velocity at t=0 is c1. If the
  // cubic term is ill-conditioned (points almost colinear in time),
  // fall back to a line.
  final quad = _polyFit(times, values, 2);
  if (quad != null) return quad[1];
  final line = _polyFit(times, values, 1);
  return line?[1];
}

/// Coefficients [c0..degree] of a least-squares polynomial, or null if
/// the normal equations are singular.
List<double>? _polyFit(List<double> t, List<double> y, int degree) {
  final n = t.length;
  final m = degree + 1;
  if (n < m) return null;
  final ata = List.generate(m, (_) => List<double>.filled(m, 0));
  final aty = List<double>.filled(m, 0);
  for (var i = 0; i < n; i++) {
    var pk = 1.0;
    final row = List<double>.filled(m, 0);
    for (var k = 0; k < m; k++) {
      row[k] = pk;
      pk *= t[i];
    }
    for (var r = 0; r < m; r++) {
      aty[r] += row[r] * y[i];
      for (var c = 0; c < m; c++) {
        ata[r][c] += row[r] * row[c];
      }
    }
  }
  return _solveLinear(ata, aty);
}

/// Gaussian elimination with partial pivoting. Mutates [a] and [b].
List<double>? _solveLinear(List<List<double>> a, List<double> b) {
  final n = b.length;
  for (var k = 0; k < n; k++) {
    var pivot = k;
    var best = a[k][k].abs();
    for (var i = k + 1; i < n; i++) {
      final v = a[i][k].abs();
      if (v > best) {
        best = v;
        pivot = i;
      }
    }
    if (best < 1e-12) return null;
    if (pivot != k) {
      final row = a[k];
      a[k] = a[pivot];
      a[pivot] = row;
      final by = b[k];
      b[k] = b[pivot];
      b[pivot] = by;
    }
    final akk = a[k][k];
    for (var i = k + 1; i < n; i++) {
      final f = a[i][k] / akk;
      for (var j = k; j < n; j++) {
        a[i][j] -= f * a[k][j];
      }
      b[i] -= f * b[k];
    }
  }
  final x = List<double>.filled(n, 0);
  for (var i = n - 1; i >= 0; i--) {
    var s = b[i];
    for (var j = i + 1; j < n; j++) {
      s -= a[i][j] * x[j];
    }
    x[i] = s / a[i][i];
  }
  return x;
}

/// Vertical view [range] scaled by [factor] (>1 zooms out) around the balance
/// at [anchorFraction] of the range (0 = bottom, 1 = top), which stays put.
BalanceExtents zoomBalanceRange(
  BalanceExtents range,
  double factor,
  double anchorFraction,
) {
  if (factor <= 0 || !factor.isFinite) return range;
  final span = range.max - range.min;
  final next = (span * factor).clamp(minBalanceSpan, maxBalanceSpan).toDouble();
  final t = anchorFraction.clamp(0.0, 1.0);
  final anchor = range.min + t * span;
  return BalanceExtents(anchor - t * next, anchor + (1 - t) * next);
}

/// How many fraction digits keep the visible span readable.
int moneyDigitsForSpan(double min, double max) {
  final span = (max - min).abs();
  if (span < 100 || (min.abs() < 100 && max.abs() < 100)) return 2;
  return 0;
}

enum AxisLane { year, financialYear, quarter, month, week, day }

class AxisSegment {
  const AxisSegment({
    required this.start,
    required this.end,
    required this.lane,
    required this.colorIndex,
  });

  /// Inclusive.
  final DateTime start;

  /// Exclusive.
  final DateTime end;
  final AxisLane lane;

  /// Month 1–12, financial-year 0/1, quarter 1–4, week palette index,
  /// or weekday 1–7.
  final int colorIndex;
}

List<AxisSegment> monthSegments(DateTime viewStart, DateTime viewEnd) {
  if (!viewStart.isBefore(viewEnd)) return const [];
  var cursor = DateTime(viewStart.year, viewStart.month);
  final out = <AxisSegment>[];
  while (cursor.isBefore(viewEnd) && out.length < 600) {
    final next = DateTime(cursor.year, cursor.month + 1);
    out.add(
      AxisSegment(
        start: cursor,
        end: next,
        lane: AxisLane.month,
        colorIndex: cursor.month,
      ),
    );
    cursor = next;
  }
  return out;
}

/// Whole calendar years overlapping the view. [AxisSegment.colorIndex]
/// alternates 0/1 so neighbouring years are distinguishable.
List<AxisSegment> yearSegments(
  DateTime viewStart,
  DateTime viewEnd, {
  int every = 1,
}) {
  if (!viewStart.isBefore(viewEnd)) return const [];
  var cursor = DateTime(viewStart.year - viewStart.year % every);
  final out = <AxisSegment>[];
  while (cursor.isBefore(viewEnd) && out.length < 400) {
    final next = DateTime(cursor.year + every);
    out.add(
      AxisSegment(
        start: cursor,
        end: next,
        lane: AxisLane.year,
        colorIndex: (cursor.year ~/ every).isEven ? 0 : 1,
      ),
    );
    cursor = next;
  }
  return out;
}

/// Years per Year-row label: 1, or 5 (2030, 2035, …) when a year is too
/// narrow for even "’26" (the 35-year zoom on a phone).
int yearLabelEvery(double plotWidth, double visibleDays) =>
    plotWidth / math.max(visibleDays, 0.001) * 365.25 >= 22 ? 1 : 5;

/// Whether months are too narrow to label, so the top lane shows years.
bool useYearLane(double plotWidth, double visibleDays) =>
    plotWidth / math.max(visibleDays, 0.001) * 30.44 < 34;

/// Australian financial year of [date]: 1 July to 30 June, numbered by the
/// calendar year in which it ends. 1 Jul 2026–30 Jun 2027 is FY27.
int financialYearOf(DateTime date) =>
    date.month >= 7 ? date.year + 1 : date.year;

/// 1 July at the start of [fy] (FY27 starts 1 Jul 2026).
DateTime financialYearStart(int fy) => DateTime(fy - 1, 7, 1);

/// 1 July at the start of the Australian financial year containing [date].
DateTime startOfFinancialYear(DateTime date) =>
    financialYearStart(financialYearOf(date));

/// Australian financial quarter of [date]: Q1 Jul–Sep, Q2 Oct–Dec,
/// Q3 Jan–Mar, Q4 Apr–Jun.
int financialQuarterOf(DateTime date) {
  return switch (date.month) {
    7 || 8 || 9 => 1,
    10 || 11 || 12 => 2,
    1 || 2 || 3 => 3,
    _ => 4,
  };
}

/// First day of the Australian financial quarter containing [date].
DateTime startOfFinancialQuarter(DateTime date) {
  final m = date.month;
  if (m >= 7 && m <= 9) return DateTime(date.year, 7, 1);
  if (m >= 10) return DateTime(date.year, 10, 1);
  if (m <= 3) return DateTime(date.year, 1, 1);
  return DateTime(date.year, 4, 1);
}

/// Two-digit "FY27" label for [fy].
String financialYearLabel(int fy) =>
    'FY${(fy % 100).toString().padLeft(2, '0')}';

/// "End FY26" for the financial year that finishes on the 30 June before
/// the next FY begins.
String financialYearEndLabel(int fy) => 'End ${financialYearLabel(fy)}';

/// Split labels either side of a 1 July FY boundary, where [startingFy]
/// is the year that begins on that date. A side is blank when its text
/// (plus [pad]) does not fit in the space on that side of the marker.
({String left, String right}) fyBoundaryLabels({
  required int startingFy,
  required double leftSpace,
  required double rightSpace,
  required double Function(String text) measure,
  double pad = 4,
}) {
  final left = financialYearEndLabel(startingFy - 1);
  final right = financialYearLabel(startingFy);
  return (
    left: measure(left) + pad <= leftSpace ? left : '',
    right: measure(right) + pad <= rightSpace ? right : '',
  );
}

/// Quarter row label: "Q1"–"Q4" when it fits, otherwise blank.
String financialQuarterLabel(
  int quarter,
  double width, {
  double Function(String text)? measure,
}) {
  if (quarter < 1 || quarter > 4) return '';
  final label = 'Q$quarter';
  final fits = measure ?? (String t) => t.length * 8.5;
  return fits(label) <= width ? label : '';
}

/// Australian financial years overlapping the view. [AxisSegment.colorIndex]
/// alternates 0/1 so neighbouring years are distinguishable.
List<AxisSegment> financialYearSegments(DateTime viewStart, DateTime viewEnd) {
  if (!viewStart.isBefore(viewEnd)) return const [];
  var cursor = startOfFinancialYear(viewStart);
  final out = <AxisSegment>[];
  while (cursor.isBefore(viewEnd) && out.length < 400) {
    final fy = financialYearOf(cursor);
    final next = financialYearStart(fy + 1);
    out.add(
      AxisSegment(
        start: cursor,
        end: next,
        lane: AxisLane.financialYear,
        colorIndex: fy.isEven ? 0 : 1,
      ),
    );
    cursor = next;
  }
  return out;
}

/// Australian financial quarters overlapping the view.
/// [AxisSegment.colorIndex] is the quarter number 1–4.
List<AxisSegment> financialQuarterSegments(
  DateTime viewStart,
  DateTime viewEnd,
) {
  if (!viewStart.isBefore(viewEnd)) return const [];
  var cursor = startOfFinancialQuarter(viewStart);
  final out = <AxisSegment>[];
  while (cursor.isBefore(viewEnd) && out.length < 800) {
    final next = DateTime(cursor.year, cursor.month + 3);
    out.add(
      AxisSegment(
        start: cursor,
        end: next,
        lane: AxisLane.quarter,
        colorIndex: financialQuarterOf(cursor),
      ),
    );
    cursor = next;
  }
  return out;
}

List<AxisSegment> weekSegments(DateTime viewStart, DateTime viewEnd) {
  if (!viewStart.isBefore(viewEnd)) return const [];
  final startDay = dateOnly(viewStart);
  var cursor = addCalendarDays(startDay, DateTime.monday - startDay.weekday);
  final out = <AxisSegment>[];
  while (cursor.isBefore(viewEnd) && out.length < 2000) {
    final next = addCalendarDays(cursor, 7);
    final weeks =
        (dayCoord(cursor) - dayCoord(DateTime(1970, 1, 5))).round() ~/ 7;
    final index = ((weeks % 4) + 4) % 4;
    out.add(
      AxisSegment(
        start: cursor,
        end: next,
        lane: AxisLane.week,
        colorIndex: index,
      ),
    );
    cursor = next;
  }
  return out;
}

List<AxisSegment> daySegments(DateTime viewStart, DateTime viewEnd) {
  if (!viewStart.isBefore(viewEnd)) return const [];
  var cursor = dateOnly(viewStart);
  final out = <AxisSegment>[];
  while (cursor.isBefore(viewEnd) && out.length < 800) {
    final next = addCalendarDays(cursor, 1);
    out.add(
      AxisSegment(
        start: cursor,
        end: next,
        lane: AxisLane.day,
        colorIndex: cursor.weekday,
      ),
    );
    cursor = next;
  }
  return out;
}

/// Nice grid values between [min] and [max], inclusive when they land on a step.
List<double> niceGridlines(double min, double max, {int target = 4}) {
  final span = max - min;
  if (span <= 0 || !span.isFinite) return const [];
  final rough = span / target;
  final mag = math.pow(10, (math.log(rough) / math.ln10).floor()).toDouble();
  if (mag == 0 || !mag.isFinite) return const [];
  final residual = rough / mag;
  final nice = residual <= 1.5
      ? 1
      : residual <= 3
      ? 2
      : residual <= 7
      ? 5
      : 10;
  final step = nice * mag;
  if (step <= 0 || !step.isFinite) return const [];
  final startIndex = (min / step).ceil();
  final endIndex = (max / step).floor();
  final out = <double>[];
  for (var i = startIndex; i <= endIndex; i++) {
    final value = i * step;
    if (value >= min && value <= max) out.add(value);
    if (out.length > 8) break;
  }
  return out;
}

/// Where an event label sits relative to its occurrence dot: directly
/// above or directly below it, its left edge flush with the dot's left edge.
///
/// Tried in this order: above keeps the balance line under the dot visible;
/// below is used when above runs off the plot or collides.
enum VertexLabelSide { above, below }

/// Vertical gap between a dot's edge and its label box.
const double vertexLabelGap = 3;

/// Furthest a label may be pushed away from its dot (beyond
/// [vertexLabelGap]) when nothing fits right against it. Such a label stays
/// flush left with the dot and is tied to it by a short leader line.
const double maxVertexLabelOffset = 24;

/// Box for a label of [width] by [height] on [side] of the dot at [center]:
/// left edge at the dot's left edge (`center.dx - radius`), [offset] further
/// away from the dot than the usual [vertexLabelGap].
Rect vertexLabelRect({
  required Offset center,
  required double radius,
  required VertexLabelSide side,
  required double width,
  required double height,
  double offset = 0,
}) {
  final left = center.dx - radius;
  final gap = vertexLabelGap + offset;
  return switch (side) {
    VertexLabelSide.above => Rect.fromLTWH(
      left,
      center.dy - radius - gap - height,
      width,
      height,
    ),
    VertexLabelSide.below => Rect.fromLTWH(
      left,
      center.dy + radius + gap,
      width,
      height,
    ),
  };
}

/// The leader from the dot at [center] to a label [rect] pushed away from
/// it (see [maxVertexLabelOffset]): a thin vertical strip at the dot's x, or
/// null when the label sits right against the dot and needs none.
Rect? vertexLabelLeader({
  required Offset center,
  required double radius,
  required Rect rect,
}) {
  final above = rect.bottom <= center.dy;
  final from = above ? center.dy - radius : center.dy + radius;
  final to = above ? rect.bottom : rect.top;
  if ((to - from).abs() <= vertexLabelGap + 0.5) return null;
  return Rect.fromLTRB(
    center.dx - 0.5,
    math.min(from, to),
    center.dx + 0.5,
    math.max(from, to),
  );
}

/// Horizontal room, in pixels, for the text of a label on [side] of the dot
/// at [center] (flush left with the dot, see [vertexLabelRect]).
///
/// The label runs right from the dot's left edge until the first thing in
/// its row: a label already [occupied], another dot in [anchors], or the
/// [plot]'s right edge. [pad] is the background inset around the text.
/// Returns 0 when nothing readable ([minText]) fits.
double vertexLabelTextBudget({
  required Rect plot,
  required Offset center,
  required double radius,
  required VertexLabelSide side,
  required double labelHeight,
  required double maxText,
  required double minText,
  required double pad,
  required List<Rect> occupied,
  required List<Offset> anchors,
  double offset = 0,
  bool anchorsSortedByX = false,
  RectIndex? occupiedIndex,
  double slack = 0,
  PointGrid? anchorGrid,
}) {
  if (maxText < minText || labelHeight <= 0 || pad < 0) return 0;
  final box = vertexLabelRect(
    center: center,
    radius: radius,
    side: side,
    width: 0,
    height: labelHeight,
    offset: offset,
  );
  final left = box.left;
  if (box.top < plot.top + 1 - slack || box.bottom > plot.bottom - 1 + slack) {
    return 0;
  }
  // [slack] > 0 shrinks the row's top and bottom a hair: the result is then
  // an upper bound on this budget for any taller label on the same side
  // and offset (whose row contains this one, rounding included).
  final row = Rect.fromLTRB(
    left,
    box.top + slack,
    plot.right,
    box.bottom - slack,
  ).inflate(2);
  var limit = plot.right - 1;
  // With [occupiedIndex] (the same rects as [occupied]), only rects that
  // start where they could lower the result are visited: one starting
  // past the room [maxText] needs can't. The checks are order-free.
  final candidates =
      occupiedIndex?.near(
        row.left,
        math.min(row.right, left + pad + maxText + 4),
      ) ??
      occupied;
  for (final other in candidates) {
    if (!other.overlaps(row)) continue;
    // Something already sits where the label starts.
    if (other.left <= left + 1) return 0;
    if (other.left - 3 < limit) limit = other.left - 3;
  }
  // With [anchorsSortedByX], only dots that can matter are visited: those
  // in the row's x range, up to where the room would exceed [maxText]
  // anyway (a dot further right can't lower the result). Same result.
  if (anchorGrid != null) {
    // With [anchorGrid] (the same points as [anchors]): the leftmost dot in
    // the row sets the stop; dots past the room [maxText] needs can't lower
    // the result (it is capped at [maxText]).
    final dx = anchorGrid.minDx(
      row,
      except: center,
      maxX: left + pad + maxText + 4,
    );
    if (dx != null && dx - 3 < limit) limit = dx - 3;
    final budget = limit - left - pad;
    if (budget < minText) return 0;
    return math.min(maxText, budget);
  }
  var from = 0, to = anchors.length;
  if (anchorsSortedByX) {
    from = _anchorLowerBound(anchors, row.left);
    to = _anchorUpperBound(anchors, left + pad + maxText + 4);
  }
  for (var i = from; i < to; i++) {
    final point = anchors[i];
    // Sorted by x, so no later dot can lower [limit] either.
    if (anchorsSortedByX && point.dx - 3 >= limit) break;
    if (point == center || !row.contains(point)) continue;
    // Keep the padded box (see [vertexLabelFits]) clear of other dots.
    final stop = point.dx - 3;
    if (stop < limit) limit = stop;
    if (anchorsSortedByX) break;
  }
  final budget = limit - left - pad;
  if (budget < minText) return 0;
  return math.min(maxText, budget);
}

/// Whether [rect] can be drawn: inside [plot], clear of [occupied] labels
/// and [anchors], and still touching the vertex it names.
bool vertexLabelFits({
  required Rect rect,
  required Rect plot,
  required Offset anchor,
  required double radius,
  required List<Rect> occupied,
  required List<Offset> anchors,
  double attachReach = 10,
  bool anchorsSortedByX = false,
  RectIndex? occupiedIndex,
  PointGrid? anchorGrid,
}) {
  const inset = 1.0;
  if (rect.left < plot.left + inset ||
      rect.top < plot.top + inset ||
      rect.right > plot.right - inset ||
      rect.bottom > plot.bottom - inset) {
    return false;
  }
  final padded = rect.inflate(2);
  // With [occupiedIndex] (the same rects as [occupied]): only rects in
  // the tested x range.
  if (occupiedIndex != null) {
    if (occupiedIndex.anyOverlaps(padded)) return false;
  } else {
    for (final other in occupied) {
      if (padded.overlaps(other)) return false;
    }
  }
  // With [anchorsSortedByX], only dots in the x range the tests below can
  // hit (the padded box, the leader strip) are visited. Same result.
  var from = 0, to = anchors.length;
  if (anchorsSortedByX) {
    from = _anchorLowerBound(
      anchors,
      math.min(padded.left, anchor.dx) - radius - 4,
    );
    to = _anchorUpperBound(
      anchors,
      math.max(padded.right, anchor.dx) + radius + 4,
    );
  }
  if (anchorGrid != null) {
    if (anchorGrid.any(padded)) return false;
  } else {
    for (var i = from; i < to; i++) {
      if (padded.contains(anchors[i])) return false;
    }
  }
  final near = Rect.fromCircle(center: anchor, radius: radius + attachReach);
  if (!rect.inflate(2).overlaps(near)) return false;
  // A label pushed away from its dot: its leader must be clear too.
  final leader = vertexLabelLeader(center: anchor, radius: radius, rect: rect);
  if (leader != null) {
    final strip = leader.inflate(2);
    if (occupiedIndex != null) {
      if (occupiedIndex.anyOverlaps(strip)) return false;
    } else {
      for (final other in occupied) {
        if (strip.overlaps(other)) return false;
      }
    }
    if (anchorGrid != null) {
      if (anchorGrid.any(strip.inflate(radius), except: anchor)) return false;
    } else {
      for (var i = from; i < to; i++) {
        final point = anchors[i];
        if (point != anchor && strip.inflate(radius).contains(point)) {
          return false;
        }
      }
    }
  }
  return true;
}

/// Zoom factor per In/Out button press or +/− key (smooth, small steps).
const double zoomStep = 1.25;

/// View after zooming [visibleDays] by [factor] (>1 zooms out) about the
/// centre of the view starting at [viewStart]. The span is clamped to the
/// zoom limits first, so the centre date stays fixed even at a limit.
({DateTime start, double days}) zoomAboutCenter(
  DateTime viewStart,
  double visibleDays,
  double factor,
) {
  final center = dayCoord(viewStart) + visibleDays / 2;
  final days = (visibleDays * factor)
      .clamp(minVisibleDays, maxVisibleDays)
      .toDouble();
  return (start: dateFromDayCoord(center - days / 2), days: days);
}

/// Whether another zoom step in that direction would change the span.
bool canZoomIn(double visibleDays) => visibleDays > minVisibleDays + 1e-6;
bool canZoomOut(double visibleDays) => visibleDays < maxVisibleDays - 1e-6;

/// Human description of a visible span of [days], e.g. "10 weeks".
String describeSpan(double days) {
  String n(num v, String unit) {
    final r = v.round();
    return '$r $unit${r == 1 ? '' : 's'}';
  }

  if (days < 13.5) return n(days, 'day');
  if (days < 88) return n(days / 7, 'week');
  if (days < 700) return n(days / 30.44, 'month');
  final years = days / 365.25;
  final rounded = (years * 2).round() / 2;
  return rounded == rounded.roundToDouble()
      ? n(rounded, 'year')
      : '${rounded.toStringAsFixed(1)} years';
}

/// Touch scrub: how close (logical px) a drag must start to a dot to scrub
/// its tooltip instead of panning the view.
const double scrubStartRadius = touchVertexHitRadius;

/// Hit radius around a vertex for a finger tap / scrub start (a fingertip
/// target, ~44 logical px) and for a precise mouse click.
const double touchVertexHitRadius = 44;

/// A revealed lane dot's click / tap target radius: 32px across for a
/// mouse, 44px for a finger.
const double mouseDotHitRadius = 16;
const double touchDotHitRadius = 22;
const double mouseVertexHitRadius = 18;

/// Vertex hit radius for a pointer of [kind]: generous for touch / stylus,
/// precise for a mouse or trackpad.
double vertexHitRadius(PointerDeviceKind kind) => switch (kind) {
  PointerDeviceKind.mouse || PointerDeviceKind.trackpad => mouseVertexHitRadius,
  _ => touchVertexHitRadius,
};

/// Extra reach (logical px) around a painted event label that still
/// counts as a tap / hover on it.
const double labelHitSlop = 2;

/// While scrubbing, a finger farther than this from every dot keeps the
/// last tooltip rather than jumping to a distant one.
const double scrubMaxDistance = 96;

/// Index of the point nearest [pos] by 2D distance, or null when there are
/// none or the nearest is farther than [maxDistance]. Ties keep the earlier.
///
/// With [pointsSortedByX] (x non-decreasing) and a finite [maxDistance],
/// only points within [maxDistance] (plus 1px for rounding) in x are
/// visited: any other is farther than [maxDistance], so never the answer.
int? nearestPointIndex(
  List<Offset> points,
  Offset pos, {
  double maxDistance = double.infinity,
  bool pointsSortedByX = false,
}) {
  int? best;
  var bestD = double.infinity;
  var from = 0, to = points.length;
  if (pointsSortedByX && maxDistance.isFinite) {
    from = _anchorLowerBound(points, pos.dx - maxDistance - 1);
    to = _anchorUpperBound(points, pos.dx + maxDistance + 1);
  }
  for (var i = from; i < to; i++) {
    final d = (points[i] - pos).distanceSquared;
    if (d < bestD) {
      bestD = d;
      best = i;
    }
  }
  if (best == null) return null;
  if (maxDistance.isFinite && bestD > maxDistance * maxDistance) return null;
  return best;
}

/// Top-left of a [size] tooltip for a finger at [finger]: centred above it
/// with [lift] clearance so the finger never covers it; flips below when
/// there is no room above; clamped inside [bounds] with [margin].
Offset touchTooltipOrigin({
  required Offset finger,
  required Size size,
  required Size bounds,
  double lift = 56,
  double margin = 4,
}) {
  var left = finger.dx - size.width / 2;
  var top = finger.dy - lift - size.height;
  if (top < margin) top = finger.dy + lift;
  final maxLeft = math.max(margin, bounds.width - size.width - margin);
  final maxTop = math.max(margin, bounds.height - size.height - margin);
  left = left.clamp(margin, maxLeft).toDouble();
  top = top.clamp(margin, maxTop).toDouble();
  return Offset(left, top);
}

/// Min and max closing balance of [points] on or after [seedDate] (the
/// whole loaded series), or null when there are none.
BalanceExtents? balanceExtentsFrom(
  List<BalancePoint> points,
  DateTime seedDate,
) => points.isEmpty ? null : pointIndexOf(points).extentsFrom(seedDate);

/// Height of the day lane when day labels show: two horizontal lines
/// (weekday over numeral).
const double dayLaneLabelHeight = 30;

/// How day cells are labelled on the date axis.
enum DayLabelForm {
  /// "Wed" over "23rd".
  full,

  /// "W" over "23".
  compact,

  /// Numeral only ("23") on every [DayLabelPlan.every]th day; no weekday.
  sparse,
}

class DayLabelPlan {
  const DayLabelPlan(this.form, [this.every = 1]);
  final DayLabelForm form;

  /// Label every Nth day (1 = every day).
  final int every;

  @override
  bool operator ==(Object other) =>
      other is DayLabelPlan && other.form == form && other.every == every;
  @override
  int get hashCode => Object.hash(form, every);
  @override
  String toString() => 'DayLabelPlan($form, every $every)';
}

/// Picks the day label form for [cellWidth] px day cells from measured text
/// widths: [fullWidth] = widest of "Wed" / "28th", [compactWidth] = widest of
/// "W" / "28", [numeralWidth] = widest bare numeral. [pad] is the clearance
/// kept between neighbouring labels. Too narrow even for numerals: label
/// every 2nd, 3rd or 7th day (Mondays) so they never overlap.
DayLabelPlan dayLabelPlan({
  required double cellWidth,
  required double fullWidth,
  required double compactWidth,
  double? numeralWidth,
  double pad = 4,
}) {
  if (cellWidth >= fullWidth + pad) {
    return const DayLabelPlan(DayLabelForm.full);
  }
  if (cellWidth >= compactWidth + pad) {
    return const DayLabelPlan(DayLabelForm.compact);
  }
  final need = (numeralWidth ?? compactWidth) + pad;
  for (final n in const [2, 3, 7]) {
    if (cellWidth * n >= need) return DayLabelPlan(DayLabelForm.sparse, n);
  }
  return const DayLabelPlan(DayLabelForm.sparse, 14);
}

/// Whether [day] carries a label when labelling every [every]th day:
/// Mondays for weekly thinning; otherwise a pan-stable day-number rhythm.
bool dayLabelled(DateTime day, int every) {
  if (every <= 1) return true;
  if (every % 7 == 0) {
    final weeks =
        (dayCoord(day).round() - dayCoord(DateTime(2024, 1, 1)).round()) ~/ 7;
    return day.weekday == DateTime.monday && weeks % (every ~/ 7) == 0;
  }
  return dayCoord(day).round() % every == 0;
}

/// Opacity of the faint day separator lines for [dayPx] pixels per day:
/// none below 10px, fading in linearly to full strength at 16px.
double dayLineOpacity(double dayPx) {
  if (!dayPx.isFinite || dayPx < 10) return 0;
  return ((dayPx - 10) / 6).clamp(0.0, 1.0) * 0.85 + 0.15;
}

/// Which axis a two-finger pinch scales, from the fingers' separation at the
/// start of the pinch.
enum PinchAxis { time, balance, both }

/// Fingers within 30° of vertical scale the balance axis only; within 30° of
/// horizontal, time only; in between (diagonal), both.
PinchAxis pinchAxisFor(Offset separation) {
  final dx = separation.dx.abs(), dy = separation.dy.abs();
  if (dx < 1e-6 && dy < 1e-6) return PinchAxis.time;
  final angle = math.atan2(dy, dx) * 180 / math.pi; // 0 = horizontal
  if (angle >= 60) return PinchAxis.balance;
  if (angle <= 30) return PinchAxis.time;
  return PinchAxis.both;
}

/// [range] widened (if needed) so balance 0 is inside it, with a little
/// headroom past zero so the zero line is not on the plot edge.
BalanceExtents includeZero(BalanceExtents range) {
  if (range.min <= 0 && range.max >= 0) return range;
  final span = math.max(range.max, 0.0) - math.min(range.min, 0.0);
  final pad = span * 0.04;
  return range.min > 0
      ? BalanceExtents(-pad, range.max)
      : BalanceExtents(range.min, pad);
}

/// Where the default balance view puts the $0 line: this fraction of the
/// plot height up from the bottom (so 2/3 of the plot is above zero).
const double zeroAnchorFraction = 1 / 3;

/// Headroom past the data's furthest balance in the default view.
const double zeroAnchorHeadroom = 1.2;

/// Default balance view (opening a stream, first data shown, a currency
/// scale change): zero always sits [zeroAnchorFraction] up the plot.
///
/// The span is 10 currency-scale [unit]s when the data in view
/// ([dataMin]..[dataMax]) fits that way; otherwise it widens (in whole
/// units) just enough for both the max above and the min below zero to
/// fit with a little headroom. A [unit] of 0 or less widens freely.
BalanceExtents currencyScaleRange(double unit, double dataMin, double dataMax) {
  const f = zeroAnchorFraction;
  final hi = math.max(dataMax, 0.0), lo = math.min(dataMin, 0.0);
  final need = math.max(hi / (1 - f), -lo / f) * zeroAnchorHeadroom;
  var span = unit > 0 ? 10 * unit : 0.0;
  if (need > span) span = unit > 0 ? (need / unit).ceilToDouble() * unit : need;
  if (!span.isFinite || span < 1e-9) span = 3;
  return BalanceExtents(-f * span, (1 - f) * span);
}

/// Half-size of the opening-balance diamond for an event dot [radius]:
/// a touch larger so it reads as the start of the line.
double seedVertexRadius(double radius) => math.max(4.0, radius + 1.8);

/// Leader line from a vertex label box [rect] to its dot at [center] with
/// [radius]: from the nearest point on the box to the dot's edge. Null when
/// the label sits right against the dot (gap under [minGap]) or covers it.
(Offset, Offset)? labelLeader(
  Rect rect,
  Offset center,
  double radius, {
  double minGap = 4,
}) {
  final from = Offset(
    center.dx.clamp(rect.left, rect.right).toDouble(),
    center.dy.clamp(rect.top, rect.bottom).toDouble(),
  );
  final d = center - from;
  final dist = d.distance;
  if (dist <= radius + minGap) return null;
  final to = center - d / dist * (radius + 1);
  return (from, to);
}

/// All occurrences on one calendar day, drawn as a single vertex.
class DayGroup {
  DayGroup(this.day, this.all);
  final DateTime day;

  /// Every occurrence that day, in series order (skipped ones included).
  final List<Occurrence> all;

  // The derived values below are computed once per group (groups are
  // cached per series and read on every frame); [all] is never changed
  // after construction.

  /// Occurrences that count (not skipped).
  late final List<Occurrence> active = List.unmodifiable([
    for (final o in all)
      if (!o.skipped) o,
  ]);

  /// Every occurrence that day is skipped: drawn hollow / faint.
  bool get allSkipped => active.isEmpty;

  /// Badge number: active occurrences, or all of them when all are skipped.
  int get count => allSkipped ? all.length : active.length;

  /// Net of the counted occurrences (skipped ones when all are skipped).
  /// Transfers between combined streams ([Occurrence.netted]) net out.
  late final double net = (allSkipped ? all : active).fold(
    0.0,
    (sum, o) => o.netted ? sum : sum + o.signedDelta.toDouble(),
  );

  late final bool hasCredit = active.any(
    (o) => !o.netted && o.signedDelta.toDouble() > 0,
  );
  late final bool hasDebit = active.any(
    (o) => !o.netted && o.signedDelta.toDouble() < 0,
  );

  /// The other streams (combined view) with occurrences on this day.
  Set<String> get otherStreams => {for (final o in all) ?o.streamId};

  /// Both money in and out that day.
  bool get mixed => hasCredit && hasDebit;
}

/// Groups occurrences by calendar day (DST-safe), keeping first-seen order
/// within a day; days ascending.
List<DayGroup> groupByDay(Iterable<Occurrence> occurrences) {
  if (occurrences is List<Occurrence>) {
    return _dayGroups[occurrences] ??= _groupByDay(occurrences);
  }
  return _groupByDay(occurrences);
}

/// [groupByDay] per occurrences list (the chart groups on every frame).
final _dayGroups = Expando<List<DayGroup>>('DayGroups');

List<DayGroup> _groupByDay(Iterable<Occurrence> occurrences) {
  final byDay = <DateTime, List<Occurrence>>{};
  for (final o in occurrences) {
    byDay.putIfAbsent(dateOnly(o.date), () => []).add(o);
  }
  final days = byDay.keys.toList()..sort();
  return [for (final d in days) DayGroup(d, byDay[d]!)];
}

/// The index range `[start, end)` of [groups] (days ascending, as from
/// [groupByDay]) that pass the chart's day filter: on or after [seed], the
/// day ending after [from], and not after [to]. The same as testing every
/// group (each condition is monotone in the day), by binary search.
(int, int) dayGroupRange(
  List<DayGroup> groups, {
  required DateTime seed,
  required DateTime from,
  required DateTime to,
}) {
  int firstWhere(int lo, bool Function(DayGroup g) test) {
    var hi = groups.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (test(groups[mid])) {
        hi = mid;
      } else {
        lo = mid + 1;
      }
    }
    return lo;
  }

  final start = firstWhere(
    0,
    (g) => !g.day.isBefore(seed) && addCalendarDays(g.day, 1).isAfter(from),
  );
  final end = firstWhere(start, (g) => g.day.isAfter(to));
  return (start, end);
}

/// The labelled dots of one paint, for the "too close to a labelled dot"
/// check: a dot is crowded when one added before is closer than [gapX]
/// in x and [gapY] in y (both strictly). Kept in a grid of gapX x gapY
/// cells so a check looks at the nearby cells, not every dot; two cells
/// each way (one would do in exact arithmetic) so float rounding at a
/// cell edge never misses one. Same answer as testing every added dot.
class LabelCrowding {
  LabelCrowding({required this.gapX, required this.gapY});

  final double gapX, gapY;
  final _cells = <(int, int), List<Offset>>{};

  (int, int) _cell(Offset p) => ((p.dx / gapX).floor(), (p.dy / gapY).floor());

  bool crowded(Offset p) {
    final (cx, cy) = _cell(p);
    for (var c = cx - 2; c <= cx + 2; c++) {
      for (var r = cy - 2; r <= cy + 2; r++) {
        final cell = _cells[(c, r)];
        if (cell == null) continue;
        for (final at in cell) {
          if ((p.dx - at.dx).abs() < gapX && (p.dy - at.dy).abs() < gapY) {
            return true;
          }
        }
      }
    }
    return false;
  }

  void add(Offset p) => (_cells[_cell(p)] ??= []).add(p);
}

/// Points bucketed into 16 px x columns, each sorted by y, so "a point
/// inside this rect" is a few binary searches instead of a scan of every
/// point in the x range. Uses [Rect.contains] semantics exactly;
/// non-finite points are left out (no finite rect contains them).
class PointGrid {
  PointGrid(Iterable<Offset> points) {
    final finite = [
      for (final p in points)
        if (p.dx.isFinite && p.dy.isFinite) p,
    ];
    if (finite.isEmpty) return;
    var lo = finite.first.dx, hi = lo;
    for (final p in finite) {
      if (p.dx < lo) lo = p.dx;
      if (p.dx > hi) hi = p.dx;
    }
    _base = (lo / _w).floor();
    _cols = List.generate((hi / _w).floor() - _base + 1, (_) => <Offset>[]);
    for (final p in finite) {
      _cols[(p.dx / _w).floor() - _base].add(p);
    }
    for (final col in _cols) {
      col.sort((a, b) => a.dy.compareTo(b.dy));
    }
  }

  static const double _w = 16;
  int _base = 0;
  List<List<Offset>> _cols = const [];

  /// First index in [col] with dy >= [y].
  static int _lower(List<Offset> col, double y) {
    var lo = 0, hi = col.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (col[mid].dy < y) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  (int, int) _colRange(double left, double right) {
    final a = math.max((left / _w).floor() - _base, 0);
    final b = math.min((right / _w).floor() - _base, _cols.length - 1);
    return (a, b);
  }

  /// Whether some point other than [except] lies in [r].
  bool any(Rect r, {Offset? except}) {
    if (!(r.left <= r.right) || !(r.top <= r.bottom)) return false;
    final (a, b) = _colRange(r.left, r.right);
    for (var c = a; c <= b; c++) {
      final col = _cols[c];
      for (var i = _lower(col, r.top); i < col.length; i++) {
        final p = col[i];
        if (p.dy >= r.bottom) break;
        if (p != except && r.contains(p)) return true;
      }
    }
    return false;
  }

  /// The smallest dx of a point other than [except] in [r], looking only
  /// at points with dx <= [maxX] (plus the rest of their column); null when
  /// there is none.
  double? minDx(Rect r, {Offset? except, double maxX = double.infinity}) {
    if (!(r.left <= r.right) || !(r.top <= r.bottom)) return null;
    final (a, b) = _colRange(r.left, math.min(r.right, maxX));
    for (var c = a; c <= b; c++) {
      final col = _cols[c];
      double? best;
      for (var i = _lower(col, r.top); i < col.length; i++) {
        final p = col[i];
        if (p.dy >= r.bottom) break;
        if (p != except && r.contains(p) && (best == null || p.dx < best)) {
          best = p.dx;
        }
      }
      // Columns are disjoint and increasing in x: the first hit is the min.
      if (best != null) return best;
    }
    return null;
  }
}

/// Rects bucketed by x column, for "which placed labels can touch this
/// x range" without scanning them all. [near] may yield a rect more than
/// once and yields every added rect whose x extent meets the range (one
/// spare column each side for rounding); callers keep their own exact
/// tests, so only answers that don't depend on order or repeats use it.
class RectIndex {
  RectIndex([Iterable<Rect> rects = const []]) {
    rects.forEach(add);
  }

  static const _w = 64.0;
  final _cols = <int, List<Rect>>{};

  void add(Rect r) {
    final a = (r.left / _w).floor(), b = (r.right / _w).floor();
    for (var c = a; c <= b; c++) {
      (_cols[c] ??= []).add(r);
    }
  }

  Iterable<Rect> near(double left, double right) => [
    for (var c = (left / _w).floor() - 1; c <= (right / _w).floor() + 1; c++)
      ...?_cols[c],
  ];

  /// Whether any rect near `[r.left, r.right]` overlaps [r].
  bool anyOverlaps(Rect r) {
    final b = (r.right / _w).floor() + 1;
    for (var c = (r.left / _w).floor() - 1; c <= b; c++) {
      final col = _cols[c];
      if (col == null) continue;
      for (final other in col) {
        if (r.overlaps(other)) return true;
      }
    }
    return false;
  }
}

/// First index in [items] (sorted by [xOf], non-decreasing) whose x is
/// `>= x`.
int lowerBoundByX<T>(List<T> items, double Function(T item) xOf, double x) {
  var lo = 0, hi = items.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (xOf(items[mid]) < x) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

/// First index in [items] (sorted by [xOf], non-decreasing) whose x is
/// `> x`.
int upperBoundByX<T>(List<T> items, double Function(T item) xOf, double x) {
  var lo = 0, hi = items.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (xOf(items[mid]) <= x) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

double _dx(Offset o) => o.dx;

int _anchorLowerBound(List<Offset> anchors, double x) =>
    lowerBoundByX(anchors, _dx, x);

int _anchorUpperBound(List<Offset> anchors, double x) =>
    upperBoundByX(anchors, _dx, x);

/// Whether [items] are in non-decreasing x order.
bool sortedByX<T>(List<T> items, double Function(T item) xOf) {
  for (var i = 1; i < items.length; i++) {
    if (xOf(items[i]) < xOf(items[i - 1])) return false;
  }
  return true;
}

/// Width of the label's count chip around a number [textWidth] wide:
/// at least round (min 18), with 5px side padding.
double countPillWidth(double textWidth) => math.max(18, textWidth + 10);

/// Px between the seed and Today lines when they fall on the same day.
const double markerGap = 3;

/// Duration of the eased zoom-button transitions (time and balance axes).
const Duration zoomEaseDuration = Duration(milliseconds: 280);

/// Double-tap zoom ease (time and balance together, easeInOutCubic).
const Duration doubleTapZoomDuration = Duration(milliseconds: 400);

/// Visible span at [t] between [fromDays] and [toDays], geometric.
double lerpVisibleDays(double fromDays, double toDays, double t) =>
    math.exp(math.log(fromDays) + (math.log(toDays) - math.log(fromDays)) * t);

/// Year row label: "2026", or "’26" when narrow; blank when even that won't fit.
String yearLabel(int year, double width) {
  if (width >= 34) return '$year';
  if (width >= 22) return '\u2019${'${year % 100}'.padLeft(2, '0')}';
  return '';
}

const _monthNames = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

/// Month row label: full name, 3-letter, or single letter by width.
String monthLabel(DateTime month, double width) {
  final name = _monthNames[month.month - 1];
  if (width >= name.length * 7.0 + 8) return name;
  if (width >= 30) return name.substring(0, 3);
  if (width >= 12) return name.substring(0, 1);
  return '';
}

/// Week row label: always the ISO week number of the week starting
/// [monday], never a date (dates read as days). "Week 42" when it fits,
/// else "W42", else blank. A bare "42" is never used: it reads as a day.
/// [measure] gives a label's painted width; without it a rough estimate
/// (about 8.5px per character) is used.
String weekLabel(
  DateTime monday,
  double width, {
  double Function(String text)? measure,
}) {
  final n = isoWeekNumber(monday);
  final fits = measure ?? (String t) => t.length * 8.5;
  for (final label in ['Week $n', 'W$n']) {
    if (fits(label) <= width) return label;
  }
  return '';
}

/// ISO 8601 week number (1-53) of [date]: weeks start Monday and week 1
/// holds the year's first Thursday.
int isoWeekNumber(DateTime date) {
  final d = DateTime.utc(date.year, date.month, date.day);
  final thursday = d.add(Duration(days: DateTime.thursday - d.weekday));
  final jan1 = DateTime.utc(thursday.year);
  return thursday.difference(jan1).inDays ~/ 7 + 1;
}

/// Where a double-tap at ([fx], [fy]) of the plot (0..1 from the left /
/// top) takes the view: time zoomed in 2x with the tapped instant at the
/// centre, and the balance range (same span) centred on the tapped balance.
({double startCoord, double days, BalanceExtents y}) doubleTapZoomTarget({
  required double startCoord,
  required double days,
  required BalanceExtents y,
  required double fx,
  required double fy,
}) {
  final at = startCoord + fx.clamp(0.0, 1.0) * days;
  final next = (days / 2).clamp(minVisibleDays, maxVisibleDays).toDouble();
  final span = y.max - y.min;
  final balance = y.max - fy.clamp(0.0, 1.0) * span;
  return (
    startCoord: at - next / 2,
    days: next,
    y: BalanceExtents(balance - span / 2, balance + span / 2),
  );
}

/// Widest balance window the timeline keeps loaded (3x the widest view).
const int maxDataWindowDays = 3 * 12785;

/// The loaded balance window `[from, to]` after viewing [days] from
/// [start]: grows by a buffer when the view nears an edge. The window only
/// grows while panning and every growth refetches all of it, so past
/// [maxDataWindowDays] it starts over around the view (the server also
/// rejects spans over ~200 years).
(DateTime, DateTime) nextDataWindow(
  DateTime from,
  DateTime to,
  DateTime start,
  double days,
) {
  final viewEnd = addDays(start, days);
  final bufferDays = math.min(365, math.max(14, days.ceil()));
  if (!dateOnly(start).isAfter(addCalendarDays(from, bufferDays))) {
    from = addCalendarDays(start, -bufferDays * 2);
  }
  if (!dateOnly(viewEnd).isBefore(addCalendarDays(to, -bufferDays))) {
    to = addCalendarDays(viewEnd, bufferDays * 2);
  }
  if (to.difference(from).inDays > maxDataWindowDays) {
    from = addCalendarDays(start, -bufferDays * 2);
    to = addCalendarDays(viewEnd, bufferDays * 2);
  }
  return (from, to);
}
