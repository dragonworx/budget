import 'package:clock/clock.dart';

import '../../data/models.dart';
import '../../state/app_prefs.dart';
import 'zoom_level.dart' show dateOnly;

/// Named periods for the shared timeline / charts / Events list range.
///
/// [custom] is never a menu item: it is only the closed-dropdown label
/// when the current dates do not match a named preset.
enum DateRangePreset {
  allTime,
  daily,
  thisWeek,
  lastWeek,
  thisMonth,
  lastMonth,
  lastThreeMonths,
  custom;

  /// Labels, matching the menu order (Custom is not listed).
  String get label => switch (this) {
    DateRangePreset.allTime => 'All time',
    DateRangePreset.daily => 'Daily',
    DateRangePreset.thisWeek => 'This week',
    DateRangePreset.lastWeek => 'Last week',
    DateRangePreset.thisMonth => 'This month',
    DateRangePreset.lastMonth => 'Last month',
    DateRangePreset.lastThreeMonths => 'Last three months',
    DateRangePreset.custom => 'Custom',
  };

  /// The named presets, in menu order.
  static const menu = [
    DateRangePreset.allTime,
    DateRangePreset.daily,
    DateRangePreset.thisWeek,
    DateRangePreset.lastWeek,
    DateRangePreset.thisMonth,
    DateRangePreset.lastMonth,
    DateRangePreset.lastThreeMonths,
  ];

  static DateRangePreset? tryParse(String? raw) {
    if (raw == null) return null;
    for (final p in DateRangePreset.values) {
      if (p.name == raw) return p;
    }
    return null;
  }
}

/// Inclusive day range plus the preset that produced it.
///
/// [start] and [end] are null only for [DateRangePreset.allTime].
class DateRange {
  const DateRange({this.start, this.end, required this.preset});

  /// No start and no end: the timeline band is cleared.
  static const allTime = DateRange(preset: DateRangePreset.allTime);

  final DateTime? start;
  final DateTime? end;
  final DateRangePreset preset;

  bool get isAllTime =>
      preset == DateRangePreset.allTime || (start == null && end == null);

  bool get isDaily => preset == DateRangePreset.daily;

  /// The single day of a Daily range (null otherwise).
  DateTime? get day => isDaily && start != null ? dateOnly(start!) : null;

  /// Daily, shifted by [days] calendar days. Other presets are ignored.
  DateRange shiftDays(int days) {
    final d = day ?? dateOnly(clock.now());
    return DateRange.forDay(DateTime(d.year, d.month, d.day + days));
  }

  /// A named preset (including All time) resolved from [now] (or
  /// [clock.now]). [custom] is rejected — use [fromDates].
  factory DateRange.fromPreset(DateRangePreset preset, [DateTime? now]) {
    if (preset == DateRangePreset.custom) {
      throw ArgumentError.value(preset, 'preset', 'use DateRange.fromDates');
    }
    if (preset == DateRangePreset.allTime) return DateRange.allTime;
    final period = periodOf(preset, now);
    return DateRange(start: period.start, end: period.end, preset: preset);
  }

  /// A single calendar day, labelled Daily.
  factory DateRange.forDay(DateTime day) {
    final d = dateOnly(day);
    return DateRange(start: d, end: d, preset: DateRangePreset.daily);
  }

  /// Explicit inclusive dates. If they exactly equal a named preset's
  /// current period (from [now]), that preset is used; a single day is
  /// Daily; otherwise Custom.
  factory DateRange.fromDates(DateTime start, DateTime end, [DateTime? now]) {
    final a = dateOnly(start);
    final b = dateOnly(end);
    final lo = a.isBefore(b) ? a : b;
    final hi = a.isBefore(b) ? b : a;
    for (final p in DateRangePreset.menu) {
      if (p == DateRangePreset.allTime) continue;
      // Daily's current period is today; other single days are handled below.
      if (p == DateRangePreset.daily) continue;
      final period = periodOf(p, now);
      if (period.start == lo && period.end == hi) {
        return DateRange(start: lo, end: hi, preset: p);
      }
    }
    if (lo == hi) return DateRange.forDay(lo);
    return DateRange(start: lo, end: hi, preset: DateRangePreset.custom);
  }

  @override
  bool operator ==(Object other) =>
      other is DateRange &&
      other.preset == preset &&
      other.start == start &&
      other.end == end;

  @override
  int get hashCode => Object.hash(preset, start, end);

  @override
  String toString() => isAllTime
      ? 'DateRange.allTime'
      : 'DateRange($preset, ${formatDate(start!)}..${formatDate(end!)})';
}

/// Inclusive start/end of a named, bounded preset, from [now] (or
/// [clock.now]). Weeks start Monday and end Sunday. "Last …" periods are
/// previous full calendar periods, not rolling.
({DateTime start, DateTime end}) periodOf(
  DateRangePreset preset, [
  DateTime? now,
]) {
  final today = dateOnly(now ?? clock.now());
  switch (preset) {
    case DateRangePreset.daily:
      return (start: today, end: today);
    case DateRangePreset.thisWeek:
      final start = _mondayOnOrBefore(today);
      return (start: start, end: _addCalendarDays(start, 6));
    case DateRangePreset.lastWeek:
      final start = _addCalendarDays(_mondayOnOrBefore(today), -7);
      return (start: start, end: _addCalendarDays(start, 6));
    case DateRangePreset.thisMonth:
      return (
        start: DateTime(today.year, today.month, 1),
        end: DateTime(today.year, today.month + 1, 0),
      );
    case DateRangePreset.lastMonth:
      final start = DateTime(today.year, today.month - 1, 1);
      return (start: start, end: DateTime(start.year, start.month + 1, 0));
    case DateRangePreset.lastThreeMonths:
      final start = DateTime(today.year, today.month - 3, 1);
      return (start: start, end: DateTime(today.year, today.month, 0));
    case DateRangePreset.allTime:
    case DateRangePreset.custom:
      throw ArgumentError.value(preset, 'preset', 'has no fixed period');
  }
}

DateTime _mondayOnOrBefore(DateTime day) =>
    _addCalendarDays(day, -(day.weekday - DateTime.monday));

DateTime _addCalendarDays(DateTime day, int days) =>
    DateTime(day.year, day.month, day.day + days);

/// What is kept of a [DateRange] (this browser's local storage and the
/// server's copy, `/api/prefs`): the preset's name, plus the inclusive
/// dates of Custom and Daily (`YYYY-MM-DD`; Daily is one day). Relative
/// presets keep no dates: they are worked out again when read.
class StoredDateRange {
  const StoredDateRange(this.preset, {this.from, this.to});

  factory StoredDateRange.of(DateRange range) {
    final keepDates =
        (range.preset == DateRangePreset.custom ||
            range.preset == DateRangePreset.daily) &&
        range.start != null &&
        range.end != null;
    return keepDates
        ? StoredDateRange(
            range.preset,
            from: formatDate(range.start!),
            to: formatDate(range.end!),
          )
        : StoredDateRange(range.preset);
  }

  final DateRangePreset preset;
  final String? from;
  final String? to;

  /// The server's JSON (`{"preset", "from", "to"}`); null when missing or
  /// not a known preset.
  static StoredDateRange? fromJson(Object? json) {
    if (json is! Map) return null;
    final preset = DateRangePreset.tryParse(json['preset']?.toString());
    if (preset == null) return null;
    String? day(Object? v) => v is String && v.isNotEmpty ? v : null;
    return StoredDateRange(
      preset,
      from: day(json['from']),
      to: day(json['to']),
    );
  }

  Map<String, Object?> toJson() => {
    'preset': preset.name,
    'from': from,
    'to': to,
  };

  /// This browser's copy; null when nothing (or an unknown preset) is
  /// stored.
  static StoredDateRange? load({AppPrefs prefs = appPrefs}) {
    final preset = DateRangePreset.tryParse(
      prefs.getString(PrefKeys.dateRangePreset),
    );
    if (preset == null) return null;
    return StoredDateRange(
      preset,
      from: prefs.getString(PrefKeys.dateRangeCustomFrom),
      to: prefs.getString(PrefKeys.dateRangeCustomTo),
    );
  }

  void save({AppPrefs prefs = appPrefs}) {
    prefs.setString(PrefKeys.dateRangePreset, preset.name);
    final f = from, t = to;
    if (f != null && t != null) {
      prefs.setString(PrefKeys.dateRangeCustomFrom, f);
      prefs.setString(PrefKeys.dateRangeCustomTo, t);
    } else {
      prefs.remove(PrefKeys.dateRangeCustomFrom);
      prefs.remove(PrefKeys.dateRangeCustomTo);
    }
  }

  /// The range to show. Relative presets are recomputed from [now] (or
  /// [clock.now]); Custom and Daily come back as their exact dates.
  /// Unusable dates give All time, except Daily, which becomes today.
  DateRange resolve({DateTime? now}) {
    if (preset != DateRangePreset.custom && preset != DateRangePreset.daily) {
      return DateRange.fromPreset(preset, now);
    }
    final fallback = preset == DateRangePreset.daily
        ? DateRange.fromPreset(DateRangePreset.daily, now)
        : DateRange.allTime;
    final f = from, t = to;
    if (f == null || t == null) return fallback;
    try {
      if (preset == DateRangePreset.daily) {
        return DateRange.forDay(parseDate(f));
      }
      return DateRange.fromDates(parseDate(f), parseDate(t), now);
    } on FormatException {
      return fallback;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is StoredDateRange &&
      other.preset == preset &&
      other.from == from &&
      other.to == to;

  @override
  int get hashCode => Object.hash(preset, from, to);

  @override
  String toString() => 'StoredDateRange(${toJson()})';
}

/// Persist [range] on this device. Relative presets store only the name;
/// Custom and Daily also store their dates (Daily is one day).
void saveDateRange(DateRange range, {AppPrefs prefs = appPrefs}) =>
    StoredDateRange.of(range).save(prefs: prefs);

/// Restore the last chosen preset. Relative presets are recomputed from
/// [now] (or [clock.now]); a stored Custom or Daily range is restored as
/// those exact dates. Invalid or missing storage is All time, except a
/// Daily preset with no date, which becomes today.
DateRange loadDateRange({AppPrefs prefs = appPrefs, DateTime? now}) =>
    StoredDateRange.load(prefs: prefs)?.resolve(now: now) ?? DateRange.allTime;
