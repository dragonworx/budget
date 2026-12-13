import 'package:clock/clock.dart';
import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../../theme/app_theme.dart';
import '../../widgets/money_text.dart';
import '../timeline/lod.dart' show decimalCents;
import '../timeline/occurrence_dates.dart';
import '../timeline/zoom_level.dart' show dateOnly;

/// Inclusive last day used when the list is on All time: 5 years past
/// today, matching the timeline charts' open-ended horizon.
const int allTimeTotalsHorizonDays = 1825;

/// Money in / out for the transactions that fire in a date range.
///
/// [inCents] and [outCents] are ≥ 0 (out is the absolute amount leaving).
/// [netCents] is in − out (positive: net in).
class RangeMoneyTotals {
  const RangeMoneyTotals({required this.inCents, required this.outCents});

  static const zero = RangeMoneyTotals(inCents: 0, outCents: 0);

  final int inCents;
  final int outCents;
  int get netCents => inCents - outCents;

  @override
  bool operator ==(Object other) =>
      other is RangeMoneyTotals &&
      other.inCents == inCents &&
      other.outCents == outCents;

  @override
  int get hashCode => Object.hash(inCents, outCents);
}

/// Sums every occurrence of [items] in [rangeStart]..[rangeEnd]
/// (inclusive). Both null is All time: from the earliest start through
/// [allTimeTotalsHorizonDays] after today.
///
/// Sync pins are excluded (they are balance adjustments, not in/out),
/// matching category totals. Transfers count as a credit or debit on
/// this stream. Hidden / eye-off series are skipped unless [included]
/// says otherwise. Skipped occurrence dates are omitted.
RangeMoneyTotals rangeMoneyTotals(
  Iterable<BudgetEvent> items, {
  DateTime? rangeStart,
  DateTime? rangeEnd,
  DateTime? now,
  Set<DateTime> Function(String eventId)? skipsFor,
  bool Function(BudgetEvent event)? included,
}) {
  final today = dateOnly(now ?? clock.now());
  DateTime? earliest;
  for (final t in items) {
    final d = dateOnly(t.startDate);
    if (earliest == null || d.isBefore(earliest)) earliest = d;
  }
  final lo = rangeStart != null ? dateOnly(rangeStart) : (earliest ?? today);
  final hi = rangeEnd != null
      ? dateOnly(rangeEnd)
      : DateTime(today.year, today.month, today.day + allTimeTotalsHorizonDays);

  var inCents = 0;
  var outCents = 0;
  for (final t in items) {
    if (t.isSync) continue;
    if (!(included?.call(t) ?? t.active)) continue;
    final skips = skipsFor?.call(t.id) ?? const <DateTime>{};
    for (final d in occurrenceDatesIn(t, lo, hi)) {
      final day = dateOnly(d);
      if (skips.contains(day)) continue;
      final cents = decimalCents(t.signedAmountOn(day));
      if (cents > 0) {
        inCents += cents;
      } else if (cents < 0) {
        outCents += -cents;
      }
    }
  }
  return RangeMoneyTotals(inCents: inCents, outCents: outCents);
}

/// Labels and amounts in the list totals footer are 1.5× [labelSmall].
const double rangeTotalsFontScale = 1.5;

/// [labelSmall] scaled by [rangeTotalsFontScale].
TextStyle rangeTotalsTextStyle(TextStyle? labelSmall) {
  final base = labelSmall ?? const TextStyle(fontSize: 11);
  return base.copyWith(fontSize: (base.fontSize ?? 11) * rangeTotalsFontScale);
}

/// Compact In / Out / Net bar for the transactions list. Always fits at
/// 320px (labels and figures scale down if needed).
class EventsRangeTotals extends StatelessWidget {
  const EventsRangeTotals({super.key, required this.totals});

  final RangeMoneyTotals totals;

  @override
  Widget build(BuildContext context) {
    final style = rangeTotalsTextStyle(Theme.of(context).textTheme.labelSmall);
    final netColor = totals.netCents == 0
        ? AppTheme.textMuted
        : totals.netCents > 0
        ? AppTheme.creditColor
        : AppTheme.debitColor;
    return Padding(
      key: const ValueKey('events-range-totals'),
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
      child: LayoutBuilder(
        builder: (context, c) {
          final width = c.maxWidth.isFinite ? c.maxWidth : 296.0;
          return FittedBox(
            fit: BoxFit.scaleDown,
            child: SizedBox(
              width: width,
              child: Row(
                children: [
                  Expanded(
                    child: _cell(
                      style,
                      key: 'events-range-totals-in',
                      label: 'In',
                      signedCents: totals.inCents,
                      color: AppTheme.creditColor,
                    ),
                  ),
                  Expanded(
                    child: _cell(
                      style,
                      key: 'events-range-totals-out',
                      label: 'Out',
                      signedCents: -totals.outCents,
                      color: AppTheme.debitColor,
                    ),
                  ),
                  Expanded(
                    child: _cell(
                      style,
                      key: 'events-range-totals-net',
                      label: 'Net',
                      signedCents: totals.netCents,
                      color: netColor,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _cell(
    TextStyle? style, {
    required String key,
    required String label,
    required int signedCents,
    required Color color,
  }) {
    final text = formatSignedAmount(signedCents / 100);
    return Semantics(
      label: '$label $text',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style?.copyWith(color: AppTheme.textMuted),
          ),
          // A wide figure ("−$3.89M" at a large text size) shrinks to fit
          // its third of the bar instead of losing its end to an ellipsis.
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              text,
              key: ValueKey(key),
              maxLines: 1,
              style: style?.copyWith(color: color, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }
}
