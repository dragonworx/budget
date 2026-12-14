import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart' hide TextDirection;

import '../features/timeline/date_range.dart';
import '../features/timeline/zoom_level.dart' show dateOnly;
import '../theme/app_theme.dart';
import 'app_menu_anchor.dart';

/// Compact dropdown for the shared date range. The menu lists only the
/// named presets; Custom is only the closed label when the current dates
/// do not match one. Optional muted dates sit beside the label when there
/// is room, and are dropped first at tight widths. Daily always shows the
/// selected date plus previous / next / Today controls.
class DateRangePresetControl extends StatelessWidget {
  const DateRangePresetControl({
    super.key,
    required this.range,
    required this.onChanged,
    this.onPicked,
    this.showDates = true,
  });

  final DateRange range;

  /// Daily's previous / next / Today controls (and a menu pick when
  /// [onPicked] is not set).
  final ValueChanged<DateRange> onChanged;

  /// A preset chosen from the menu: the user's choice, which the owner
  /// remembers. Falls back to [onChanged].
  final ValueChanged<DateRange>? onPicked;

  /// When false, only the preset name is shown (no date suffix). Daily
  /// still shows its date on the navigation row.
  final bool showDates;

  @override
  Widget build(BuildContext context) {
    final dropdown = _dropdown(context);
    if (!range.isDaily || range.start == null) return dropdown;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [dropdown, _dailyNav(context)],
    );
  }

  Widget _dropdown(BuildContext context) {
    final label = range.preset.label;
    // Daily shows the date on the nav row, so the closed dropdown stays
    // just "Daily" even when there is room for a suffix.
    final dates = range.isDaily ? null : _dateSuffix(range);
    return LayoutBuilder(
      builder: (context, c) {
        final style = Theme.of(context).textTheme.bodyMedium;
        final muted = style?.copyWith(color: AppTheme.textMuted);
        final suffix = dates == null ? '' : '  $dates';
        final fullW = _textWidth(
          '$label$suffix',
          style,
          MediaQuery.textScalerOf(context),
        );
        final bounded = c.maxWidth.isFinite;
        final show =
            showDates && dates != null && bounded && c.maxWidth >= fullW + 22;
        final text = Text.rich(
          TextSpan(
            children: [
              TextSpan(text: label, style: style),
              if (show) TextSpan(text: suffix, style: muted),
            ],
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          softWrap: false,
        );
        return AppMenuAnchor(
          key: const ValueKey('date-range-preset'),
          menuChildren: [
            for (final p in DateRangePreset.menu)
              MenuItemButton(
                onPressed: () =>
                    (onPicked ?? onChanged)(DateRange.fromPreset(p)),
                trailingIcon: range.preset == p
                    ? const Icon(Icons.check_rounded, size: 18)
                    : null,
                child: Text(p.label),
              ),
          ],
          builder: (context, controller, _) => Semantics(
            button: true,
            label: 'Date range',
            value: label,
            child: Tooltip(
              message: 'Date range',
              child: InkWell(
                onTap: () =>
                    controller.isOpen ? controller.close() : controller.open(),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 6,
                  ),
                  child: Row(
                    mainAxisSize: bounded ? MainAxisSize.max : MainAxisSize.min,
                    children: [
                      if (bounded) Expanded(child: text) else text,
                      const SizedBox(width: 2),
                      const Icon(Icons.expand_more_rounded, size: 18),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _dailyNav(BuildContext context) {
    final day = dateOnly(range.start!);
    final today = dateOnly(clock.now());
    final isToday = day == today;
    final formatted = DateFormat('EEE d MMM y').format(day);
    final label = isToday ? 'Today · $formatted' : formatted;
    final theme = Theme.of(context);
    return Row(
      children: [
        IconButton(
          key: const ValueKey('date-range-prev-day'),
          tooltip: 'Previous day',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.chevron_left_rounded),
          onPressed: () => onChanged(range.shiftDays(-1)),
        ),
        Expanded(
          child: Text(
            label,
            key: const ValueKey('date-range-daily-date'),
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium,
          ),
        ),
        TextButton(
          key: const ValueKey('date-range-today'),
          onPressed: isToday
              ? null
              : () => onChanged(DateRange.fromPreset(DateRangePreset.daily)),
          child: const Text('Today'),
        ),
        IconButton(
          key: const ValueKey('date-range-next-day'),
          tooltip: 'Next day',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.chevron_right_rounded),
          onPressed: () => onChanged(range.shiftDays(1)),
        ),
      ],
    );
  }

  static String? _dateSuffix(DateRange range) {
    if (range.isAllTime) return null;
    final start = range.start, end = range.end;
    if (start == null || end == null) return null;
    final fmt = DateFormat('d MMM y');
    if (start == end) return fmt.format(start);
    return '${fmt.format(start)}–${fmt.format(end)}';
  }

  /// Width of [text] as the [Text] will draw it: at the user's text size,
  /// or a larger size would show dates that do not fit and ellipsize the
  /// preset's name.
  static double _textWidth(String text, TextStyle? style, TextScaler scaler) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: 1,
      textDirection: TextDirection.ltr,
      textScaler: scaler,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }
}
