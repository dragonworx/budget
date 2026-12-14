import 'dart:async';
import 'dart:math' as math;

import 'package:budget_recurrence/budget_recurrence.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../loans/loan_display.dart';
import '../../widgets/eye_icons.dart';
import '../../boot/kb_hotspot.dart';
import '../../boot/page_stub.dart'
    if (dart.library.js_interop) '../../boot/page_web.dart';
import '../../data/api_client.dart';
import '../../data/models.dart';
import '../../state/providers.dart';
import '../../theme/app_theme.dart';
import '../../widgets/stream_icon.dart';
import '../../widgets/confirm_dialog.dart';
import '../../state/realtime_providers.dart';
import '../../widgets/category_dropdown.dart';
import '../../widgets/date_range_preset_control.dart';
import '../timeline/date_range.dart';
import '../../widgets/money_text.dart';
import '../../widgets/ui.dart';
import '../timeline/occurrence_dates.dart';
import '../timeline/occurrence_info.dart';
import '../timeline/stack_lanes.dart';
import '../timeline/zoom_level.dart';
import 'editor_outcome.dart';
import 'event_editor.dart';
import 'event_type_buttons.dart';
import 'event_types.dart';
import 'range_totals.dart';
import 'sync_format.dart';
import '../../widgets/app_menu_anchor.dart';

/// Filters [items] to the event [types] shown and [category] (an id;
/// null: every category). [types] is a union: an event shows when its type
/// is any of them; none selected shows every event. See [eventTypeOf] (a
/// loan counts by direction).
List<BudgetEvent> filterEvents(
  List<BudgetEvent> items,
  Set<EventType> types, {
  String? category,
  DateTime? rangeStart,
  DateTime? rangeEnd,
}) {
  return [
    for (final t in items)
      if ((category == null || t.categoryId == category) &&
          (types.isEmpty || types.contains(eventTypeOf(t))) &&
          eventFiresInRange(t, rangeStart, rangeEnd))
        t,
  ];
}

/// True when [t] has at least one scheduled date in [rangeStart]..[rangeEnd]
/// (inclusive). Both null is All time (every event). Uses the recurrence
/// schedule, not skip / enabled / hidden-category flags.
bool eventFiresInRange(
  BudgetEvent t,
  DateTime? rangeStart,
  DateTime? rangeEnd,
) {
  if (rangeStart == null && rangeEnd == null) return true;
  final lo = rangeStart ?? rangeEnd!;
  final hi = rangeEnd ?? rangeStart!;
  return occurrenceDatesIn(t, lo, hi).isNotEmpty;
}

/// The next occurrence on or after [today] (or the last one if all past).
DateTime? nextOccurrence(BudgetEvent t, DateTime today) {
  final dates = estimateOccurrenceDates(t, maxCount: 4000);
  if (dates.isEmpty) return null;
  final d = dateOnly(today);
  for (final x in dates) {
    if (!x.isBefore(d)) return x;
  }
  return dates.last;
}

/// "next Fri 16 Oct 2026", "on Wed 31 Dec 2025" (one-off) or "ended …".
String? scheduleHint(BudgetEvent t, DateTime today) {
  final d = nextOccurrence(t, today);
  if (d == null) return null;
  final when = formatOccurrenceDate(d);
  if (t.recurrenceMode == RecurrenceMode.once) return 'on $when';
  return d.isBefore(dateOnly(today)) ? 'ended $when' : 'next $when';
}

/// A series' first (seed) date: "Starts Mon 26 Oct 2026" / "Started …"
/// (from [today]); [compact] (phones) drops the weekday: "Started 26 Oct
/// 2026".
String startPhrase(BudgetEvent t, DateTime today, {bool compact = false}) {
  final d = dateOnly(t.startDate);
  final when = compact
      ? DateFormat('d MMM y').format(d)
      : formatOccurrenceDate(d);
  return d.isAfter(dateOnly(today)) ? 'Starts $when' : 'Started $when';
}

/// The list's frequency phrase, from the structured rule: "Once", "Every
/// day", "Every week", "Every week on Mon, Tue", "Every 2 weeks on Mon,
/// Wed", "Monthly", "Monthly on the 1st and 15th", "Every 3 months",
/// "Yearly".
String frequencyLabel(BudgetEvent t) =>
    describeFrequency(t.frequency, toRuleDate(t.startDate), compact: true);

/// The parts of an Events list row: the other stream of a transfer (line
/// 1, after the name), then line 2's frequency, start ("from 5 Nov 2026";
/// a one-off's date) and how it ends ("until 30 Jun 2027" / "12 times",
/// last, so it's what ellipsises).
({String frequency, String start, String? transfer, String? end}) rowDetail(
  BudgetEvent t,
) {
  final date = DateFormat('d MMM y').format(dateOnly(t.startDate));
  final once = t.recurrenceMode == RecurrenceMode.once;
  return (
    frequency: frequencyLabel(t),
    start: once ? date : 'from $date',
    transfer: t.isTransfer ? transferPhrase(t) : null,
    end: once
        ? null
        : switch (t.endMode) {
            EndMode.untilDate when t.endDate != null =>
              'until ${DateFormat('d MMM y').format(t.endDate!)}',
            EndMode.count when t.occurrenceCount != null =>
              '${t.occurrenceCount} times',
            _ => null,
          },
  );
}

/// Side panel listing a stream's events: search, filter, toggle,
/// delete; a row opens in the editor.
/// Set just before jumping to the destination stream, then consumed by
/// the destination [EventsPanel] so the tip appears in the panel's own
/// [ScaffoldMessenger] (the root messenger sits under the list overlay).
class PendingMovedSnack {
  const PendingMovedSnack({
    required this.fromId,
    required this.dest,
    required this.event,
  });
  final String fromId;
  final BudgetStream dest;
  final BudgetEvent event;
}

PendingMovedSnack? pendingMovedSnack;

class EventsPanel extends ConsumerStatefulWidget {
  const EventsPanel({
    super.key,
    required this.stream,
    required this.skipsFor,
    required this.onPanelClosed,
    required this.onChanged,
    this.onPlan,
    this.onClose,
    this.onHoverEvent,
    this.rangeListenable,
    this.onRangeChanged,
    this.onRangePicked,
    this.initialHighlightId,
    this.onMoved,
  });

  /// Shared timeline / charts / list date range. Null: All time (tests
  /// that do not lift it).
  final ValueListenable<DateRange>? rangeListenable;

  /// Daily's day arrows and clearing the date filter change the shared
  /// range (shown, not remembered). Null: the dropdown is display-only.
  final ValueChanged<DateRange>? onRangeChanged;

  /// A preset picked from the dropdown: the user's choice, remembered
  /// across reloads. Null: a pick goes to [onRangeChanged].
  final ValueChanged<DateRange>? onRangePicked;

  final BudgetStream stream;

  /// Docked beside the timeline (wide screens): Close calls this instead of
  /// popping a route, and closing the editor returns to the list.
  final VoidCallback? onClose;
  bool get docked => onClose != null;

  /// Currently skipped occurrence dates of a series.
  final Set<DateTime> Function(String eventId) skipsFor;

  /// The panel was closed from inside the editor with this outcome.
  final ValueChanged<EditorOutcome?> onPanelClosed;
  final VoidCallback onChanged;

  /// Row to highlight when the list first opens (after a move).
  final String? initialHighlightId;

  /// After a successful move: jump to that stream's Transactions list.
  final void Function(BudgetStream dest, BudgetEvent moved)? onMoved;

  /// "Plan" in the New split button: opens the payment / goal planner.
  final VoidCallback? onPlan;

  /// Mouse hover over a row (desktop): the event whose lane the timeline
  /// emphasises, null when the pointer leaves (or the event is hidden).
  final ValueChanged<String?>? onHoverEvent;

  @override
  ConsumerState<EventsPanel> createState() => _EventsPanelState();
}

class _EventsPanelState extends ConsumerState<EventsPanel> {
  bool get _readOnly => !widget.stream.role.canEdit;

  DateRange get _range => widget.rangeListenable?.value ?? DateRange.allTime;

  bool get _dateFiltered => !_range.isAllTime;

  /// A loan stream: the planner is off (spec 003 §14).
  bool get _planBlocked => streamHasLoan(
    widget.stream,
    ref.read(eventsProvider(widget.stream.id)).valueOrNull ?? const [],
  );

  /// The whole New ▾ split button: its menu matches its width.
  final _newSplitKey = GlobalKey();
  double? _newMenuWidth;

  /// New ▾ split button (like the editor's Save ▾): New is the main action;
  /// the menu offers New and Plan (the planner). The menu opens under the
  /// whole split button, left edges aligned and exactly as wide.
  Widget _newSplitButton() {
    const radius = Radius.circular(20);
    final w = _newMenuWidth;
    // The items themselves span the width: the panel's minimum size alone
    // leaves its surface at the items' intrinsic width. A button's minimum
    // size gets the visual density's adjustment added (compact on desktop:
    // -8), so take it back off.
    final dx = Theme.of(context).visualDensity.baseSizeAdjustment.dx;
    Widget item(String key, IconData icon, String title, VoidCallback? f) =>
        MenuItemButton(
          key: ValueKey(key),
          style: w == null
              ? null
              : MenuItemButton.styleFrom(minimumSize: Size(w - dx, 40)),
          leadingIcon: Icon(icon, size: 20),
          onPressed: f,
          child: Text(title),
        );
    return AppMenuAnchor(
      alignmentOffset: const Offset(0, 4),
      style: w == null
          ? null
          : MenuStyle(
              minimumSize: WidgetStatePropertyAll(Size(w, 0)),
              maximumSize: WidgetStatePropertyAll(Size(w, double.infinity)),
            ),
      menuChildren: [
        // MenuItemButton runs onPressed a frame later (after the menu
        // closes), outside the tap: prime the keyboard on the release.
        KbHotspot(
          id: 'panel-new-option-new',
          kind: 'decimal',
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerUp: (_) => primeSoftKeyboard(decimal: true),
            child: item(
              'new-option-new',
              Icons.add_rounded,
              'New',
              () => _open(null, primed: true),
            ),
          ),
        ),
        Tooltip(
          message: _planBlocked ? loanPlanningMessage : '',
          child: item(
            'new-option-plan',
            Icons.calculate_outlined,
            'Plan',
            _planBlocked ? null : widget.onPlan,
          ),
        ),
      ],
      builder: (context, controller, _) => Row(
        key: _newSplitKey,
        mainAxisSize: MainAxisSize.min,
        children: [
          KbHotspot(
            id: 'panel-new-event',
            kind: 'decimal',
            child: FilledButton.tonalIcon(
              key: const ValueKey('panel-new-event'),
              style: FilledButton.styleFrom(
                shape: const RoundedRectangleBorder(
                  borderRadius: BorderRadius.horizontal(left: radius),
                ),
              ),
              onPressed: () => _open(null),
              icon: const Icon(Icons.add_rounded, size: 18),
              label: const Text('New'),
            ),
          ),
          const SizedBox(width: 2),
          Tooltip(
            message: 'More new options',
            excludeFromSemantics: true,
            // Its own node: otherwise the label lands on the anchor's node
            // spanning the whole split button.
            child: Semantics(
              container: true,
              label: 'More new options',
              button: true,
              expanded: controller.isOpen,
              child: FilledButton.tonal(
                key: const ValueKey('panel-new-menu'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(40, 40),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.horizontal(right: radius),
                  ),
                ),
                onPressed: () {
                  if (controller.isOpen) return controller.close();
                  final box =
                      _newSplitKey.currentContext?.findRenderObject()
                          as RenderBox?;
                  if (box != null && box.hasSize) {
                    setState(() => _newMenuWidth = box.size.width);
                  }
                  controller.open();
                },
                child: const Icon(Icons.arrow_drop_down_rounded, size: 22),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// The selected type filter, a union: none by default, which (like all
  /// four) shows every event. Kept in memory only, never saved.
  Set<EventType> _types = const {};

  /// The type filter hides nothing.
  bool get _allTypes => _types.isEmpty || _types.length == allEventTypes.length;

  /// The category filter (an id; null: all categories).
  String? _catFilter;

  /// The row under the mouse (see [EventsPanel.onHoverEvent]).
  String? _hovered;

  void _hover(BudgetEvent t, bool inside) {
    final report = widget.onHoverEvent;
    if (report == null) return;
    if (inside) {
      _hovered = t.id;
      // A hidden event has no lane: nothing to emphasise.
      report(t.active ? t.id : null);
    } else if (_hovered == t.id) {
      _hovered = null;
      report(null);
    }
  }

  /// Rows going away (editor, closing) never see the pointer leave.
  void _clearHover({bool later = false}) {
    if (_hovered == null) return;
    _hovered = null;
    final report = widget.onHoverEvent;
    if (report == null) return;
    if (later) {
      WidgetsBinding.instance.addPostFrameCallback((_) => report(null));
    } else {
      report(null);
    }
  }

  /// Editor shown in place of the list (one panel, back to return).
  _Editing? _editing;
  final _listScroll = ScrollController();
  double? _restoreListOffset;
  List<String> _shownIds = const [];

  /// List order when the editor opened, so undoing a delete restores the
  /// series at the same position.
  List<String> _orderAtOpen = const [];

  /// Rows deleted from the list, hidden while the server call runs.
  final Set<String> _hidden = {};

  /// Series just edited / created: briefly highlighted and scrolled to.
  String? _highlightId;
  final _highlightKey = GlobalKey();
  Timer? _highlightTimer;
  final _panelMessenger = GlobalKey<ScaffoldMessengerState>();

  @override
  void initState() {
    super.initState();
    final id = widget.initialHighlightId;
    if (id != null) {
      _highlightId = id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx = _highlightKey.currentContext;
        if (ctx != null && ctx.mounted) {
          Scrollable.ensureVisible(
            ctx,
            alignment: 0.3,
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeOutCubic,
          );
        }
      });
      _highlightTimer = Timer(const Duration(milliseconds: 2200), () {
        if (mounted) setState(() => _highlightId = null);
      });
    }
    _maybeOfferMovedUndo();
  }

  @override
  void didUpdateWidget(covariant EventsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.stream.id != widget.stream.id) {
      _maybeOfferMovedUndo();
    }
  }

  /// "Moved to …" with Undo, on this panel's messenger (above the scrim).
  void _maybeOfferMovedUndo() {
    final pending = pendingMovedSnack;
    if (pending == null || pending.dest.id != widget.stream.id) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (pendingMovedSnack != pending) return;
      pendingMovedSnack = null;
      final messenger =
          _panelMessenger.currentState ?? ScaffoldMessenger.maybeOf(context);
      if (messenger == null) return;
      final container = ProviderScope.containerOf(context);
      showUndoBar(
        messenger,
        text: 'Moved to ${pending.dest.name}',
        onUndo: () async {
          await container
              .read(eventsProvider(pending.dest.id).notifier)
              .move(pending.event, pending.fromId);
          final ctx = scaffoldMessengerKey.currentContext ?? context;
          if (ctx.mounted) {
            GoRouter.maybeOf(ctx)?.go(
              '/streams/${pending.fromId}/timeline?transactions=${pending.event.id}',
            );
          }
        },
      );
    });
  }

  void _open(BudgetEvent? t, {bool primed = false}) {
    _clearHover();
    // New: still inside the tap, so phones raise the keyboard for Name.
    if (t == null && !primed) primeSoftKeyboard(decimal: true);
    // Keep the list's scroll position for when the editor returns.
    _restoreListOffset = _listScroll.hasClients ? _listScroll.offset : null;
    _orderAtOpen = _ordered(
      ref.read(eventsProvider(widget.stream.id)).valueOrNull ?? const [],
      watch: false,
    ).map((x) => x.id).toList();
    setState(() {
      _editing = _Editing(t);
    });
  }

  /// Deletes [t] straight from the list (swipe or row menu); the snackbar's
  /// Undo recreates it at the same position with its skips.
  Future<void> _deleteFromList(BuildContext context, BudgetEvent t) async {
    final notifier = ref.read(eventsProvider(widget.stream.id).notifier);
    final order = _ordered(
      ref.read(eventsProvider(widget.stream.id)).valueOrNull ?? const [],
      watch: false,
    ).map((x) => x.id).toList();
    final skips = widget.skipsFor(t.id);
    // Hide at once (a swiped row must leave the tree immediately).
    setState(() => _hidden.add(t.id));
    try {
      await notifier.delete(t.id);
    } catch (e) {
      if (mounted) setState(() => _hidden.remove(t.id));
      _error(e);
      return;
    }
    widget.onChanged();
    if (!context.mounted) return;
    reportEditorOutcome(
      context,
      ref,
      streamId: widget.stream.id,
      outcome: EditorOutcome(
        action: EditorAction.deleted,
        event: t,
        skippedBefore: skips,
      ),
      onChanged: widget.onChanged,
      orderBefore: order,
    );
  }

  /// Moves [t] onto [dest] after a confirmation, then a snackbar with Undo
  /// and a jump to that stream's Transactions list.
  Future<void> _moveTo(
    BuildContext context,
    BudgetEvent t,
    BudgetStream dest,
  ) async {
    final series = t.recurrenceMode == RecurrenceMode.every;
    final ok = await showConfirmDialog(
      context,
      title: 'Move to ${dest.name}?',
      message: series
          ? 'This moves the whole series, including every occurrence, '
                'and keeps the same dates, amount, category and label.'
          : 'This keeps the same date, amount, category and label.',
      confirmLabel: 'Move',
      isDestructive: false,
    );
    if (!ok || !context.mounted) return;
    final fromId = widget.stream.id;
    try {
      final moved = await ref
          .read(eventsProvider(fromId).notifier)
          .move(t, dest.id);
      widget.onChanged();
      if (!context.mounted) return;
      final messenger =
          scaffoldMessengerKey.currentState ??
          ScaffoldMessenger.maybeOf(context);
      if (messenger == null) return;
      // Capture the still-living ProviderScope now: this panel is
      // disposed after we jump to the destination stream.
      final container = ProviderScope.containerOf(
        scaffoldMessengerKey.currentContext ?? context,
      );
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text('Moved to ${dest.name}'),
          duration: undoTipDuration,
          action: SnackBarAction(
            label: 'Undo',
            onPressed: () {
              () async {
                try {
                  await container
                      .read(eventsProvider(dest.id).notifier)
                      .move(moved, fromId);
                  final ctx = scaffoldMessengerKey.currentContext;
                  if (ctx != null && ctx.mounted) {
                    GoRouter.maybeOf(
                      ctx,
                    )?.go('/streams/$fromId/timeline?transactions=${moved.id}');
                  }
                } catch (e) {
                  messenger.showSnackBar(
                    SnackBar(content: Text('Could not undo: $e')),
                  );
                }
              }();
            },
          ),
        ),
      );
      widget.onMoved?.call(dest, moved);
    } catch (e) {
      _error(e);
    }
  }

  void _editorDone(BuildContext context, EditorOutcome? outcome) {
    final edited = outcome != null && outcome.action != EditorAction.deleted
        ? outcome.event.id
        : _editing?.event?.id;
    _highlightTimer?.cancel();
    setState(() {
      _editing = null;
      _highlightId = outcome?.action == EditorAction.deleted ? null : edited;
    });
    if (_highlightId != null) {
      _scheduleScrollToHighlight(restoreOffset: _restoreListOffset);
      _highlightTimer = Timer(const Duration(milliseconds: 2200), () {
        if (mounted) setState(() => _highlightId = null);
      });
    } else if (_restoreListOffset != null) {
      _scheduleScrollToHighlight(restoreOffset: _restoreListOffset);
    }
    _restoreListOffset = null;
    widget.onChanged();
    reportEditorOutcome(
      context,
      ref,
      streamId: widget.stream.id,
      outcome: outcome,
      onChanged: widget.onChanged,
      orderBefore: _orderAtOpen,
    );
  }

  /// Restore the list offset if the editor just closed, then bring a
  /// newly added or edited row fully into view (above the totals bar).
  /// A second frame covers the case where the row was not yet built or
  /// the scroll extent had not grown to include it.
  void _scheduleScrollToHighlight({double? restoreOffset}) {
    void frame() {
      if (!mounted) return;
      if (_listScroll.hasClients && restoreOffset != null) {
        final pos = _listScroll.position;
        pos.jumpTo(
          restoreOffset.clamp(pos.minScrollExtent, pos.maxScrollExtent),
        );
      }
      final ctx = _highlightKey.currentContext;
      if (ctx != null && ctx.mounted) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.85,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOutCubic,
        );
        return;
      }
      if (_highlightId != null &&
          _listScroll.hasClients &&
          _shown.isNotEmpty &&
          _shown.last.id == _highlightId) {
        _listScroll.jumpTo(_listScroll.position.maxScrollExtent);
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      frame();
      WidgetsBinding.instance.addPostFrameCallback((_) => frame());
    });
  }

  @override
  void dispose() {
    _clearHover(later: true);
    _listScroll.dispose();
    _highlightTimer?.cancel();
    _autoScroll?.cancel();
    final pointer = _paintPointer;
    if (pointer != null) {
      GestureBinding.instance.pointerRouter.removeRoute(pointer, _paintEvent);
    }
    super.dispose();
  }

  // ---- Eye toggles (shown + counted / hidden + excluded): click / tap,
  // or press and paint across rows.

  /// Include values shown ahead of the server (a paint in progress, or
  /// saves in flight); dropped when they land (or roll back on failure).
  final Map<String, bool> _included = {};

  /// The paint in progress: the value being set, the rows it touched (and
  /// their values before), the pointer's last position.
  bool? _paintValue;
  final Map<String, bool> _paintBefore = {};
  Offset? _paintAt;
  Timer? _autoScroll;

  /// Rows as built (for hit-testing a paint), and the list's box.
  final Map<String, GlobalKey> _rowKeys = {};
  final _listKey = GlobalKey();
  List<BudgetEvent> _shown = const [];

  bool _isIncluded(BudgetEvent t) => _included[t.id] ?? t.enabled;

  /// When a new row appears while the list is open (for example after
  /// saving from the timeline editor), highlight it and scroll it into
  /// view. The first load is ignored so opening the list does not jump.
  void _rememberShown(List<BudgetEvent> shown) {
    final ids = [for (final t in shown) t.id];
    final previous = _shownIds;
    _shownIds = ids;
    if (previous.isEmpty || _editing != null) return;
    final added = [
      for (final id in ids)
        if (!previous.contains(id)) id,
    ];
    if (added.isEmpty) return;
    final id = added.last;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _editing != null) return;
      if (_highlightId == null) {
        setState(() => _highlightId = id);
        _highlightTimer?.cancel();
        _highlightTimer = Timer(const Duration(milliseconds: 2200), () {
          if (mounted) setState(() => _highlightId = null);
        });
      }
      _scheduleScrollToHighlight();
    });
  }

  int? _paintPointer;

  void _paintStart(BudgetEvent t, PointerDownEvent down) {
    if (_readOnly || _paintValue != null) return;
    _paintValue = !_isIncluded(t);
    _paintBefore.clear();
    _paintAt = down.position;
    // Follow the pointer from the binding, not the row: the row that took
    // the press may scroll away (and be disposed) mid-paint.
    _paintPointer = down.pointer;
    GestureBinding.instance.pointerRouter.addRoute(down.pointer, _paintEvent);
    _paintRow(t);
    _autoScroll = Timer.periodic(
      const Duration(milliseconds: 16),
      (_) => _tickAutoScroll(),
    );
  }

  void _paintEvent(PointerEvent event) {
    if (event is PointerMoveEvent) {
      _paintMove(event.position);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      _paintEnd();
    }
  }

  void _paintRow(BudgetEvent t) {
    final v = _paintValue;
    if (v == null || _paintBefore.containsKey(t.id)) return;
    _paintBefore[t.id] = t.enabled;
    if (_isIncluded(t) != v) setState(() => _included[t.id] = v);
  }

  /// The list's on-screen rect (paints and auto-scroll stay inside it).
  Rect? _listRect() {
    final box = _listKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  /// The row (by its vertical band, so a loose drag still counts) under
  /// global y, clamped into the list.
  BudgetEvent? _rowAtY(double y, Rect list) {
    final cy = y.clamp(list.top + 1, list.bottom - 1);
    for (final t in _shown) {
      final box =
          _rowKeys[t.id]?.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.attached || !box.hasSize) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      if (cy >= top && cy < top + box.size.height) return t;
    }
    return null;
  }

  void _paintMove(Offset at) {
    final from = _paintAt;
    final list = _listRect();
    _paintAt = at;
    if (_paintValue == null || from == null || list == null) return;
    // Sample every few px between pointer events so a fast flick still
    // touches every row it crosses.
    final dy = at.dy - from.dy;
    final n = math.max(1, (dy.abs() / 6).ceil());
    for (var i = 1; i <= n; i++) {
      final t = _rowAtY(from.dy + dy * i / n, list);
      if (t != null) _paintRow(t);
    }
  }

  /// Near the list's top / bottom edge, scroll the list (only the list),
  /// painting rows as they pass under the pointer.
  void _tickAutoScroll() {
    final at = _paintAt, list = _listRect();
    if (_paintValue == null || at == null || list == null) return;
    if (!_listScroll.hasClients) return;
    const zone = 28.0;
    final pos = _listScroll.position;
    double step = 0;
    if (at.dy < list.top + zone) {
      step = -math.min(16.0, (list.top + zone - at.dy) / 2);
    } else if (at.dy > list.bottom - zone) {
      step = math.min(16.0, (at.dy - (list.bottom - zone)) / 2);
    }
    if (step == 0) return;
    final to = (pos.pixels + step).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if (to == pos.pixels) return;
    pos.jumpTo(to);
    final t = _rowAtY(at.dy, list);
    if (t != null) _paintRow(t);
  }

  void _paintEnd() {
    final v = _paintValue;
    final pointer = _paintPointer;
    if (pointer != null) {
      GestureBinding.instance.pointerRouter.removeRoute(pointer, _paintEvent);
    }
    _paintPointer = null;
    _autoScroll?.cancel();
    _autoScroll = null;
    _paintValue = null;
    _paintAt = null;
    if (v == null) return;
    final changes = {
      for (final e in _paintBefore.entries)
        if (e.value != v) e.key: v,
    };
    // Rows painted back to their saved value need no request.
    setState(() {
      for (final id in _paintBefore.keys) {
        if (!changes.containsKey(id) && _included[id] == _paintBefore[id]) {
          _included.remove(id);
        }
      }
    });
    _paintBefore.clear();
    _saveIncluded(changes);
  }

  /// Keyboard (Space) / semantics toggle of one row.
  void _toggleOne(BudgetEvent t, bool v) {
    if (_readOnly || _paintValue != null) return;
    setState(() => _included[t.id] = v);
    _saveIncluded({if (v != t.enabled) t.id: v});
  }

  /// Saves the include changes in one batch; the timeline refreshes once.
  Future<void> _saveIncluded(Map<String, bool> changes) async {
    if (changes.isEmpty) return;
    final r = await ref
        .read(eventsProvider(widget.stream.id).notifier)
        .setEnabledMany(changes);
    if (!mounted) return;
    setState(() {
      // Landed (now in the list) or failed (rolled back): drop the shown
      // value, unless a newer paint has since changed it.
      for (final e in changes.entries) {
        if (_included[e.key] == e.value && !_paintBefore.containsKey(e.key)) {
          _included.remove(e.key);
        }
      }
    });
    if (r.failed.length < changes.length) widget.onChanged();
    if (r.error != null) _error(r.error!);
  }

  List<BudgetEvent> _ordered(List<BudgetEvent> items, {bool watch = true}) {
    final stream = watch
        ? ref.watch(streamProvider(widget.stream.id))
        : ref.read(streamProvider(widget.stream.id));
    final order = stream.valueOrNull?.eventOrder ?? widget.stream.eventOrder;
    final byId = {
      for (final t in items)
        if (!watch || !_hidden.contains(t.id)) t.id: t,
    };
    return [for (final id in order) ?byId.remove(id), ...byId.values];
  }

  void _error(Object error) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(friendlyError(error))));
  }

  @override
  Widget build(BuildContext context) {
    // Own messenger: snackbars show inside the panel, above the scrim.
    return ScaffoldMessenger(
      key: _panelMessenger,
      child: Scaffold(
        backgroundColor: AppTheme.surface,
        body: Builder(
          builder: (context) => AnimatedSwitcher(
            duration:
                instantSoftKeyboardOpen &&
                    _editing != null &&
                    _editing!.event == null
                ? Duration.zero
                : const Duration(milliseconds: 180),
            transitionBuilder: (child, anim) => FadeTransition(
              opacity: anim,
              child: SlideTransition(
                position: Tween(
                  begin: const Offset(0.04, 0),
                  end: Offset.zero,
                ).animate(anim),
                child: child,
              ),
            ),
            child: _editing == null
                ? KeyedSubtree(
                    key: const ValueKey('list'),
                    child: _listView(context),
                  )
                : EventEditor(
                    key: ValueKey('editor-${_editing!.event?.id}'),
                    streamId: widget.stream.id,
                    readOnly: _readOnly,
                    existing: _editing!.event,
                    skippedDates: _editing!.event == null
                        ? const {}
                        : widget.skipsFor(_editing!.event!.id),
                    onDone: (o) => _editorDone(context, o),
                    onClosePanel: (o) {
                      widget.onChanged();
                      if (widget.docked) {
                        setState(() => _editing = null);
                      } else {
                        Navigator.of(context).pop();
                      }
                      widget.onPanelClosed(o);
                    },
                  ),
          ),
        ),
      ),
    );
  }

  Widget _listView(BuildContext context) {
    // The list has no text field. Dismiss a leftover or mistaken
    // keyboard prime (the hidden decimal proxy) so iPhone Chrome
    // does not keep the pad up over the Transactions list. Skipped
    // when New has already opened the editor (_editing != null) in
    // this frame, so DEV-1 autofocus still gets the prime. Only an idle
    // prime is dropped (never a handoff in progress, never the editing
    // input of a field elsewhere, e.g. a dialog over a docked list).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _editing != null) return;
      releaseSoftKeyboard();
    });
    final theme = Theme.of(context);
    final async = ref.watch(eventsProvider(widget.stream.id));
    final narrow = MediaQuery.sizeOf(context).width < 360;
    return Material(
      color: AppTheme.surface,
      child: SafeArea(
        child: Column(
          key: const ValueKey('events-panel-body'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                narrow ? 12 : 20,
                16,
                narrow ? 4 : 12,
                8,
              ),
              child: Row(
                children: [
                  // Large text on a phone: the title scales down to fit
                  // beside New ▾ instead of ellipsising ("Transac…").
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        'Transactions',
                        maxLines: 1,
                        style: narrow
                            ? theme.textTheme.titleMedium
                            : theme.textTheme.headlineSmall,
                      ),
                    ),
                  ),
                  if (_readOnly) ...[
                    const Padding(
                      padding: EdgeInsets.only(right: 4),
                      child: Chip(
                        key: ValueKey('panel-view-only'),
                        avatar: Icon(Icons.visibility_outlined, size: 16),
                        label: Text('View only'),
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                    // Viewers can't add, but can still plan (no New ▾).
                    if (widget.onPlan != null)
                      Tooltip(
                        message: _planBlocked ? loanPlanningMessage : '',
                        child: FilledButton.tonalIcon(
                          key: const ValueKey('panel-plan'),
                          onPressed: _planBlocked ? null : widget.onPlan,
                          icon: const Icon(Icons.calculate_outlined, size: 18),
                          label: const Text('Plan'),
                        ),
                      ),
                  ],
                  if (!_readOnly) _newSplitButton(),
                  IconButton(
                    key: const ValueKey('panel-close'),
                    tooltip: widget.docked ? 'Hide events' : 'Close (Esc)',
                    onPressed:
                        widget.onClose ?? () => Navigator.of(context).pop(),
                    icon: Icon(
                      widget.docked
                          ? Icons.keyboard_double_arrow_right_rounded
                          : Icons.close_rounded,
                    ),
                  ),
                ],
              ),
            ),
            if (widget.rangeListenable != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: ValueListenableBuilder<DateRange>(
                  valueListenable: widget.rangeListenable!,
                  builder: (context, range, _) => DateRangePresetControl(
                    range: range,
                    onChanged: (r) => widget.onRangeChanged?.call(r),
                    onPicked: widget.onRangePicked,
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: _categoryDropdown(),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 6),
              child: Semantics(
                container: true,
                label: 'Event type filter',
                hint: _types.isEmpty
                    ? 'None selected: showing every event'
                    : 'Showing any selected type',
                child: EventTypeButtons<EventType>(
                  key: const ValueKey('events-type-filter'),
                  buttons: [
                    for (final f in EventType.values)
                      TypeButton(
                        value: f,
                        label: f.label,
                        icon: f.icon,
                        color: f.color,
                        key: ValueKey('filter-${f.name}'),
                      ),
                  ],
                  selected: _types,
                  onTap: (f) => setState(() {
                    final on = !_types.contains(f);
                    _types = {
                      for (final t in EventType.values)
                        if (t == f ? on : _types.contains(t)) t,
                    };
                  }),
                ),
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: widget.rangeListenable == null
                  ? async.when(
                      loading: () =>
                          const Center(child: CircularProgressIndicator()),
                      error: (e, _) => Center(child: Text(friendlyError(e))),
                      data: (items) => _list(context, items),
                    )
                  : ValueListenableBuilder<DateRange>(
                      valueListenable: widget.rangeListenable!,
                      builder: (context, _, _) => async.when(
                        loading: () =>
                            const Center(child: CircularProgressIndicator()),
                        error: (e, _) => Center(child: Text(friendlyError(e))),
                        data: (items) => _list(context, items),
                      ),
                    ),
            ),
            if (async.valueOrNull case final items?)
              if (items.isNotEmpty)
                widget.rangeListenable == null
                    ? EventsRangeTotals(totals: _rangeTotals(items))
                    : ValueListenableBuilder<DateRange>(
                        valueListenable: widget.rangeListenable!,
                        builder: (context, _, _) =>
                            EventsRangeTotals(totals: _rangeTotals(items)),
                      ),
            // Below the list (not beside the filters) so hiding the first
            // event never shifts the rows under the pointer mid-drag.
            if (_syncOrderHint(async.valueOrNull) case final hint?) ...[
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 6, 20, 6),
                child: hint,
              ),
            ],
            if (_showHiddenChip(async.valueOrNull) case final chip?) ...[
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 6, 20, 8),
                child: Align(alignment: Alignment.centerLeft, child: chip),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// Credits / debits / net for the filtered, ranged transactions.
  RangeMoneyTotals _rangeTotals(List<BudgetEvent> items) {
    final cat = _activeCategory();
    final range = _range;
    final shown = filterEvents(
      items,
      _types,
      category: cat?.id,
      rangeStart: range.start,
      rangeEnd: range.end,
    );
    return rangeMoneyTotals(
      shown,
      rangeStart: range.start,
      rangeEnd: range.end,
      skipsFor: widget.skipsFor,
      included: _isIncluded,
    );
  }

  /// The filtered category, if it still exists.
  Category? _activeCategory() {
    final id = _catFilter;
    if (id == null) return null;
    for (final c
        in ref.watch(categoriesProvider(widget.stream.id)).valueOrNull ??
            const <Category>[]) {
      if (c.id == id) return c;
    }
    return null;
  }

  /// The full-width category filter: "All categories" (the default) or one
  /// category, each with its colour dot. Hidden categories are listed like
  /// any other (filtering to one still finds its events).
  Widget _categoryDropdown() => CategoryDropdown(
    categories:
        ref.watch(categoriesProvider(widget.stream.id)).valueOrNull ??
        const <Category>[],
    selectedId: _activeCategory()?.id,
    onSelected: (c) => setState(() => _catFilter = c?.id),
    triggerKey: const ValueKey('events-category-filter'),
    itemKeyPrefix: 'filter-category-',
    allLabel: 'All categories',
    semanticsLabel: 'Category filter',
    dense: true,
  );

  /// "Show N hidden": shows (and counts) every hidden event again in one
  /// batch (null: none hidden, or view only).
  /// Spec 015: with two syncs on one day, the list order decides which
  /// applies (shown while the list can be reordered).
  Widget? _syncOrderHint(List<BudgetEvent>? items) {
    if (_readOnly || !_allTypes || _activeCategory() != null || _dateFiltered) {
      return null;
    }
    final days = <DateTime>{};
    var clash = false;
    for (final t in items ?? const <BudgetEvent>[]) {
      if (t.isSync && !days.add(dateOnly(t.startDate))) clash = true;
    }
    if (!clash) return null;
    return Text(
      'Drag to reorder. Order decides which sync wins on the same day.',
      key: const ValueKey('events-sync-order-hint'),
      style: Theme.of(context).textTheme.bodySmall
          ?.copyWith(color: AppTheme.textMuted),
    );
  }

  Widget? _showHiddenChip(List<BudgetEvent>? items) {
    if (_readOnly) return null;
    final ids = [
      for (final t in items ?? const <BudgetEvent>[])
        if (!_isIncluded(t) && !_hidden.contains(t.id)) t.id,
    ];
    if (ids.isEmpty) return null;
    return ActionChip(
      key: const ValueKey('show-all-hidden'),
      avatar: const Icon(eventShownIcon, size: 16),
      label: Text('Show ${ids.length} hidden'),
      tooltip: 'Show every hidden event and count it in the balance again',
      onPressed: _paintValue != null
          ? null
          : () {
              setState(() {
                for (final id in ids) {
                  _included[id] = true;
                }
              });
              _saveIncluded({for (final id in ids) id: true});
            },
    );
  }

  Widget _list(BuildContext context, List<BudgetEvent> items) {
    if (items.isEmpty) {
      return EmptyState(
        icon: Icons.receipt_long_rounded,
        title: 'No events yet',
        message: _readOnly ? 'Nothing has been added to this stream yet.' : 'Add income, bills and one-offs here, or hover a day on the timeline and click +.',
        action: _readOnly
            ? null
            : FilledButton.icon(
                onPressed: () => _open(null),
                icon: const Icon(Icons.add_rounded, size: 20),
                label: const Text('New event'),
              ),
      );
    }
    final ordered = _ordered(items);
    final cat = _activeCategory();
    final range = _range;
    final shown = filterEvents(
      ordered,
      _types,
      category: cat?.id,
      rangeStart: range.start,
      rangeEnd: range.end,
    );
    final canReorder = !_readOnly && _allTypes && cat == null && !_dateFiltered;
    if (shown.isEmpty) {
      final dateIsOnlyFilter = _dateFiltered && _allTypes && cat == null;
      return EmptyState(
        key: const ValueKey('events-no-matches'),
        icon: Icons.filter_alt_off_rounded,
        title: 'No matches',
        message: dateIsOnlyFilter
            ? (range.isDaily
                  ? 'No transactions on this day.'
                  : 'No transactions in this range.')
            : cat == null
            ? 'No events match the filter.'
            : 'No events in category ${cat.name} match the filter.',
        action: TextButton(
          key: const ValueKey('events-clear-filters'),
          onPressed: () {
            setState(() {
              _types = const {};
              _catFilter = null;
            });
            if (_dateFiltered) {
              widget.onRangeChanged?.call(DateRange.allTime);
            }
          },
          child: Text(
            dateIsOnlyFilter || (cat == null && !_dateFiltered)
                ? 'Clear filter'
                : 'Clear filters',
          ),
        ),
      );
    }
    _shown = shown;
    _rememberShown(shown);
    // Range / count announcement is applied on the list below.
    _rowKeys.removeWhere((id, _) => !shown.any((t) => t.id == id));
    // Each row's colour bar wears its graph line's colour (an excluded
    // event has no lane: its own colour, else faint).
    final lanes = buildLaneSet(
      order: [for (final t in ordered) t.id],
      events: {for (final t in ordered) t.id: t.copyWith(enabled: true)},
    );
    Color colorOf(BudgetEvent t) {
      final i = lanes.indexOf(t.id);
      return colorFromHex(t.color) ??
          (i == null ? AppTheme.textFaint : lanes.lanes[i].color);
    }

    final syncs = ref.watch(syncRecordsProvider(widget.stream.id));
    Widget row(int index, BudgetEvent t) => _TxRow(
      key: ValueKey(t.id),
      sync: t.isSync ? syncs[t.id] : null,
      onHover: (inside) => _hover(
        _included.containsKey(t.id) ? t.copyWith(enabled: _included[t.id]) : t,
        inside,
      ),
      color: colorOf(t),
      rowKey: _rowKeys[t.id] ??= GlobalKey(),
      highlightKey: t.id == _highlightId ? _highlightKey : null,
      highlighted: t.id == _highlightId,
      event: _included.containsKey(t.id)
          ? t.copyWith(enabled: _included[t.id])
          : t,
      index: canReorder ? index : null,
      readOnly: _readOnly,
      onTap: () => _open(t),
      onDelete: () => _deleteFromList(context, t),
      moveTargets: [
        for (final a
            in ref.watch(streamsProvider).valueOrNull ?? const <BudgetStream>[])
          if (a.id != widget.stream.id && a.role.canEdit) a,
      ],
      onMoveTo: (dest) => _moveTo(context, t, dest),
      onToggle: (v) => _toggleOne(t, v),
      onPaintStart: (down) => _paintStart(t, down),
    );
    Widget announce(Widget child) => Semantics(
      container: true,
      liveRegion: true,
      label: '${shown.length} transactions, ${range.preset.label}',
      child: child,
    );
    if (!canReorder) {
      return announce(
        KeyedSubtree(
          key: _listKey,
          child: ListView.builder(
            controller: _listScroll,
            padding: const EdgeInsets.fromLTRB(0, 8, 0, 32),
            itemCount: shown.length,
            itemBuilder: (context, i) => row(i, shown[i]),
          ),
        ),
      );
    }
    return announce(
      KeyedSubtree(
        key: _listKey,
        child: ReorderableListView.builder(
          scrollController: _listScroll,
          buildDefaultDragHandles: false,
          padding: const EdgeInsets.fromLTRB(0, 8, 0, 32),
          itemCount: shown.length,
          onReorderItem: (oldIndex, newIndex) async {
            final ids = shown.map((s) => s.id).toList();
            ids.insert(newIndex, ids.removeAt(oldIndex));
            try {
              await ref
                  .read(eventsProvider(widget.stream.id).notifier)
                  .reorder(ids);
              widget.onChanged();
            } catch (e) {
              _error(e);
            }
          },
          itemBuilder: (context, i) => row(i, shown[i]),
        ),
      ),
    );
  }
}

/// Wins a pointer the moment it lands (on a row's eye toggle), so the
/// list doesn't scroll, the row doesn't swipe or open, and the drag paints
/// (the panel follows the pointer from there).
class _PaintDragRecognizer extends OneSequenceGestureRecognizer {
  ValueChanged<PointerDownEvent>? onStart;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    resolve(GestureDisposition.accepted);
    onStart?.call(event);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerUpEvent || event is PointerCancelEvent) {
      stopTrackingPointer(event.pointer);
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  String get debugDescription => 'include paint drag';
}

class _TxRow extends StatelessWidget {
  const _TxRow({
    super.key,
    required this.event,
    required this.index,
    required this.onTap,
    required this.onToggle,
    required this.onDelete,
    required this.onMoveTo,
    required this.moveTargets,
    required this.onPaintStart,
    this.color = AppTheme.textFaint,
    this.rowKey,
    this.highlighted = false,
    this.highlightKey,
    this.readOnly = false,
    this.onHover,
    this.sync,
  });

  final bool readOnly;

  /// A sync row's outcome (spec 015): drift, overridden, before the start.
  final SyncRecord? sync;

  /// The mouse entered (true) / left (false) the row. Not while a button
  /// is down (an eye paint-drag sweeping across rows), and never for touch.
  final ValueChanged<bool>? onHover;

  /// The event's graph line colour (the row's colour bar).
  final Color color;

  final bool highlighted;
  final Key? highlightKey;
  final BudgetEvent event;
  final int? index;
  final VoidCallback onTap;
  final ValueChanged<bool> onToggle;
  final VoidCallback onDelete;
  final ValueChanged<BudgetStream> onMoveTo;
  final List<BudgetStream> moveTargets;
  final ValueChanged<PointerDownEvent> onPaintStart;

  /// On the row's box, so a paint-drag can find the row under the pointer.
  final Key? rowKey;

  @override
  Widget build(BuildContext context) {
    final t = event;
    final credit = t.direction == EventDirection.credit;
    final amount = t.amount.toDouble() * (credit ? 1 : -1);
    final touch = MediaQuery.sizeOf(context).width < 600;
    final name = eventTitle(t, empty: 'Untitled');
    // Swipe left to delete (undo in the snackbar, so no confirm). Needs a
    // long, deliberate swipe so a scroll or tap never deletes.
    return Dismissible(
      key: ValueKey('dismiss-${t.id}'),
      direction: readOnly ? DismissDirection.none : DismissDirection.endToStart,
      dismissThresholds: const {DismissDirection.endToStart: 0.5},
      background: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: AppTheme.debitColor.withValues(alpha: 0.85),
            borderRadius: BorderRadius.circular(12),
          ),
          child: const Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: EdgeInsets.only(right: 20),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('Delete', style: TextStyle(fontWeight: FontWeight.w700)),
                  SizedBox(width: 8),
                  Icon(Icons.delete_outline_rounded),
                ],
              ),
            ),
          ),
        ),
      ),
      onDismissed: (_) => onDelete(),
      child: KeyedSubtree(
        key: rowKey,
        child: MouseRegion(
          opaque: false,
          onEnter: (e) {
            if (e.buttons == 0) onHover?.call(true);
          },
          onExit: (_) => onHover?.call(false),
          child: Padding(
            key: highlightKey,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
            child: Material(
              color: highlighted
                  ? Color.alphaBlend(
                      AppTheme.accent.withValues(alpha: 0.12),
                      AppTheme.raised,
                    )
                  : AppTheme.raised,
              animationDuration: const Duration(milliseconds: 400),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(
                  color: highlighted ? AppTheme.accent : AppTheme.border,
                  width: highlighted ? 1.5 : 1,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: onTap,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(4, 4, 4, 4),
                  child: Row(
                    children: [
                      if (index != null)
                        ReorderableDragStartListener(
                          index: index!,
                          child: const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 2),
                            child: Icon(
                              Icons.drag_indicator_rounded,
                              size: 18,
                              color: AppTheme.textFaint,
                            ),
                          ),
                        )
                      else
                        const SizedBox(width: 6),
                      // The graph line's colour.
                      Container(
                        key: ValueKey('row-colour-${t.id}'),
                        width: 4,
                        height: 30,
                        decoration: BoxDecoration(
                          color: t.active
                              ? color
                              : color.withValues(alpha: 0.35),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Tooltip(
                        message: t.isSync
                            ? 'Sync: sets the balance'
                            : t.isTransfer
                            ? 'Transfer · ${transferPhrase(t)}'
                            : credit
                            ? EventType.credit.label
                            : EventType.debit.label,
                        waitDuration: const Duration(milliseconds: 600),
                        excludeFromSemantics: true,
                        child: t.isSync
                            ? _SyncBadge(muted: !t.active)
                            : t.isTransfer
                            ? _TransferBadge(muted: !t.active)
                            : DirectionBadge(
                                credit: credit,
                                size: 28,
                                muted: !t.active,
                              ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(child: _lines(context, t, name, amount, credit)),
                      // Editors: Edit, Move to… and Delete in a ⋮ menu. A
                      // mouse also keeps a one-click delete icon.
                      if (readOnly)
                        const SizedBox(width: 4)
                      else ...[
                        SizedBox(
                          width: touch ? 44 : 36,
                          height: touch ? 44 : 36,
                          child: _RowMoveMenu(
                            event: t,
                            name: name,
                            touch: touch,
                            moveTargets: moveTargets,
                            onEdit: onTap,
                            onMoveTo: onMoveTo,
                            onDelete: onDelete,
                          ),
                        ),
                        if (!touch)
                          IconButton(
                            key: ValueKey('row-delete-${t.id}'),
                            tooltip: 'Delete $name',
                            visualDensity: VisualDensity.compact,
                            onPressed: onDelete,
                            icon: const Icon(
                              Icons.delete_outline_rounded,
                              size: 18,
                            ),
                          ),
                      ],
                      _eyeToggle(t, name, touch),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Exactly two lines of text: name (· a transfer's other stream) +
  /// amount, then frequency · start (· how it ends, while it fits).
  /// One semantics label says it all, including what got ellipsised.
  Widget _lines(
    BuildContext context,
    BudgetEvent t,
    String name,
    double amount,
    bool credit,
  ) {
    final theme = Theme.of(context);
    if (t.isSync) return _syncLines(context, t);
    final d = rowDetail(t);
    final muted = !t.active;
    final detail = theme.textTheme.bodySmall?.copyWith(
      color: muted ? AppTheme.textFaint : AppTheme.textMuted,
      height: 1.25,
    );
    // A loan shows its principal and today's rate (spec 003 §9).
    final money = loanLabel(t) ?? formatSignedAmount(amount);
    final next = scheduleHint(t, DateTime.now());
    final label = [
      name,
      if (t.isTransfer) 'transfer, ${d.transfer}',
      money,
      d.frequency,
      t.recurrenceMode == RecurrenceMode.once ? 'on ${d.start}' : d.start,
      ?d.end,
      if (t.recurrenceMode != RecurrenceMode.once) ?next,
      if (muted) 'hidden and excluded from balance',
    ].join(', ');
    final full = [
      d.frequency,
      d.start,
      ?d.end,
      if (t.recurrenceMode != RecurrenceMode.once) ?next,
    ].join(' · ');
    return Semantics(
      label: label,
      child: ExcludeSemantics(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // The amount keeps up to 40% of the line (140px).
            LayoutBuilder(
              builder: (context, line) => Row(
                key: ValueKey('row-line1-${t.id}'),
                children: [
                  // A transfer's other stream right after the name: the name
                  // ellipsises first, down to a few letters (48px, or 30% of
                  // a cramped line); only then does the stream ellipsise.
                  Expanded(
                    child: d.transfer == null
                        ? Text(
                            name,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall?.copyWith(
                              color: muted ? AppTheme.textFaint : null,
                              height: 1.25,
                            ),
                          )
                        : LayoutBuilder(
                            builder: (context, c) => Row(
                              crossAxisAlignment: CrossAxisAlignment.baseline,
                              textBaseline: TextBaseline.alphabetic,
                              children: [
                                Flexible(
                                  child: Text(
                                    name,
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.titleSmall?.copyWith(
                                      color: muted ? AppTheme.textFaint : null,
                                      height: 1.25,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxWidth: math.max(
                                      0,
                                      c.maxWidth -
                                          6 -
                                          math.min(48, (c.maxWidth - 6) * 0.3),
                                    ),
                                  ),
                                  child: Text(
                                    d.transfer!,
                                    key: ValueKey('row-transfer-${t.id}'),
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelMedium
                                        ?.copyWith(
                                          height: 1.25,
                                          color: muted
                                              ? AppTheme.textFaint
                                              : AppTheme.transferColor,
                                          fontWeight: FontWeight.w600,
                                        ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                  ),
                  const SizedBox(width: 8),
                  // Never squeezed by the name; a huge amount shrinks to fit.
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: math.min(140, line.maxWidth * 0.4),
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Text(
                        money,
                        key: ValueKey('row-amount-${t.id}'),
                        maxLines: 1,
                        style: theme.textTheme.labelLarge?.copyWith(
                          height: 1.25,
                          color: muted
                              ? AppTheme.textFaint
                              : credit
                              ? AppTheme.creditColor
                              : AppTheme.debitColor,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Tooltip(
              message: full,
              waitDuration: const Duration(milliseconds: 600),
              excludeFromSemantics: true,
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(text: '${d.frequency} · ${d.start}'),
                    if (d.end != null) TextSpan(text: ' · ${d.end}'),
                  ],
                ),
                key: ValueKey('row-line2-${t.id}'),
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: detail,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// A sync's two lines (spec 015): "Sync" and its balance in the neutral
  /// sync colour, then "3 Mar 2027 · Actual balance" with a drift chip, or
  /// why it has no effect.
  Widget _syncLines(BuildContext context, BudgetEvent t) {
    final theme = Theme.of(context);
    final r = sync;
    final muted = !t.active;
    final superseded = r?.superseded ?? false;
    final beforeSeed = r?.beforeSeed ?? false;
    final drift = r?.drift;
    final date = formatOccurrenceDate(t.startDate);
    final balance = formatSyncBalance(t.amount);
    final line2 = syncRowDetail(date, r);
    final detail = theme.textTheme.bodySmall?.copyWith(
      color: muted ? AppTheme.textFaint : AppTheme.textMuted,
      height: 1.25,
    );
    final showDrift = drift != null && !superseded && !beforeSeed && t.active;
    final label = [
      'Sync',
      balance,
      if (beforeSeed || superseded) '$date, $line2' else line2,
      if (showDrift) driftLabel(drift),
      if (muted) 'hidden and excluded from balance',
    ].join(', ');
    return Semantics(
      label: label,
      child: ExcludeSemantics(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              key: ValueKey('row-line1-${t.id}'),
              children: [
                Expanded(
                  child: Text(
                    'Sync',
                    maxLines: 1,
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: muted ? AppTheme.textFaint : null,
                      height: 1.25,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Text(
                      balance,
                      key: ValueKey('row-amount-${t.id}'),
                      maxLines: 1,
                      style: theme.textTheme.labelLarge?.copyWith(
                        height: 1.25,
                        color: muted || superseded || beforeSeed
                            ? AppTheme.textFaint
                            : AppTheme.syncColor,
                        decoration: superseded || beforeSeed
                            ? TextDecoration.lineThrough
                            : null,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            Row(
              children: [
                Expanded(
                  child: Text(
                    line2,
                    key: ValueKey('row-line2-${t.id}'),
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: detail,
                  ),
                ),
                if (showDrift) ...[
                  const SizedBox(width: 6),
                  Container(
                    key: ValueKey('row-drift-${t.id}'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: AppTheme.syncSoft,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      driftLabel(drift),
                      maxLines: 1,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: AppTheme.syncColor,
                        height: 1.2,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Show / hide: one compact eye toggle per row (eye: shown on the
  /// timeline and counted in the balance; eye-off: hidden from the timeline
  /// and excluded from the balance: the event's `enabled` flag). Pressing
  /// it flips it; dragging on across rows sets each to the same value.
  /// Enter / Space (and screen readers) toggle it too.
  Widget _eyeToggle(BudgetEvent t, String name, bool touch) {
    final size = touch ? 44.0 : 36.0;
    final shown = t.enabled;
    final label = shown
        ? 'Shown and counted in balance'
        : 'Hidden and excluded from balance';
    // The press itself is the paint recognizer's (it wins the pointer at
    // once); onPressed serves the keyboard and screen readers.
    // One node: a toggle named for the event, on = shown and counted.
    final button = MergeSemantics(
      child: Semantics(
        toggled: shown,
        label: 'Show $name (on the timeline and in the balance)',
        child: IconButton(
          padding: EdgeInsets.zero,
          visualDensity: VisualDensity.compact,
          constraints: BoxConstraints.tightFor(width: size, height: size),
          onPressed: readOnly ? null : () => onToggle(!shown),
          icon: Icon(
            shown ? eventShownIcon : eventHiddenIcon,
            size: 20,
            color: shown ? AppTheme.accent : AppTheme.textFaint,
          ),
        ),
      ),
    );
    return Tooltip(
      message: label,
      waitDuration: const Duration(milliseconds: 600),
      excludeFromSemantics: true,
      child: SizedBox(
        key: ValueKey('row-eye-${t.id}'),
        width: size,
        height: size,
        child: readOnly
            ? Center(child: button)
            : RawGestureDetector(
                behavior: HitTestBehavior.opaque,
                gestures: {
                  _PaintDragRecognizer:
                      GestureRecognizerFactoryWithHandlers<
                        _PaintDragRecognizer
                      >(_PaintDragRecognizer.new, (r) {
                        r.onStart = onPaintStart;
                      }),
                },
                child: Center(child: button),
              ),
      ),
    );
  }
}

/// Overflow menu for a Transactions row: Edit, Move to…, Delete.
/// "Move to…" drills into the destination list in the same menu so it
/// stays on-screen on a phone (a cascading [SubmenuButton] opens off the
/// right edge).
class _RowMoveMenu extends StatefulWidget {
  const _RowMoveMenu({
    required this.event,
    required this.name,
    required this.touch,
    required this.moveTargets,
    required this.onEdit,
    required this.onMoveTo,
    required this.onDelete,
  });

  final BudgetEvent event;
  final String name;
  final bool touch;
  final List<BudgetStream> moveTargets;

  /// Opens the event's editor (as tapping the row does).
  final VoidCallback onEdit;
  final ValueChanged<BudgetStream> onMoveTo;
  final VoidCallback onDelete;

  @override
  State<_RowMoveMenu> createState() => _RowMoveMenuState();
}

class _RowMoveMenuState extends State<_RowMoveMenu> {
  final _controller = MenuController();
  bool _picking = false;
  bool _reopening = false;

  BudgetEvent get t => widget.event;

  void _swap(bool picking) {
    _reopening = true;
    setState(() => _picking = picking);
    _controller.close();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reopening = false;
      if (mounted) _controller.open();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final iconColor = theme.iconTheme.color;
    return AppMenuAnchor(
      controller: _controller,
      onClose: () {
        if (_reopening || !mounted) return;
        if (_picking) setState(() => _picking = false);
      },
      menuChildren: [
        if (_picking) ...[
          MenuItemButton(
            leadingIcon: const Icon(Icons.arrow_back_rounded),
            onPressed: () => _swap(false),
            child: const Text('Move to…'),
          ),
          for (final a in widget.moveTargets)
            MenuItemButton(
              key: ValueKey('row-move-to-${t.id}-${a.id}'),
              leadingIcon: StreamIcon(
                size: 18,
                color: colorFromHex(a.color) ?? iconColor,
              ),
              onPressed: () {
                _controller.close();
                widget.onMoveTo(a);
              },
              child: Text(a.name),
            ),
        ] else ...[
          MenuItemButton(
            key: ValueKey('row-edit-${t.id}'),
            leadingIcon: const Icon(Icons.edit_outlined),
            onPressed: widget.onEdit,
            child: const Text('Edit'),
          ),
          _rootMoveItem(iconColor),
          MenuItemButton(
            // A mouse row also has a one-click delete icon, which keeps
            // the `row-delete-` key.
            key: ValueKey(
              widget.touch ? 'row-delete-${t.id}' : 'row-menu-delete-${t.id}',
            ),
            leadingIcon: Icon(
              Icons.delete_outline_rounded,
              color: AppTheme.debitColor,
            ),
            onPressed: widget.onDelete,
            child: const Text('Delete'),
          ),
        ],
      ],
      builder: (context, controller, _) => IconButton(
        key: ValueKey('row-menu-${t.id}'),
        tooltip: 'More for ${widget.name}',
        visualDensity: widget.touch
            ? VisualDensity.standard
            : VisualDensity.compact,
        padding: widget.touch ? null : EdgeInsets.zero,
        icon: const Icon(Icons.more_vert_rounded, size: 20),
        onPressed: () =>
            controller.isOpen ? controller.close() : controller.open(),
      ),
    );
  }

  Widget _rootMoveItem(Color? iconColor) {
    if (t.isTransfer) {
      return MenuItemButton(
        key: ValueKey('row-move-${t.id}'),
        leadingIcon: const Icon(Icons.drive_file_move_outline),
        onPressed: null,
        child: const Text("Transfers can't be moved"),
      );
    }
    if (widget.moveTargets.isEmpty) {
      return MenuItemButton(
        key: ValueKey('row-move-${t.id}'),
        leadingIcon: const Icon(Icons.drive_file_move_outline),
        onPressed: null,
        child: const Text('No other streams to move to'),
      );
    }
    return MenuItemButton(
      key: ValueKey('row-move-${t.id}'),
      leadingIcon: const Icon(Icons.drive_file_move_outline),
      trailingIcon: const Icon(Icons.chevron_right_rounded),
      onPressed: () => _swap(true),
      child: const Text('Move to…'),
    );
  }
}

class _Editing {
  const _Editing(this.event);
  final BudgetEvent? event;
}

/// List badge for one side of a transfer (⇄ instead of in/out arrow).
/// A sync row's badge: the tick in the neutral sync colour (spec 015).
class _SyncBadge extends StatelessWidget {
  const _SyncBadge({this.muted = false});

  final bool muted;

  @override
  Widget build(BuildContext context) {
    final c = muted ? AppTheme.textFaint : AppTheme.syncColor;
    return Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: c.withValues(alpha: 0.16),
        border: Border.all(color: c, width: 1.5),
      ),
      child: Icon(syncTypeIcon, size: 16, color: c),
    );
  }
}

class _TransferBadge extends StatelessWidget {
  const _TransferBadge({this.muted = false});

  final bool muted;

  @override
  Widget build(BuildContext context) {
    final color = muted ? AppTheme.textFaint : AppTheme.transferColor;
    return Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: muted ? AppTheme.overlay : AppTheme.transferSoft,
        borderRadius: BorderRadius.circular(9),
      ),
      child: Icon(Icons.swap_horiz_rounded, size: 16, color: color),
    );
  }
}
