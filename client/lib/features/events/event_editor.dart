import 'dart:async';
import 'dart:convert';

import 'package:budget_formula/budget_formula.dart'
    show fieldSpecs, intervalSpec;
import 'package:budget_recurrence/budget_recurrence.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../boot/kb_hotspot.dart';
import '../../boot/page_stub.dart'
    if (dart.library.js_interop) '../../boot/page_web.dart';
import '../../boot/soft_keyboard.dart';

import '../../data/api_client.dart';
import '../../data/models.dart';
import '../../widgets/conflict_dialog.dart';
import '../../state/realtime_providers.dart';
import '../../data/last_category.dart';
import '../../state/auth_providers.dart';
import '../../state/providers.dart';
import '../../theme/app_theme.dart';
import '../../widgets/stream_picker.dart';
import '../../widgets/confirm_dialog.dart';
import '../../widgets/money_text.dart';
import '../../widgets/frequency_picker.dart';
import '../../widgets/formula/formula_style.dart' show formatFieldValue;
import '../../widgets/formula/formula_field.dart';
import '../../widgets/after_transition.dart';
import '../../widgets/ui.dart';
import '../timeline/occurrence_dates.dart';
import '../timeline/occurrence_info.dart';
import '../categories/categories_manager.dart';
import '../categories/category_usage_pills.dart';
import '../../data/category_tree.dart';
import '../loans/loan_form.dart';
import '../loans/loan_models.dart';
import '../loans/loan_summary_panel.dart';
import 'event_type_buttons.dart';
import 'event_types.dart';
import 'sync_format.dart';
import '../timeline/stack_lanes.dart';
import '../../widgets/app_menu_anchor.dart';

enum EditorAction {
  created,
  saved,
  deleted,
  skipsChanged,

  /// Save once-off: one occurrence ([EditorOutcome.date]) overridden.
  overridden,

  /// One occurrence's override cleared (back to the series value).
  overrideCleared,

  /// Every override of the series cleared.
  overridesCleared,

  /// From now on: the series was split at [EditorOutcome.date].
  split,

  /// The dot popup's Trim: the series now ends on [EditorOutcome.date].
  trimmed,
}

/// The editor's save choices on a repeating series' occurrence.
enum SaveOption { series, onceOff, fromNowOn }

/// What happened in one editor session, so callers can report it
/// accurately (and offer undo).
class EditorOutcome {
  const EditorOutcome({
    required this.action,
    required this.event,
    this.previous,
    this.skipped = const {},
    this.restored = const {},
    this.skippedBefore = const {},
    this.date,
    this.original,
  });

  final EditorAction action;

  /// The occurrence an override / split applies to.
  final DateTime? date;

  /// Split: the original series as shortened (it now ends the day before
  /// [date]); [event] is the new series (or, on the first occurrence,
  /// the updated whole series).
  final BudgetEvent? original;

  /// Created / saved / deleted series (for skips: the series).
  final BudgetEvent event;

  /// The series as it was before a save (for undo).
  final BudgetEvent? previous;

  /// Occurrences newly skipped / restored in this session.
  final Set<DateTime> skipped;
  final Set<DateTime> restored;

  /// Skipped occurrences when the editor opened (to restore after undoing
  /// a delete).
  final Set<DateTime> skippedBefore;
}

/// Opens the event series editor as a side panel.
///
/// [focusDate] is the occurrence the user clicked on the timeline: it is
/// highlighted in the preview and offers skip / unskip. [skippedDates] are
/// that series' currently skipped occurrences. Returns the saved (or
/// deleted) event when anything changed, else null.
Future<EditorOutcome?> showEventEditor(
  BuildContext context, {
  required String streamId,
  BudgetEvent? existing,
  DateTime? initialDate,
  DateTime? initialEndDate,
  bool onceOnly = false,
  DateTime? focusDate,
  Set<DateTime> skippedDates = const {},
  bool readOnly = false,
}) {
  // Still inside the tap: lets iOS / Android web raise the keyboard for
  // the Amount field that focuses once the panel is built.
  if (!readOnly && existing == null) primeSoftKeyboard(decimal: true);
  return showSidePanel<EditorOutcome>(
    context,
    label: existing == null ? 'New event' : 'Edit event',
    transitionDuration: instantSoftKeyboardOpen && existing == null && !readOnly
        ? Duration.zero
        : const Duration(milliseconds: 220),
    builder: (context) => EventEditor(
      streamId: streamId,
      existing: existing,
      initialDate: initialDate,
      initialEndDate: initialEndDate,
      onceOnly: onceOnly,
      focusDate: focusDate,
      skippedDates: skippedDates,
      readOnly: readOnly,
    ),
  );
}

class EventEditor extends ConsumerStatefulWidget {
  const EventEditor({
    super.key,
    required this.streamId,
    this.existing,
    this.initialDate,
    this.initialEndDate,
    this.onceOnly = false,
    this.focusDate,
    this.skippedDates = const {},
    this.onDone,
    this.onClosePanel,
    this.readOnly = false,
  });

  /// Viewer access: fields are shown but can't be changed or saved.
  final bool readOnly;

  /// Called instead of popping the route when embedded in another panel.
  final ValueChanged<EditorOutcome?>? onDone;

  /// When embedded: closes the whole host panel (the X button).
  final ValueChanged<EditorOutcome?>? onClosePanel;

  final String streamId;
  final BudgetEvent? existing;
  final DateTime? initialDate;

  /// New repeating event only: pre-fill Ends "On date" with this day
  /// (inclusive, like the field itself), e.g. a selected period's end.
  final DateTime? initialEndDate;
  final bool onceOnly;
  final DateTime? focusDate;
  final Set<DateTime> skippedDates;
  @override
  ConsumerState<EventEditor> createState() => _EventEditorState();
}

class _EventEditorState extends ConsumerState<EventEditor> {
  /// Editing a saved loan (spec 003): its kind is locked.
  bool get _isLoan => widget.existing?.isLoan ?? false;

  /// Editing a saved sync (spec 015): its kind is locked too.
  bool get _isSync => widget.existing?.isSync ?? false;

  /// The Sync kind is picked: one "Actual balance" field and a date.
  late bool _syncMode;

  /// The sync's balance (signed spec `event.syncBalance`).
  late final FormulaEditingController _balance;

  /// The draft's `/project` outcome on its day (with the day's other
  /// syncs); null until loaded.
  List<SyncRecord>? _syncPreview;
  Timer? _syncPreviewTimer;
  int _syncPreviewSeq = 0;

  /// Viewer access: fields disabled and no Save.
  bool get _readOnly => widget.readOnly;

  /// The Loan kind is picked: the loan form replaces the amount and
  /// schedule (spec 003 §5).
  late bool _loanMode;
  LoanDraft? _loanDraft;

  /// Save-time (and server 400) loan errors by field (see [LoanForm]).
  Map<String, String> _loanErrors = const {};
  final _principalFocus = FocusNode(debugLabel: 'loan-principal');

  /// Loan is offered when creating in a stream without a loan, and is the
  /// (locked) kind of a saved loan.
  bool get _loanAllowed {
    if (widget.existing != null) return _isLoan;
    final events =
        ref.watch(eventsProvider(widget.streamId)).valueOrNull ?? const [];
    final stream = ref.watch(streamProvider(widget.streamId)).valueOrNull;
    return !(stream?.hasLoan ?? false) && !events.any((e) => e.isLoan);
  }

  final _formKey = GlobalKey<FormState>();

  /// The amount (spec 011): a plain number or a formula; read its
  /// [FormulaEditingController.formula] instead of parsing the text.
  late final FormulaEditingController _amount;

  /// Optional extra context under the category (no autofocus, no primer).
  late final TextEditingController _label;

  /// N and the end-after count take formulas too (spec 013).
  late final FormulaEditingController _interval;
  late final FormulaEditingController _count;
  late EventDirection _direction;

  /// Transfer mode: the series moves money between this stream and
  /// [_transfer]'s stream (the far side mirrors it with the opposite sign).
  late bool _transferMode;
  TransferLink? _transfer;
  String? _transferError;

  /// The structured rule picked (Once … Every N months); the N families
  /// read N from [_interval]. Day chips per family, so switching between
  /// week and month rules keeps each one's picks.
  late FreqRule _rule;
  Set<int> _weekDays = {};
  Set<int> _monthDays = {};

  /// A saved "every N days" (N > 1) keeps its N editable under Daily.
  late bool _dailyN;

  RecurrenceMode get _recurrenceMode =>
      _rule == FreqRule.once ? RecurrenceMode.once : RecurrenceMode.every;
  late EndMode _endMode;
  late DateTime _startDate;
  DateTime? _endDate;
  late bool _enabled;

  /// The category picked (null: the default, see [_category]). The
  /// category gives the event its name and the header / graph line colour.
  String? _categoryId;
  String? _categoryError;
  bool _saving = false;
  String? _endDateError;
  late Set<DateTime> _skipped;
  final Set<DateTime> _skipBusy = {};

  late Set<DateTime> _skippedInitially;
  late String _initialSignature;

  bool get _isNew => widget.existing == null;

  @override
  void initState() {
    super.initState();
    final id = widget.existing?.id;
    _openedEvent = id == null ? null : ref.read(remoteChangesProvider)[id]?.id;
    final existing = widget.existing;
    _categoryId = existing?.categoryId;
    _label = TextEditingController(text: existing?.label ?? '');
    // A formula event shows its formula, not the number it resolves to.
    final expr = ServerFeatures.variables ? existing?.amountExpr : null;
    _amount = FormulaEditingController(
      text: expr ?? existing?.amount.toString() ?? '',
      spec: fieldSpecs['event.amount']!,
      formulasEnabled: ServerFeatures.variables,
    );
    _syncMode = existing?.isSync ?? false;
    _balance = FormulaEditingController(
      text: _syncMode ? (expr ?? existing!.amount.toString()) : '',
      spec: fieldSpecs['event.syncBalance']!,
      formulasEnabled: ServerFeatures.variables,
    );
    final broken = existing?.exprErrors?['amount'];
    if (expr != null && broken is Map && broken['message'] is String) {
      (_syncMode ? _balance : _amount).flag(
        broken['message'] as String,
        existing!.amount,
      );
    }
    final savedFreq = existing?.frequency;
    final on = ServerFeatures.variables;
    final intervalExpr = on ? existing?.intervalExpr : null;
    _interval = FormulaEditingController(
      text:
          intervalExpr ??
          '${savedFreq != null && savedFreq.interval > 1 ? savedFreq.interval : 2}',
      spec: intervalSpec(1),
      formulasEnabled: on,
    );
    final countExpr = on ? existing?.occurrenceCountExpr : null;
    _count = FormulaEditingController(
      text: countExpr ?? (existing?.occurrenceCount ?? 12).toString(),
      spec: fieldSpecs['event.count']!,
      formulasEnabled: on,
    );
    if (intervalExpr != null) {
      flagSavedError(
        _interval,
        existing!.exprErrors,
        'interval',
        Decimal.fromInt(savedFreq?.interval ?? 1),
      );
    }
    if (countExpr != null) {
      flagSavedError(
        _count,
        existing!.exprErrors,
        'count',
        Decimal.fromInt(existing.occurrenceCount ?? 1),
      );
    }
    _direction = existing?.direction ?? EventDirection.debit;
    _transfer = existing?.transfer;
    _transferMode = _transfer != null;
    // New events start as a one-off from every entry point (saved
    // ones keep theirs). Switching to Repeats starts at every 1 week.
    _rule = widget.onceOnly || existing == null
        ? FreqRule.once
        : existing.frequency.rule;
    _dailyN = _rule == FreqRule.daily && (savedFreq?.interval ?? 1) > 1;
    if (savedFreq != null && savedFreq.rule.weekFamily) {
      _weekDays = {...savedFreq.days};
    } else if (savedFreq != null && savedFreq.rule.monthFamily) {
      _monthDays = {...savedFreq.days};
    }
    _endMode = existing?.endMode ?? EndMode.never;
    if (existing == null && _recurrenceMode == RecurrenceMode.once) {
      _endMode = EndMode.never;
    }
    final start = existing?.startDate ?? widget.initialDate ?? DateTime.now();
    _startDate = DateTime(start.year, start.month, start.day);
    _endDate = existing?.endDate;
    final presetEnd = widget.initialEndDate;
    if (existing == null &&
        presetEnd != null &&
        _recurrenceMode == RecurrenceMode.every) {
      _endMode = EndMode.untilDate;
      _endDate = DateTime(presetEnd.year, presetEnd.month, presetEnd.day);
    }
    _enabled = existing?.enabled ?? true;
    _loanMode = existing?.isLoan ?? false;
    if (_loanMode) {
      _loanDraft =
          LoanDraft.fromEvent(existing!) ?? LoanDraft.initial(_startDate)
            ..principal = existing.amount.toString();
    }
    _skipped = {for (final d in widget.skippedDates) _day(d)};
    _skippedInitially = {..._skipped};
    _initialSignature = _signature();
    if (_syncMode) _scheduleSyncPreview(immediate: true);
    // Take focus even when swapped in place of another widget, so Esc and
    // Ctrl+Enter reach this editor's shortcuts.
    FocusManager.instance.addListener(_onEditorFocusChange);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!_readOnly && widget.existing == null) {
        // First frame: still close to the opening tap, so iOS / Android
        // web can raise the keyboard (see [primeSoftKeyboard]). Only
        // for an explicit New event, never when opening an existing one.
        _focusAmount();
        // Again once the panel / switcher has actually finished, unless
        // the user has already moved focus inside the editor. Something
        // closing in the same frame (the New ▾ menu restoring its focus)
        // or the opening route can otherwise take it away.
        _openWait.schedule(context, _focusAmountIfIdle);
      } else if (!coarsePointer) {
        // Existing / read-only: take shortcut focus on desktop only,
        // on a non-text node so Amount is not autofocused.
        _shortcutFocus.requestFocus();
      }
    });
  }

  final _openWait = TransitionWait();

  /// Amount (or the loan principal) unless the user already moved focus
  /// inside this editor during the open transition.
  void _focusAmountIfIdle() {
    if (!mounted || _amountFocus.hasFocus || _principalFocus.hasFocus) return;
    final primary = FocusManager.instance.primaryFocus;
    final inEditor =
        primary != null &&
        primary != _scope &&
        primary.ancestors.contains(_scope);
    if (!inEditor) _focusAmount();
  }

  /// The event's category: the one picked (or the saved one), else the
  /// last one used in this stream, else the first. Null only while the
  /// list loads or when the stream has none.
  Category? get _category {
    final list =
        ref.read(categoriesProvider(widget.streamId)).valueOrNull ??
        const <Category>[];
    Category? by(String? id) =>
        id == null ? null : list.where((c) => c.id == id).firstOrNull;
    if (_categoryId != null) {
      final picked = by(_categoryId);
      if (picked != null || list.isEmpty) return picked;
    }
    // An existing event keeps its own (by name when its id isn't known).
    final existing = widget.existing;
    if (existing != null) {
      final key = normalizeCategoryName(existing.name).toLowerCase();
      final named = list.where((c) => c.name.toLowerCase() == key).firstOrNull;
      if (named != null) return named;
    }
    final userId = ref.read(authProvider).valueOrNull?.user?.id;
    final preferred =
        sessionOrStoredLastCategory(ref, widget.streamId) ??
        readStoredLastCategory(widget.streamId, userId: userId);
    final events =
        ref.read(eventsProvider(widget.streamId)).valueOrNull ?? const [];
    return defaultNewEventCategory(
      categories: list,
      preferredId: preferred,
      recentEvents: events,
    );
  }

  /// The header's colour: the category's.
  Color get _color =>
      colorFromHex(_category?.color) ??
      colorFromHex(widget.existing?.color) ??
      laneColor(0);

  Future<void> _createCategory() async {
    final created = await showCreateCategoryDialog(
      context,
      streamId: widget.streamId,
    );
    if (!mounted) return;
    setState(() {
      if (created != null) _categoryId = created;
      _categoryError = null;
    });
    if (created != null) {
      ref.invalidate(categoryUsageProvider(widget.streamId));
    }
  }

  final _scope = FocusScopeNode(debugLabel: 'EventEditor');

  /// Desktop shortcut focus when editing an existing event (Esc,
  /// Ctrl+Enter) without landing on Amount, which would raise the
  /// number pad.
  final _shortcutFocus = FocusNode(
    debugLabel: 'editor-shortcuts',
    skipTraversal: true,
  );

  /// Amount comes first (focused on open of a *new* event only), then
  /// the type, the category and the schedule.
  final _amountFocus = FocusNode(debugLabel: 'editor-amount');

  /// Last text field the user was in. Survives the blur that a type
  /// pill tap causes, so we can restore Amount without stealing focus
  /// from Label (or another editor field).
  _EditorTextFocus _lastTextFocus = _EditorTextFocus.amount;

  bool get _shouldRestoreAmountFocus =>
      _lastTextFocus != _EditorTextFocus.other;

  void _onEditorFocusChange() {
    final primary = FocusManager.instance.primaryFocus;
    final _EditorTextFocus? next;
    if (_amountFocus.hasFocus || _principalFocus.hasFocus) {
      next = _EditorTextFocus.amount;
    } else if (_isOtherEditorTextField(primary)) {
      next = _EditorTextFocus.other;
    } else {
      // Focus went to a button, the scope, or nowhere: keep the last
      // text field so a type-pill blur does not look like "idle".
      return;
    }
    if (next == _lastTextFocus) return;
    final focus = next;
    if (!mounted) {
      _lastTextFocus = focus;
      return;
    }
    setState(() => _lastTextFocus = focus);
  }

  bool _isOtherEditorTextField(FocusNode? node) {
    if (node == null || node == _amountFocus || node == _principalFocus) {
      return false;
    }
    if (node == _scope || node == _shortcutFocus) return false;
    if (!node.ancestors.contains(_scope)) return false;
    final ctx = node.context;
    if (ctx == null) return false;
    // FocusNode.context is the Focus widget EditableText wraps around
    // the input, not the EditableText itself.
    return ctx.widget is EditableText ||
        ctx.findAncestorStateOfType<EditableTextState>() != null;
  }

  /// Lets a tap on Amount (or the loan principal / sync balance)
  /// unstick a blocked iOS primer handoff; see [onSoftKeyboardFieldPointer].
  Widget _keyboardField(Widget field) {
    return Listener(
      behavior: HitTestBehavior.deferToChild,
      onPointerDown: (_) => onSoftKeyboardFieldPointer(),
      child: field,
    );
  }

  FocusNode get _primaryNumericFocus =>
      _loanMode && !_syncMode ? _principalFocus : _amountFocus;

  Timer? _restoreAmountTimer;

  /// Whether Amount (sync "Actual balance") or the loan "Amount
  /// borrowed" had focus when the type row was pressed, sampled on
  /// pointer down before the tap can blur it. Null when the type was
  /// activated without a pointer (keyboard / semantics).
  bool? _numericFocusedAtKindPress;
  int _kindTapSeq = 0;

  void _snapshotNumericFocusForKindTap() {
    _numericFocusedAtKindPress = _restoreNumericAfterKindTap;
  }

  /// Restore the primary numeric field after a type tap only if it was
  /// focused before the tap. A pill tap on mobile web blurs the field,
  /// so a blur that left focus nowhere still counts as "was focused"
  /// when the last text field was the numeric one. If Label (or any
  /// other text field) has focus, never steal it.
  bool get _restoreNumericAfterKindTap {
    if (_amountFocus.hasFocus || _principalFocus.hasFocus) return true;
    if (_isOtherEditorTextField(FocusManager.instance.primaryFocus)) {
      return false;
    }
    final pressed = _numericFocusedAtKindPress;
    if (pressed != null) return pressed;
    return _lastTextFocus != _EditorTextFocus.other;
  }

  /// Order after a type tap:
  /// 1. the keyboard-reshow (primer) logic has already run in the tap;
  /// 2. wait until the new layout (e.g. Loan's "Amount borrowed") is
  ///    built, then make that field Flutter's focused field;
  /// 3. start the primer → field handoff;
  /// 4. once the handoff has settled, re-focus the numeric field after
  ///    the frame, so a compatibility click or a handoff that landed on
  ///    Label (above "Amount borrowed" on a Loan) cannot keep it.
  void _restoreAmountAfterKindTap(bool restore) {
    final seq = ++_kindTapSeq;
    _restoreAmountTimer?.cancel();
    _refocusFallbackTimer?.cancel();
    if (!restore) return;
    _afterKindLayout(() {
      if (!_kindRestoreStillWanted(seq)) return;
      // Flutter-side focus (and a text connection for a field that was
      // swapped in under the same node) first, so the handoff targets
      // the field Flutter is editing.
      _kbSession = focusTextField(_primaryNumericFocus);
      var settled = false;
      void afterHandoff() {
        if (settled) return;
        settled = true;
        _refocusFallbackTimer?.cancel();
        if (!_kindRestoreStillWanted(seq)) return;
        _afterKindLayout(() => _refocusNumericAndDom(seq));
        // Late retries: a compatibility click can arrive after the
        // handoff on some mobile browsers.
        _restoreAmountTimer = Timer(const Duration(milliseconds: 350), () {
          _refocusNumericAndDom(seq);
        });
      }

      whenSoftKeyboardHandoffSettled(afterHandoff);
      // Safety net: if the proxy never reports the handoff settled,
      // still put focus back on the numeric field.
      _refocusFallbackTimer = Timer(
        const Duration(milliseconds: 1200),
        afterHandoff,
      );
    });
  }

  Timer? _refocusFallbackTimer;

  /// Labels of the DOM inputs for the primary numeric field, in priority
  /// order. A Loan's "Amount borrowed" sits below Label.
  List<String> get _primaryNumericLabels => _loanMode && !_syncMode
      ? const ['Amount borrowed']
      : _syncMode
      ? const ['Actual balance']
      : const ['Amount'];

  /// After the keyboard handoff: make sure Flutter's focus is on the
  /// primary numeric field, then hand the DOM focus to that same field
  /// (not Label, not the hidden proxy).
  void _refocusNumericAndDom(int seq) {
    if (!_kindRestoreStillWanted(seq)) return;
    _focusNumericNode();
    final rect = _primaryNumericRect();
    handoffSoftKeyboardToField(
      _primaryNumericLabels,
      left: rect?.left,
      top: rect?.top,
      width: rect?.width,
      height: rect?.height,
    );
  }

  /// Screen box of the primary numeric field, so the DOM handoff can find
  /// the editing input laid over it even when inputs have no aria-label
  /// (semantics off, as on a normal iPhone).
  Rect? _primaryNumericRect() {
    final ctx = _primaryNumericFocus.context;
    if (ctx == null || !ctx.mounted) return null;
    final box = ctx.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  void _afterKindLayout(VoidCallback f) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_primaryNumericFocus.context == null) {
        // The switched-in field is not laid out yet: try next frame.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) f();
        });
        WidgetsBinding.instance.scheduleFrame();
        return;
      }
      f();
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  bool _kindRestoreStillWanted(int seq) {
    if (!mounted || seq != _kindTapSeq || _readOnly) return false;
    // Deliberately no "is Label focused?" check here: a compatibility
    // click after Sync → Loan focuses Label, and that is exactly what
    // this restore has to undo. Whether to restore was decided from the
    // focus *before* the tap ([_restoreNumericAfterKindTap]).
    return true;
  }

  /// The keyboard session this editor last handed off in (see
  /// [focusTextField]); released on dispose unless a newer one (the next
  /// editor's tap) has started since.
  int? _kbSession;

  /// Opening a new event: focus the primary numeric field and start the
  /// keyboard handoff if that field is in the tree.
  void _focusAmount() {
    if (_readOnly) return;
    if (_primaryNumericFocus.context == null) return;
    _kbSession = focusTextField(_primaryNumericFocus);
  }

  /// Flutter focus (and a live text connection) on the primary numeric
  /// field, without starting a new handoff.
  void _focusNumericNode() {
    if (_readOnly) return;
    focusTextField(_primaryNumericFocus, handoff: false);
  }

  /// Everything the form would save, to detect unsaved edits.
  String _signature() {
    final d = _draft();
    return [
      _categoryId,
      _label.text.trim(),
      d.direction,
      _amount.text.trim(),
      d.startDate,
      d.recurrenceMode,
      d.frequency,
      d.endMode,
      d.endDate,
      d.occurrenceCount,
      d.enabled,
      d.transfer?.peerStreamId,
      if (_loanMode) jsonEncode(d.loan),
      if (_syncMode) 'sync:${_balance.text.trim()}',
    ].join('|');
  }

  bool get _dirty => _signature() != _initialSignature;

  String? get _trimmedLabel {
    final v = _label.text.trim();
    return v.isEmpty ? null : v;
  }

  EditorOutcome? _outcome(
    EditorAction? action, [
    BudgetEvent? t,
    DateTime? date,
    BudgetEvent? original,
  ]) {
    final added = _skipped.difference(_skippedInitially);
    final removed = _skippedInitially.difference(_skipped);
    final existing = widget.existing;
    if (action == null) {
      if (existing == null || (added.isEmpty && removed.isEmpty)) return null;
      action = EditorAction.skipsChanged;
    }
    return EditorOutcome(
      action: action,
      event: t ?? existing!,
      previous: existing,
      skipped: added,
      restored: removed,
      skippedBefore: _skippedInitially,
      date: date,
      original: original,
    );
  }

  @override
  void dispose() {
    _restoreAmountTimer?.cancel();
    _refocusFallbackTimer?.cancel();
    FocusManager.instance.removeListener(_onEditorFocusChange);
    // Drop a leftover primer / focus patch of this editor's own keyboard
    // session so the next New event can take Amount again (FAB /
    // date-bubble closes have no list to call [releaseSoftKeyboard]
    // from). Not a newer session: this editor may still be animating
    // out while the next one's tap has already raised the keyboard.
    final session = _kbSession;
    if (session != null) releaseSoftKeyboard(session: session);
    _amount.dispose();
    _label.dispose();
    _balance.dispose();
    _syncPreviewTimer?.cancel();
    _interval.dispose();
    _count.dispose();
    _scope.dispose();
    _shortcutFocus.dispose();
    _openWait.cancel();
    _amountFocus.dispose();
    _principalFocus.dispose();
    super.dispose();
  }

  static DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

  int get _intervalValue => (_interval.typedInt ?? 2).clamp(1, maxRuleInterval);

  /// The rule uses N (every N weeks / months, a saved every N days).
  bool get _usesInterval =>
      _rule == FreqRule.everyNWeeks ||
      _rule == FreqRule.everyNMonths ||
      (_rule == FreqRule.daily && _dailyN);

  /// N's formula text (null: plain or not used).
  String? get _intervalExpr => _usesInterval ? _interval.formula.expr : null;

  bool get _endsAfterCount =>
      _recurrenceMode == RecurrenceMode.every && _endMode == EndMode.count;

  /// The count's formula text (null: plain or not ending after a count).
  String? get _countExpr => _endsAfterCount ? _count.formula.expr : null;

  /// The rule as picked (N families read [_interval]; days per family).
  Frequency get _frequency {
    final n = _intervalValue;
    return switch (_rule) {
      FreqRule.once => Frequency.once,
      FreqRule.daily => Frequency(FreqRule.daily, interval: _dailyN ? n : 1),
      FreqRule.weekly => Frequency(FreqRule.weekly, days: _weekDays.toList()),
      FreqRule.everyNWeeks => Frequency(
        FreqRule.everyNWeeks,
        interval: n,
        days: _weekDays.toList(),
      ),
      FreqRule.monthly => Frequency(
        FreqRule.monthly,
        days: _monthDays.toList(),
      ),
      FreqRule.everyNMonths => Frequency(
        FreqRule.everyNMonths,
        interval: n,
        days: _monthDays.toList(),
      ),
    };
  }

  /// I own this stream (spec 004: only the owner links an offset).
  bool get _ownsStream =>
      ref.read(streamProvider(widget.streamId)).valueOrNull?.role.isOwner ??
      false;

  /// A sync's draft (spec 015): a once-off credit holding the signed
  /// balance; the server fixes its name and category.
  BudgetEvent _syncDraft() => BudgetEvent(
    id: widget.existing?.id ?? 'preview',
    streamId: widget.streamId,
    name: 'Sync',
    categoryId: widget.existing?.categoryId,
    direction: EventDirection.credit,
    amount: _balance.formula.value ?? Decimal.zero,
    amountExpr: _balance.formula.expr,
    startDate: _startDate,
    recurrenceMode: RecurrenceMode.once,
    endMode: EndMode.never,
    enabled: _enabled,
    color: widget.existing?.color ?? '#5AA9A3',
    kind: 'sync',
    version: widget.existing?.version,
  );

  /// Reloads the Calculated / Drift line (debounced while typing).
  void _scheduleSyncPreview({bool immediate = false}) {
    _syncPreviewTimer?.cancel();
    if (!_syncMode) return;
    _syncPreviewTimer = Timer(
      immediate ? Duration.zero : const Duration(milliseconds: 350),
      _loadSyncPreview,
    );
  }

  Future<void> _loadSyncPreview() async {
    if (!mounted || !_syncMode) return;
    // Half-typed ("-", "1e"): no preview until it parses.
    if (!_balance.formula.isValid) return;
    final seq = ++_syncPreviewSeq;
    try {
      final records = await ref
          .read(streamRepositoryProvider)
          .previewSync(
            widget.streamId,
            _syncDraft(),
            replacesEventId: _isSync ? widget.existing!.id : null,
          );
      if (!mounted || seq != _syncPreviewSeq) return;
      setState(() => _syncPreview = records);
    } catch (_) {
      // The line stays as it was; saving reports real problems.
    }
  }

  /// The draft's own record in [_syncPreview].
  SyncRecord? get _syncSelf =>
      _syncPreview?.where((r) => r.eventId.startsWith('preview-')).firstOrNull;

  BudgetEvent _draft({Decimal? amount, int? count, DateTime? endDate}) {
    if (_syncMode) return _syncDraft();
    final loan = _loanDraft;
    if (_loanMode && loan != null) {
      // A loan: a once-off debit drawdown of the principal (spec 002).
      return BudgetEvent(
        id: widget.existing?.id ?? 'preview',
        streamId: widget.streamId,
        name: _category?.name ?? widget.existing?.name ?? 'Loan',
        categoryId: _category?.id ?? widget.existing?.categoryId,
        direction: EventDirection.debit,
        amount: loan.principalValue ?? Decimal.zero,
        // Spec 013: the principal's formula is the loan event's amountExpr.
        amountExpr: loan.principalExpr,
        startDate: loan.start,
        recurrenceMode: RecurrenceMode.once,
        endMode: EndMode.never,
        enabled: _enabled,
        color: _category?.color ?? widget.existing?.color,
        label: _trimmedLabel,
        kind: 'loan',
        loan: loan.toJson(),
        offsetStreamIds: loan.offsetIds,
        offsetHidden: loan.offsetHidden,
        // Spec 004: only the owner sends a link, and only a change.
        offsetChange: _ownsStream && loan.offsetChanged ? loan.offsetIds : null,
      );
    }
    final parsedAmount = amount ?? _amount.formula.value ?? Decimal.zero;
    final repeating = _recurrenceMode == RecurrenceMode.every;
    final endMode = repeating ? _endMode : EndMode.never;
    final f = _frequency;
    return BudgetEvent(
      id: widget.existing?.id ?? 'preview',
      streamId: widget.streamId,
      name: _category?.name ?? widget.existing?.name ?? '',
      categoryId: _category?.id ?? widget.existing?.categoryId,
      direction: _direction,
      amount: parsedAmount,
      amountExpr: _amount.formula.expr,
      startDate: _startDate,
      recurrenceMode: _recurrenceMode,
      interval: f.legacyInterval,
      intervalExpr: _intervalExpr,
      unit: f.repeats ? RecurrenceUnit.fromJson(f.legacyUnit!) : null,
      days: f.days,
      endMode: endMode,
      endDate: endMode == EndMode.untilDate ? (endDate ?? _endDate) : null,
      occurrenceCount: endMode == EndMode.count
          ? (count ?? _count.typedInt ?? 1)
          : null,
      occurrenceCountExpr: _countExpr,
      enabled: _enabled,
      transfer: _transferMode ? _transfer : null,
      color: _category?.color ?? widget.existing?.color,
      label: _trimmedLabel,
    );
  }

  _Kind get _kind => _syncMode
      ? _Kind.sync
      : _loanMode
      ? _Kind.loan
      : _transferMode
      ? _Kind.transfer
      : (_direction == EventDirection.credit ? _Kind.credit : _Kind.debit);

  /// The live preview's draft: null while the loan is invalid.
  BudgetEvent? get _loanPreviewDraft {
    final loan = _loanDraft;
    if (loan == null || loan.principalValue == null) return null;
    if (loan.termsOrNull == null) return null;
    if (loan.formulaProblem != null) return null;
    return _draft();
  }

  /// [message] (engine / server) placed on its loan field.
  Map<String, String> _loanErrorMap(String message) {
    final at = loanErrorField(message);
    final text = friendlyLoanError(message);
    final key = switch (at.field) {
      LoanField.principal => 'principal',
      LoanField.start => 'start',
      LoanField.term => 'term',
      LoanField.firstRepayment => 'first',
      LoanField.chargeDay => 'chargeDay',
      LoanField.rate => 'rate-${at.row ?? 0}',
      LoanField.rateFrom => (at.row ?? 0) == 0 ? 'start' : 'from-${at.row}',
      LoanField.other => 'other',
    };
    return {key: text};
  }

  Widget _loanSections(ThemeData theme) {
    final loan = _loanDraft!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ro(
          SectionCard(
            title: 'Loan',
            icon: Icons.account_balance_outlined,
            child: LoanForm(
              draft: loan,
              readOnly: _readOnly,
              errors: _loanErrors,
              principalFocus: _principalFocus,
              onSubmit: _save,
              onChanged: () => setState(() => _loanErrors = const {}),
              streamId: widget.streamId,
              canEditOffset: _ownsStream,
            ),
          ),
        ),
        const SizedBox(height: 12),
        SectionCard(
          title: 'Summary',
          icon: Icons.insights_rounded,
          child: LoanPreview(
            streamId: widget.streamId,
            draft: _loanPreviewDraft,
            replacesEventId: _isLoan ? widget.existing!.id : null,
            onServerError: (message) {
              if (message == null || !mounted) return;
              setState(() => _loanErrors = _loanErrorMap(message));
            },
          ),
        ),
      ],
    );
  }

  bool get _receiving => _direction == EventDirection.credit;

  Widget _transferField(ThemeData theme) {
    final link = _transfer;
    final label = _receiving ? 'From stream' : 'To stream';
    return StreamPicker(
      keyPrefix: 'transfer',
      title: label,
      excludeStreamId: widget.streamId,
      // Both sides of a transfer change: only streams I can edit.
      editableOnly: true,
      currentStreamId: link?.peerStreamId,
      onSelected: (a) => setState(() {
        _transferError = null;
        _transfer = TransferLink(
          id: link?.id,
          peerEventId: link?.peerEventId,
          peerStreamId: a.id,
          peerStreamName: a.name,
        );
      }),
      builder: (context, open) => InkWell(
        key: const ValueKey('editor-transfer-stream'),
        onTap: _saving ? null : open,
        borderRadius: BorderRadius.circular(10),
        child: InputDecorator(
          decoration: InputDecoration(
            labelText: label,
            errorText: _transferError,
            prefixIcon: const Icon(Icons.swap_horiz_rounded),
            suffixIcon: const Icon(Icons.arrow_drop_down_rounded),
            helperText: link == null
                ? null
                : (_receiving
                      ? 'Mirrors as money out of ${link.streamLabel}'
                      : 'Arrives as money in to ${link.streamLabel}'),
          ),
          child: Text(
            link == null
                ? 'Choose stream'
                : '${_receiving ? 'From' : 'To'}: ${link.streamLabel}',
            style: link == null
                ? theme.textTheme.bodyLarge?.copyWith(color: AppTheme.textFaint)
                : theme.textTheme.bodyLarge,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }

  void _finish(EditorOutcome? outcome, {bool closePanel = false}) {
    if (closePanel && widget.onClosePanel != null) {
      widget.onClosePanel!(outcome);
    } else if (widget.onDone != null) {
      widget.onDone!(outcome);
    } else {
      Navigator.of(context).pop(outcome);
    }
  }

  /// Header tick: flush the in-progress Amount (iOS keyboard still up)
  /// into the field, then do exactly what Save / Create does.
  Future<void> _acceptFromHeader() async {
    if (_saving || _readOnly) return;
    flushSoftKeyboard();
    _amountFocus.unfocus();
    _principalFocus.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
    await Future<void>.delayed(Duration.zero);
    if (!mounted) return;
    await _save();
  }

  /// Cancel / Esc / close: confirms before discarding unsaved edits.
  void _closeUnlessMenu() {
    // A menu already consumed Esc. Shortcuts still receive the key
    // after HardwareKeyboard handlers in widget tests.
    if (AppMenuAnchor.escapeHandled) return;
    _close();
  }

  Future<void> _close({bool closePanel = false}) async {
    if (_saving) return;
    if (_dirty) {
      final discard = await showConfirmDialog(
        context,
        title: 'Discard changes?',
        message: _isNew
            ? 'This event has not been created yet.'
            : 'Your edits to this series have not been saved.',
        confirmLabel: 'Discard',
      );
      if (!discard || !mounted) return;
    }
    _finish(_outcome(null), closePanel: closePanel);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Rebuild when the categories change (names, colours, the default).
    ref.watch(categoriesProvider(widget.streamId));
    final name = _category?.name ?? widget.existing?.name ?? '';
    final title = _isNew
        ? 'New event'
        : (name.isEmpty ? 'Untitled series' : name);

    return PopScope(
      // Barrier clicks / system back go through the discard check too.
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close(closePanel: widget.onClosePanel != null);
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): _closeUnlessMenu,
          const SingleActivator(LogicalKeyboardKey.enter, control: true): _save,
          const SingleActivator(LogicalKeyboardKey.enter, meta: true): _save,
        },
        child: Focus(
          focusNode: _shortcutFocus,
          skipTraversal: true,
          child: FocusScope(
            node: _scope,
            // New events focus Amount explicitly; existing ones must
            // not autofocus any field (that raised the iOS number pad).
            autofocus: false,
            child: Form(
              key: _formKey,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _header(theme, title),
                  const Divider(),
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
                      children: [
                        ?_remoteBanner(theme),
                        // A loan has no per-date skip / override (spec 003).
                        if (widget.focusDate != null &&
                            !_isNew &&
                            !_isLoan &&
                            !_isSync) ...[
                          _focusBanner(theme),
                          const SizedBox(height: 12),
                        ],
                        if (widget.readOnly) ...[
                          const _ViewOnlyNote(),
                          const SizedBox(height: 12),
                        ],
                        _ro(_detailsSection(theme)),
                        const SizedBox(height: 12),
                        if (_syncMode)
                          _ro(_syncSection(theme))
                        else if (_loanMode)
                          _loanSections(theme)
                        else
                          _ro(_scheduleSection(theme)),
                        // Just Details and Schedule, new or edited: Include in
                        // balance is the list row's switch, skips / once-offs
                        // are kept as they are (saving never resets them).
                      ],
                    ),
                  ),
                  const Divider(),
                  _footer(theme),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Remote change event already known when the editor opened.
  int? _openedEvent;

  /// "Updated by X" when someone else changed this series while it's open
  /// (the form keeps your edits; saving then asks Reload / Overwrite).
  Widget? _remoteBanner(ThemeData theme) {
    final id = widget.existing?.id;
    if (id == null) return null;
    final ev = ref.watch(remoteChangesProvider)[id];
    if (ev == null || ev.id == _openedEvent) return null;
    final deleted = ev.action.endsWith('.deleted');
    final who = actorName(ref, widget.streamId, ev.actorId) ?? 'someone else';
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Container(
        key: const ValueKey('editor-remote-banner'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: AppTheme.warning.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: AppTheme.warning.withValues(alpha: 0.4)),
        ),
        child: Row(
          children: [
            const Icon(Icons.sync_rounded, size: 16, color: AppTheme.warning),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                deleted
                    ? 'Deleted by $who. Close to discard.'
                    : 'Updated by $who. Your edits are kept; saving will ask before overwriting.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: AppTheme.text,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _ro(Widget child) =>
      _readOnly ? IgnorePointer(child: ExcludeFocus(child: child)) : child;

  Widget _header(ThemeData theme, String title) {
    // The event's graph line colour, edge to edge; text and buttons in the
    // lane's near-white (with a soft shadow, as on the chart), the money
    // in / out badge on the lane's dark pill so its green / red reads.
    const fg = laneTextColor;
    const shadow = [Shadow(color: Color(0x66000000), blurRadius: 3)];
    return AnimatedContainer(
      key: const ValueKey('editor-header'),
      duration: const Duration(milliseconds: 160),
      color: _color,
      padding: EdgeInsets.fromLTRB(widget.onDone != null ? 4 : 16, 12, 8, 12),
      child: IconButtonTheme(
        data: IconButtonThemeData(
          style: IconButton.styleFrom(foregroundColor: fg),
        ),
        child: Row(
          children: [
            if (widget.onDone != null) ...[
              IconButton(
                key: const ValueKey('editor-back'),
                tooltip: 'Back to list (Esc)',
                onPressed: _close,
                icon: const Icon(Icons.arrow_back_rounded),
              ),
              const SizedBox(width: 4),
            ],
            DecoratedBox(
              decoration: BoxDecoration(
                color: laneAmountPillColor,
                borderRadius: BorderRadius.circular(12),
              ),
              child: _syncMode
                  ? SizedBox.square(
                      key: const ValueKey('editor-sync-badge'),
                      dimension: 36,
                      child: Icon(
                        syncTypeIcon,
                        size: 20,
                        color: _enabled
                            ? AppTheme.syncColor
                            : AppTheme.textFaint,
                      ),
                    )
                  : DirectionBadge(
                      credit: _direction == EventDirection.credit,
                      muted: !_enabled,
                      size: 36,
                    ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _isNew ? 'NEW' : (_isSync ? 'ONCE-OFF' : 'EVENT SERIES'),
                    style: theme.textTheme.labelSmall?.copyWith(
                      letterSpacing: 1,
                      color: fg,
                      fontWeight: FontWeight.w800,
                      shadows: shadow,
                    ),
                  ),
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleLarge?.copyWith(
                      color: fg,
                      shadows: shadow,
                    ),
                  ),
                ],
              ),
            ),
            if (!_readOnly)
              IconButton(
                key: const ValueKey('editor-accept'),
                tooltip: _isNew ? 'Create' : 'Save',
                onPressed: _saving ? null : _acceptFromHeader,
                icon: const Icon(Icons.check_rounded),
              ),
            IconButton(
              key: const ValueKey('editor-close'),
              tooltip: widget.onClosePanel != null
                  ? 'Close panel'
                  : 'Close (Esc)',
              onPressed: () => _close(closePanel: true),
              icon: const Icon(Icons.close_rounded),
            ),
          ],
        ),
      ),
    );
  }

  String _signed(Decimal signed) => formatSignedAmount(signed.toDouble());

  Widget _focusBanner(ThemeData theme) {
    final date = _day(widget.focusDate!);
    final skipped = _skipped.contains(date);
    final busy = _skipBusy.contains(date);
    final existing = widget.existing!;
    final override = existing.overrideOn(date);
    final String detail;
    if (skipped) {
      detail = 'Skipped: it does not affect the balance';
    } else if (override != null) {
      detail =
          'Once-off ${_signed(override.signed)} on this date · '
          'series ${_signed(existing.signedAmount)}';
    } else if (_offerSaveOptions) {
      detail =
          'Save changes the whole series. The arrow next to Save '
          'offers this date only, or from now on';
    } else {
      detail = 'Edits below change the whole series';
    }
    return Container(
      key: const ValueKey('focus-banner'),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
      decoration: AppTheme.panel(
        color: AppTheme.accentSoft.withValues(alpha: 0.6),
        edge: AppTheme.accent.withValues(alpha: 0.4),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                override != null
                    ? Icons.edit_calendar_rounded
                    : Icons.event_rounded,
                size: 18,
                color: AppTheme.accent,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Occurrence on ${formatOccurrenceDate(date)}',
                      style: theme.textTheme.labelLarge,
                    ),
                    Text(
                      detail,
                      key: const ValueKey('focus-banner-detail'),
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (!_readOnly)
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 4,
              children: [
                if (override != null)
                  TextButton.icon(
                    key: const ValueKey('editor-clear-override'),
                    onPressed: _saving ? null : () => _clearOverride(date),
                    icon: const Icon(Icons.restart_alt_rounded, size: 18),
                    label: Text(
                      'Reset to series ${_signed(existing.signedAmount)}',
                    ),
                  ),
                TextButton.icon(
                  key: const ValueKey('skip-occurrence'),
                  onPressed: busy ? null : () => _toggleSkip(date),
                  icon: Icon(
                    skipped ? Icons.replay_rounded : Icons.block_rounded,
                    size: 18,
                  ),
                  label: Text(skipped ? 'Unskip' : 'Skip this one'),
                ),
              ],
            ),
        ],
      ),
    );
  }

  /// The type buttons (spec 015 + type colours): the same five, in the
  /// same style, in a new and a saved event; ones that can't be chosen
  /// here are shown but not tappable (their tooltip says why).
  Widget _categoryPills() {
    final async = ref.watch(categoryUsageProvider(widget.streamId));
    final cats =
        ref.watch(categoriesProvider(widget.streamId)).valueOrNull ??
        const <Category>[];
    final entries = async.valueOrNull;
    final list = entries != null
        ? [for (final e in entries) e.category]
        : categoriesByUsage(cats);
    if (list.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: CategoryUsagePills(
        categories: list,
        selectedId: _category?.id,
        enabled: !_readOnly,
        onSelected: (c) => setState(() {
          _categoryId = c.id;
          _categoryError = null;
        }),
      ),
    );
  }

  Widget _kindButtons(bool loanAllowed) {
    final locked = _isLoan || _isSync;
    String? why(_Kind k) {
      if (_readOnly || k == _kind) return null;
      if (_isLoan) return 'A saved loan keeps its type';
      if (_isSync) return 'A saved sync keeps its type';
      return switch (k) {
        _Kind.loan when !_isNew => 'A saved event can\'t become a loan',
        _Kind.loan when !loanAllowed => 'This stream already has a loan',
        _Kind.sync when !_isNew => 'A saved event can\'t become a sync',
        _ => null,
      };
    }

    TypeButton<_Kind> b(_Kind k, String label, IconData icon, Color color) =>
        TypeButton(
          value: k,
          label: label,
          icon: icon,
          color: color,
          key: ValueKey('editor-kind-${k.name}'),
          enabled: why(k) == null,
          note: why(k),
        );
    Widget row = EventTypeButtons<_Kind>(
      key: const ValueKey('editor-kind'),
      buttons: [
        for (final (k, t) in const [
          (_Kind.credit, EventType.credit),
          (_Kind.debit, EventType.debit),
          (_Kind.transfer, EventType.transfer),
        ])
          b(k, t.label, t.icon, t.color),
        b(_Kind.loan, 'Loan', loanTypeIcon, loanTypeColor),
        b(
          _Kind.sync,
          EventType.sync.label,
          EventType.sync.icon,
          EventType.sync.color,
        ),
      ],
      selected: {_kind},
      onTap: _readOnly || locked ? null : _selectKind,
    );
    if (_readOnly || locked) return row;
    row = Listener(
      behavior: HitTestBehavior.deferToChild,
      onPointerDown: (_) {
        // Remember, before the pill tap can blur anything, whether the
        // primary numeric field had focus. Only then is it restored.
        _snapshotNumericFocusForKindTap();
        if (_shouldRestoreAmountFocus) primeSoftKeyboard(decimal: true);
      },
      child: row,
    );
    if (_shouldRestoreAmountFocus) {
      row = KbHotspot(id: 'editor-kind', kind: 'decimal', child: row);
    }
    return row;
  }

  void _selectKind(_Kind k) {
    final restore = _restoreNumericAfterKindTap;
    _numericFocusedAtKindPress = null;
    // Must stay synchronous: iOS only raises the keyboard for a
    // focus() inside the same user gesture that hid it (the pill tap).
    // Also restore when the already-selected type is tapped — that
    // tap still blurs the field and hides the keyboard on iOS.
    if (restore) primeSoftKeyboard(decimal: true);
    if (k == _kind) {
      _restoreAmountAfterKindTap(restore);
      return;
    }
    setState(() {
      final wasSync = _syncMode;
      _loanMode = k == _Kind.loan;
      _syncMode = k == _Kind.sync;
      if (_syncMode && !wasSync) {
        // The typed figure carries over (sign kept).
        if (_balance.text.trim().isEmpty) {
          _balance.text = _amount.text.trim();
        }
        _scheduleSyncPreview(immediate: true);
      } else if (!_syncMode && wasSync) {
        if (_amount.text.trim().isEmpty) {
          _amount.text = _balance.text.trim().replaceFirst('-', '');
        }
      }
      switch (k) {
        case _Kind.sync:
          _transferMode = false;
          _direction = EventDirection.credit;
        case _Kind.loan:
          _transferMode = false;
          _direction = EventDirection.debit;
          _loanDraft ??= LoanDraft.initial(_startDate)
            ..principal = _amount.text.trim();
          _loanErrors = const {};
        case _Kind.credit:
          _transferMode = false;
          _direction = EventDirection.credit;
        case _Kind.debit:
          _transferMode = false;
          _direction = EventDirection.debit;
        case _Kind.transfer:
          _transferMode = true;
          // A new transfer sends money out of this stream; an
          // existing receiving side keeps its direction.
          if (widget.existing?.transfer == null) {
            _direction = EventDirection.debit;
          }
      }
      _transferError = null;
    });
    _restoreAmountAfterKindTap(restore);
  }

  Widget _detailsSection(ThemeData theme) {
    const symbol = moneySymbol;
    final loanAllowed = _loanAllowed;
    return SectionCard(
      title: 'Details',
      icon: Icons.edit_note_rounded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_syncMode) ...[
            _keyboardField(
              FormulaField(
                key: const ValueKey('editor-sync-balance'),
                spec: fieldSpecs['event.syncBalance']!,
                scope: _amountScope(),
                controller: _balance,
                focusNode: _amountFocus,
                autofocus: !_readOnly && widget.existing == null,
                label: 'Actual balance',
                prefixText: symbol.isEmpty ? null : '$symbol ',
                hintText: '0.00',
                helperText: syncBalanceHint,
                formulasEnabled: ServerFeatures.variables,
                legacyKeyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _save(),
                onChanged: (_) {
                  setState(() {});
                  _scheduleSyncPreview();
                },
              ),
            ),
            ?_calculatedLine(theme),
            const SizedBox(height: 12),
          ] else if (!_loanMode) ...[
            _keyboardField(
              FormulaField(
                key: const ValueKey('editor-amount'),
                spec: fieldSpecs['event.amount']!,
                scope: _amountScope(),
                controller: _amount,
                focusNode: _amountFocus,
                autofocus: !_readOnly && widget.existing == null,
                label: _recurrenceMode == RecurrenceMode.every
                    ? 'Amount each time'
                    : 'Amount',
                prefixText: symbol.isEmpty ? null : '$symbol ',
                hintText: '0.00',
                formulasEnabled: ServerFeatures.variables,
                legacyKeyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                // Type and category always have a value: Enter / the
                // keyboard's Done saves (only when no suggestion is open).
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _save(),
                onChanged: (_) => setState(() {}),
              ),
            ),
            const SizedBox(height: 12),
          ],
          _kindButtons(loanAllowed),
          if (_transferMode && !_loanMode && !_syncMode) ...[
            const SizedBox(height: 12),
            _transferField(theme),
          ],
          if (!_syncMode) ...[
            const SizedBox(height: 14),
            _categoryPills(),
            CategoryPicker(
              streamId: widget.streamId,
              selectedId: _category?.id,
              enabled: !_readOnly,
              errorText: _categoryError,
              onCreate: _createCategory,
              onSelected: (c) => setState(() {
                _categoryId = c.id;
                _categoryError = null;
              }),
            ),
            const SizedBox(height: 12),
            _keyboardField(
              TextField(
                key: const ValueKey('editor-label'),
                controller: _label,
                enabled: !_readOnly,
                autofocus: false,
                textCapitalization: TextCapitalization.sentences,
                textInputAction: TextInputAction.done,
                maxLength: 60,
                onSubmitted: (_) => _save(),
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  labelText: 'Label',
                  hintText: 'Optional detail',
                  counterText: '',
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// "Calculated: \$1,222.22 · Drift +\$12.34" and a "Use calculated" chip
  /// (spec 015), from the draft's `/project` preview.
  Widget? _calculatedLine(ThemeData theme) {
    final self = _syncSelf;
    final calculated = self?.calculated;
    if (self == null || calculated == null) return null;
    final balance = _balance.formula.value;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 4,
        children: [
          Text(
            balance == null
                ? 'Calculated: ${formatSyncBalance(calculated)}'
                : calculatedLine(calculated, balance),
            key: const ValueKey('editor-sync-calculated'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: AppTheme.textMuted,
            ),
          ),
          if (!_readOnly)
            ActionChip(
              key: const ValueKey('editor-sync-use-calculated'),
              visualDensity: VisualDensity.compact,
              label: const Text('Use calculated'),
              onPressed: () {
                setState(() => _balance.text = calculated.toString());
                _scheduleSyncPreview();
              },
            ),
        ],
      ),
    );
  }

  /// A sync's schedule (spec 015): just its date (from the stream's
  /// start), the future hint and the same-day warning.
  Widget _syncSection(ThemeData theme) {
    final seed = ref
        .watch(streamProvider(widget.streamId))
        .valueOrNull
        ?.seedDate;
    final first = seed == null ? null : _day(seed);
    final today = _day(DateTime.now());
    final self = _syncSelf;
    final note = self == null
        ? null
        : sameDaySyncNote(self, _syncPreview ?? const []);
    Widget hint(String text, IconData icon, Color color, Key key) => Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Container(
        key: key,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: AppTheme.panel(
          color: color.withValues(alpha: 0.10),
          edge: color.withValues(alpha: 0.4),
          r: 10,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 16, color: color),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: theme.textTheme.bodySmall)),
          ],
        ),
      ),
    );
    return SectionCard(
      title: 'Date',
      icon: Icons.event_rounded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _dateField(
            key: const ValueKey('editor-start'),
            label: 'Date',
            value: _startDate,
            first: first,
            error: _endDateError,
            onPicked: (d) {
              setState(() {
                _startDate = d;
                _endDateError = null;
              });
              _scheduleSyncPreview(immediate: true);
            },
          ),
          if (_startDate.isAfter(today))
            hint(
              futureSyncHint,
              Icons.schedule_rounded,
              AppTheme.textMuted,
              const ValueKey('editor-sync-future'),
            ),
          if (note != null)
            hint(
              note,
              Icons.sync_problem_rounded,
              AppTheme.warning,
              const ValueKey('editor-sync-same-day'),
            ),
        ],
      ),
    );
  }

  Widget _dateField({
    required Key key,
    required String label,
    required DateTime? value,
    required ValueChanged<DateTime> onPicked,
    DateTime? first,
    String? error,
  }) {
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(10),
      onTap: () async {
        final picked = await showDatePicker(
          context: context,
          initialDate: value ?? first ?? _startDate,
          firstDate: first ?? DateTime(1970),
          lastDate: DateTime(2100),
        );
        if (picked != null) onPicked(_day(picked));
      },
      child: InputDecorator(
        decoration: InputDecoration(
          labelText: label,
          errorText: error,
          suffixIcon: const Icon(Icons.calendar_month_rounded, size: 18),
        ),
        child: Text(
          value == null ? 'Pick a date' : formatOccurrenceDate(value),
          style: TextStyle(
            color: value == null ? AppTheme.textFaint : AppTheme.text,
          ),
        ),
      ),
    );
  }

  /// Picks a rule: Once … Every N months (inline chips, no dialog).
  void _pickRule(FreqRule r) => setState(() {
    final wasOnce = _rule == FreqRule.once;
    _rule = r;
    if (r == FreqRule.once) {
      _endMode = EndMode.never;
      _endDateError = null;
      return;
    }
    final n = _interval.typedInt ?? 0;
    // A formula stays (its error says why it doesn't fit the rule).
    if ((r == FreqRule.everyNWeeks || r == FreqRule.everyNMonths) &&
        n < 2 &&
        !_interval.formula.isFormula) {
      _interval.text = '2';
    }
    // A new one from a selected period: repeating ends on its last day.
    final presetEnd = widget.initialEndDate;
    if (wasOnce && _isNew && presetEnd != null && _endMode == EndMode.never) {
      _endMode = EndMode.untilDate;
      _endDate = DateTime(presetEnd.year, presetEnd.month, presetEnd.day);
    }
  });

  /// The frequency picker, the day chips (fading in only for the week and
  /// month families) and the live phrase.
  Widget _frequencyBlock(ThemeData theme) {
    final week = _rule.weekFamily, month = _rule.monthFamily;
    final family = week ? 'week' : (month ? 'month' : 'none');
    final phrase = describeFrequency(_frequency, toRuleDate(_startDate));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('Frequency', style: theme.textTheme.bodySmall),
        const SizedBox(height: 6),
        FrequencyPicker(
          rule: _rule,
          interval: _interval,
          scope: _amountScope(),
          showDailyInterval: _dailyN,
          enabled: !_readOnly,
          onRuleChanged: _pickRule,
          onIntervalChanged: () => setState(() {}),
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            transitionBuilder: (child, a) => FadeTransition(
              opacity: a,
              child: SizeTransition(
                sizeFactor: a,
                alignment: Alignment.topCenter,
                child: child,
              ),
            ),
            child: family == 'none'
                ? const SizedBox(
                    key: ValueKey('no-days'),
                    width: double.infinity,
                  )
                : Padding(
                    key: ValueKey('days-$family'),
                    padding: const EdgeInsets.only(top: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          week
                              ? 'On these days (none: the start date\'s weekday)'
                              : 'On these days of the month (none: the '
                                    'start date\'s day)',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: AppTheme.textMuted,
                          ),
                        ),
                        const SizedBox(height: 6),
                        DayChips(
                          monthDays: month,
                          selected: week ? _weekDays : _monthDays,
                          enabled: !_readOnly,
                          onChanged: (v) => setState(() {
                            if (week) {
                              _weekDays = v;
                            } else {
                              _monthDays = v;
                            }
                          }),
                        ),
                      ],
                    ),
                  ),
          ),
        ),
        const SizedBox(height: 10),
        Text(
          phrase,
          key: const ValueKey('editor-freq-phrase'),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: AppTheme.accent,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }

  Widget _scheduleSection(ThemeData theme) {
    final repeating = _recurrenceMode == RecurrenceMode.every;
    return SectionCard(
      title: 'Schedule',
      icon: Icons.event_repeat_rounded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _dateField(
            key: const ValueKey('editor-start'),
            label: repeating ? 'Starts (first occurrence)' : 'Date',
            value: _startDate,
            onPicked: (d) => setState(() => _startDate = d),
          ),
          const SizedBox(height: 14),
          _frequencyBlock(theme),
          if (repeating) ...[
            const SizedBox(height: 14),
            Text('Ends', style: theme.textTheme.bodySmall),
            const SizedBox(height: 6),
            SegmentedButton<EndMode>(
              showSelectedIcon: false,
              // Narrow phones / large text: labels shrink, never clip or
              // wrap (as the loan form's segmented choices).
              segments: [
                for (final (mode, label) in const [
                  (EndMode.never, 'Never'),
                  (EndMode.untilDate, 'On date'),
                  (EndMode.count, 'After…'),
                ])
                  ButtonSegment(
                    value: mode,
                    label: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(label, maxLines: 1, softWrap: false),
                    ),
                  ),
              ],
              selected: {_endMode},
              onSelectionChanged: (value) => setState(() {
                _endMode = value.first;
                _endDateError = null;
                if (_endMode != EndMode.untilDate) _endDate = null;
              }),
            ),
            if (_endMode == EndMode.untilDate) ...[
              const SizedBox(height: 12),
              _dateField(
                key: const ValueKey('editor-end'),
                label: 'Last possible date',
                value: _endDate,
                first: _startDate,
                error: _endDateError,
                onPicked: (d) => setState(() {
                  _endDate = d;
                  _endDateError = null;
                }),
              ),
            ],
            if (_endMode == EndMode.count) ...[
              const SizedBox(height: 12),
              FormulaField(
                key: const ValueKey('editor-count'),
                spec: fieldSpecs['event.count']!,
                scope: _amountScope(),
                controller: _count,
                label: 'Number of occurrences',
                helperText: 'Includes the first one',
                suffixText: 'times',
                legacyKeyboardType: TextInputType.number,
                onSubmitted: (_) => _save(),
              ),
            ],
          ],
        ],
      ),
    );
  }

  /// Skips are stored per date; only offer them while the dates shown match
  /// the saved schedule.
  bool _sameScheduleAsSaved() {
    final e = widget.existing;
    if (e == null) return false;
    final d = _draft();
    return _day(e.startDate) == _day(d.startDate) &&
        e.frequency == d.frequency &&
        e.endMode == d.endMode &&
        e.endDate == d.endDate &&
        e.occurrenceCount == d.occurrenceCount;
  }

  /// Save offers "once-off" / "from now on" only when the editor was opened
  /// on one occurrence of a saved repeating series.
  bool get _offerSaveOptions =>
      !_isNew &&
      !_readOnly &&
      !_loanMode &&
      widget.focusDate != null &&
      widget.existing!.recurrenceMode == RecurrenceMode.every;

  bool get _focusIsFirst =>
      _day(widget.focusDate!) == _day(widget.existing!.startDate);

  /// Edits other than amount / direction (once-off can't apply those).
  bool get _onlyAmountChanged {
    final e = widget.existing!;
    final d = _draft();
    return d.name == e.name &&
        d.enabled == e.enabled &&
        _sameScheduleAsSaved() &&
        _transferMode == e.isTransfer &&
        d.transfer?.peerStreamId == e.transfer?.peerStreamId;
  }

  /// Why "Save once-off" is unavailable (null: available).
  String? get _onceOffBlock {
    if (!_onlyAmountChanged) {
      return 'Only the amount can change for one date';
    }
    final amount = _amount.formula.value;
    if (amount == null) return null; // the form validator explains
    final date = _day(widget.focusDate!);
    final e = widget.existing!;
    final current = e.overrideOn(date)?.signed ?? e.signedAmount;
    final next = _direction == EventDirection.credit ? amount : -amount;
    if (next == current) return 'Change the amount first';
    return null;
  }

  /// Why "From now on" is unavailable (null: available).
  String? get _forwardBlock {
    final e = widget.existing!;
    final d = _draft();
    final keepsFrame =
        _day(d.startDate) == _day(e.startDate) &&
        d.recurrenceMode == RecurrenceMode.every &&
        d.endMode == e.endMode &&
        d.endDate == e.endDate &&
        d.occurrenceCount == e.occurrenceCount &&
        _transferMode == e.isTransfer &&
        d.transfer?.peerStreamId == e.transfer?.peerStreamId;
    if (!keepsFrame) return 'Start, end and transfer changes need Save';
    if (!_dirty) return 'Change something first';
    return null;
  }

  Widget _saveButton() {
    final label = Text(_saving ? 'Saving…' : (_isNew ? 'Create' : 'Save'));
    if (!_offerSaveOptions) {
      return FilledButton.icon(
        key: const ValueKey('editor-save'),
        onPressed: _saving ? null : _save,
        icon: const Icon(Icons.check_rounded, size: 18),
        label: label,
      );
    }
    final date = formatOccurrenceDate(_day(widget.focusDate!));
    final onceBlock = _onceOffBlock;
    final forwardBlock = _forwardBlock;
    Widget item({
      required String key,
      required IconData icon,
      required String title,
      required String hint,
      required VoidCallback? onPressed,
    }) {
      return MenuItemButton(
        key: ValueKey(key),
        leadingIcon: Icon(icon, size: 20),
        onPressed: onPressed,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 240),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(title),
                Text(
                  hint,
                  style: Theme.of(context).textTheme.bodySmall,
                  softWrap: true,
                ),
              ],
            ),
          ),
        ),
      );
    }

    const radius = Radius.circular(20);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        FilledButton.icon(
          key: const ValueKey('editor-save'),
          style: FilledButton.styleFrom(
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.horizontal(left: radius),
            ),
          ),
          onPressed: _saving ? null : _save,
          icon: const Icon(Icons.check_rounded, size: 18),
          label: label,
        ),
        const SizedBox(width: 2),
        AppMenuAnchor(
          alignmentOffset: const Offset(-180, 4),
          menuChildren: [
            item(
              key: 'save-option-series',
              icon: Icons.check_rounded,
              title: 'Save',
              hint: 'The whole series',
              onPressed: () => _saveAs(SaveOption.series),
            ),
            item(
              key: 'save-option-once',
              icon: Icons.event_available_rounded,
              title: 'Save once-off',
              hint: onceBlock ?? 'Only $date (amount)',
              onPressed: onceBlock == null
                  ? () => _saveAs(SaveOption.onceOff)
                  : null,
            ),
            item(
              key: 'save-option-forward',
              icon: Icons.east_rounded,
              title: 'From now on',
              hint:
                  forwardBlock ??
                  (_focusIsFirst
                      ? 'First occurrence: same as Save'
                      : '$date onwards; earlier dates keep the old values'),
              onPressed: forwardBlock == null
                  ? () => _saveAs(SaveOption.fromNowOn)
                  : null,
            ),
          ],
          builder: (context, controller, _) => Tooltip(
            message: 'More save options',
            excludeFromSemantics: true,
            child: Semantics(
              label: 'More save options',
              button: true,
              expanded: controller.isOpen,
              child: FilledButton(
                key: const ValueKey('editor-save-menu'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(40, 40),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.horizontal(right: radius),
                  ),
                ),
                onPressed: _saving
                    ? null
                    : () => controller.isOpen
                          ? controller.close()
                          : controller.open(),
                child: const Icon(Icons.arrow_drop_down_rounded, size: 22),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _saveAs(SaveOption option) => switch (option) {
    SaveOption.series => _save(),
    SaveOption.onceOff => _saveOnceOff(),
    SaveOption.fromNowOn => _saveFromNowOn(),
  };

  Future<void> _saveOnceOff() async {
    if (_saving || _readOnly || !_offerSaveOptions) return;
    if (!_formKey.currentState!.validate()) return;
    if (_onceOffBlock != null) return;
    final existing = widget.existing!;
    final date = _day(widget.focusDate!);
    final amount = _amount.formula.value!;
    final amountExpr = _amount.formula.expr;
    final notifier = ref.read(eventsProvider(widget.streamId).notifier);
    setState(() => _saving = true);
    try {
      // Back to the natural value: that is clearing the override.
      final natural =
          amount == existing.amount &&
          _direction == existing.direction &&
          amountExpr == existing.amountExpr;
      BudgetEvent saved = existing;
      final r = await saveWithConflictCheck(
        context,
        save: (force) async {
          if (natural) {
            await notifier.clearOverrides(existing.id, date: date);
          } else {
            saved = await notifier.setOverride(
              existing.id,
              date,
              direction: _direction,
              amount: amount,
              amountExpr: amountExpr,
              version: force ? null : existing.version,
            );
          }
        },
        reload: () => ref.invalidate(eventsProvider(widget.streamId)),
      );
      if (r == SaveResult.cancelled) return;
      if (r == SaveResult.reloaded) {
        if (mounted) _finish(null);
        return;
      }
      if (!natural) _resolvedNote(saved);
      if (mounted) {
        _finish(
          _outcome(
            natural ? EditorAction.overrideCleared : EditorAction.overridden,
            saved,
            date,
          ),
        );
      }
    } catch (error) {
      _toast(error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _saveFromNowOn() async {
    if (_saving || _readOnly || !_offerSaveOptions) return;
    if (_forwardBlock != null) return;
    // The first occurrence onwards is the whole series.
    if (_focusIsFirst) return _save();
    final draft = _validatedDraft();
    if (draft == null) return;
    final date = _day(widget.focusDate!);
    final notifier = ref.read(eventsProvider(widget.streamId).notifier);
    setState(() => _saving = true);
    try {
      ({BudgetEvent original, BudgetEvent? created})? result;
      final r = await saveWithConflictCheck(
        context,
        save: (force) async =>
            result = await notifier.split(draft, date, force: force),
        reload: () => ref.invalidate(eventsProvider(widget.streamId)),
      );
      if (r == SaveResult.cancelled) return;
      if (r == SaveResult.reloaded) {
        if (mounted) _finish(null);
        return;
      }
      if (mounted) {
        _finish(
          _outcome(
            EditorAction.split,
            result!.created ?? result!.original,
            date,
            result!.original,
          ),
        );
      }
    } catch (error) {
      _toast(error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _clearOverride(DateTime date) async {
    final existing = widget.existing!;
    if (_dirty) {
      final ok = await showConfirmDialog(
        context,
        title: 'Reset this date?',
        message:
            'Your other edits are not saved and will be discarded. '
            '${formatOccurrenceDate(date)} goes back to the series value '
            '${_signed(existing.signedAmount)}.',
        confirmLabel: 'Reset',
      );
      if (!ok || !mounted) return;
    }
    await _runClear(EditorAction.overrideCleared, date: date);
  }

  Future<void> _runClear(EditorAction action, {DateTime? date}) async {
    final existing = widget.existing!;
    setState(() => _saving = true);
    try {
      await ref
          .read(eventsProvider(widget.streamId).notifier)
          .clearOverrides(existing.id, date: date);
      if (mounted) _finish(_outcome(action, existing, date));
    } catch (error) {
      _toast(error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _footer(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 16, 12),
      child: LayoutBuilder(
        builder: (context, c) {
          // Narrow panels: icon-only delete, no shortcut hint.
          // (the save-options arrow needs a little more room).
          final roomy = c.maxWidth >= (_offerSaveOptions ? 490 : 430);
          final narrow = c.maxWidth < 320;
          return Row(
            children: [
              if (!_isNew && !widget.readOnly)
                roomy
                    ? TextButton.icon(
                        key: const ValueKey('editor-delete'),
                        onPressed: _saving ? null : _delete,
                        style: TextButton.styleFrom(
                          foregroundColor: AppTheme.debitColor,
                        ),
                        icon: const Icon(
                          Icons.delete_outline_rounded,
                          size: 18,
                        ),
                        label: const Text('Delete'),
                      )
                    : IconButton(
                        key: const ValueKey('editor-delete'),
                        tooltip: 'Delete series',
                        color: AppTheme.debitColor,
                        onPressed: _saving ? null : _delete,
                        icon: const Icon(Icons.delete_outline_rounded),
                      ),
              // Large text on a narrow panel: the group shrinks to fit
              // rather than pushing Save ▾ off the panel.
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (roomy && !_readOnly) ...[
                          Tooltip(
                            message: 'Ctrl+Enter (⌘+Enter on Mac) saves',
                            child: Text(
                              'Ctrl+Enter',
                              style: theme.textTheme.labelSmall,
                            ),
                          ),
                          const SizedBox(width: 10),
                        ],
                        TextButton(
                          onPressed: _close,
                          // 320px phones: tighter, so Delete + Cancel +
                          // Save ▾ fit.
                          style: narrow
                              ? TextButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                )
                              : null,
                          child: Text(_readOnly ? 'Close' : 'Cancel'),
                        ),
                        if (!_readOnly) ...[
                          SizedBox(width: narrow ? 4 : 8),
                          _saveButton(),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _toggleSkip(DateTime date) async {
    final existing = widget.existing;
    if (existing == null) return;
    final skip = !_skipped.contains(date);
    setState(() => _skipBusy.add(date));
    try {
      await ref
          .read(eventsProvider(widget.streamId).notifier)
          .setSkip(existing.id, date, skipped: skip);
      if (!mounted) return;
      setState(() {
        skip ? _skipped.add(date) : _skipped.remove(date);
      });
    } catch (error) {
      _toast(error);
    } finally {
      if (mounted) setState(() => _skipBusy.remove(date));
    }
  }

  Future<void> _delete() async {
    final existing = widget.existing!;
    final ok = await showConfirmDialog(
      context,
      title: 'Delete this series?',
      message:
          '“${existing.name.isEmpty ? 'Untitled' : existing.name}” and all of '
          'its occurrences will be removed from the timeline.',
      confirmLabel: 'Delete',
    );
    if (!ok || !mounted) return;
    setState(() => _saving = true);
    try {
      await ref
          .read(eventsProvider(widget.streamId).notifier)
          .delete(existing.id);
      if (mounted) _finish(_outcome(EditorAction.deleted, existing));
    } catch (error) {
      _toast(error);
      if (mounted) setState(() => _saving = false);
    }
  }

  /// The server worked a formula out to another value than the preview
  /// (a variable changed meanwhile): say what was saved (spec 011).
  void _resolvedNote(BudgetEvent saved) {
    if (!mounted || !saved.resolvedDifferently) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        key: const ValueKey('editor-resolved-differently'),
        content: Text(
          'Saved as ${formatFieldValue(saved.amount, _amount.spec)}: '
          'a variable changed while you were editing.',
        ),
      ),
    );
  }

  /// Whose variables the amount uses: the event's stream, or for a
  /// transfer its debit side (D10).
  VariableScope _amountScope() {
    if (!ServerFeatures.variables) return VariableScope.empty;
    return scopeFor(
      ref,
      streamId: debitSideStreamId(
        rowStreamId: widget.streamId,
        isTransfer: _transferMode && _transfer != null,
        moneyOut: _direction == EventDirection.debit,
        transferToStreamId: _transfer?.peerStreamId,
      ),
    );
  }

  void _toast(Object error) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(friendlyError(error))));
  }

  /// Validates the form; returns what to save (null: invalid, errors shown).
  BudgetEvent? _validatedDraft() {
    setState(() => _endDateError = null);
    if (!_formKey.currentState!.validate()) return null;
    if (_syncMode) return _validatedSync();
    if (_loanMode) return _validatedLoan();
    // A formula still waiting for its variables: nothing to save yet
    // (its field shows "…"); try again in a moment.
    if (_amount.formula.pending ||
        (_usesInterval && _interval.formula.pending) ||
        (_endsAfterCount && _count.formula.pending)) {
      return null;
    }
    if (_recurrenceMode == RecurrenceMode.every &&
        _endMode == EndMode.untilDate &&
        _endDate == null) {
      setState(() => _endDateError = 'Pick an end date');
      return null;
    }
    if (_endDate != null && _endDate!.isBefore(_startDate)) {
      setState(() => _endDateError = 'Must be on or after the start date');
      return null;
    }
    if (_transferMode && _transfer == null) {
      setState(() => _transferError = 'Pick the other stream');
      return null;
    }
    final category = _category;
    if (category == null) {
      setState(() => _categoryError = 'Create a category first (Manage)');
      return null;
    }

    return _draft(amount: _amount.formula.value!).copyWith(
      // copyWith drops formula texts on purpose (a plain edit clears one).
      amountExpr: _amount.formula.expr,
      intervalExpr: _intervalExpr,
      occurrenceCountExpr: _countExpr,
      id: widget.existing?.id ?? const Uuid().v4(),
      streamId: widget.streamId,
      name: category.name,
      categoryId: category.id,
      color: category.color,
      direction: _direction,
      startDate: _startDate,
      enabled: _enabled,
      version: widget.existing?.version,
    );
  }

  /// A sync's save body, or null with the problem shown (spec 015 S7).
  BudgetEvent? _validatedSync() {
    if (_balance.formula.pending) return null;
    if (_balance.formula.value == null) return null;
    final seed = ref
        .read(streamProvider(widget.streamId))
        .valueOrNull
        ?.seedDate;
    if (seed != null && _startDate.isBefore(_day(seed))) {
      setState(
        () => _endDateError =
            "A sync must be on or after the stream's start date "
            '(${formatOccurrenceDate(_day(seed))})',
      );
      return null;
    }
    return _syncDraft().copyWith(
      id: widget.existing?.id ?? const Uuid().v4(),
      amountExpr: _balance.formula.expr,
    );
  }

  /// The loan's save body (no save options: spec 003 §5), or null with
  /// its errors shown on their fields.
  BudgetEvent? _validatedLoan() {
    final loan = _loanDraft!;
    if (loan.principalValue == null) {
      setState(() => _loanErrors = {'principal': 'Enter the amount borrowed'});
      return null;
    }
    try {
      loan.terms();
    } on FormatException catch (e) {
      setState(() => _loanErrors = _loanErrorMap(e.message));
      return null;
    }
    // Spec 013: a formula that doesn't resolve (or is still loading)
    // blocks Save; its field already shows why.
    if (loan.formulaProblem != null) return null;
    final category = _category;
    if (category == null) {
      setState(() => _categoryError = 'Create a category first (Manage)');
      return null;
    }
    return _draft().copyWith(
      id: widget.existing?.id ?? const Uuid().v4(),
      name: category.name,
      categoryId: category.id,
      color: category.color,
      version: widget.existing?.version,
      amountExpr: loan.principalExpr,
    );
  }

  Future<void> _save() async {
    if (_saving || _readOnly) return;
    final draft = _validatedDraft();
    if (draft == null) return;

    setState(() => _saving = true);
    try {
      final notifier = ref.read(eventsProvider(widget.streamId).notifier);
      final BudgetEvent saved;
      BudgetEvent? fromServer;
      if (widget.existing == null) {
        saved = fromServer = await notifier.create(draft);
      } else {
        final r = await saveWithConflictCheck(
          context,
          save: (force) async =>
              fromServer = await notifier.updateEvent(draft, force: force),
          reload: () => ref.invalidate(eventsProvider(widget.streamId)),
        );
        if (r == SaveResult.cancelled) return;
        if (r == SaveResult.reloaded) {
          if (mounted) _finish(null);
          return;
        }
        saved = draft;
      }
      if (saved.categoryId != null && !saved.isSync) {
        rememberLastCategory(ref, widget.streamId, saved.categoryId);
      }
      ref.invalidate(categoryUsageProvider(widget.streamId));
      if (fromServer != null) _resolvedNote(fromServer!);
      if (mounted) {
        _finish(
          _outcome(
            widget.existing == null ? EditorAction.created : EditorAction.saved,
            saved,
          ),
        );
      }
    } catch (error) {
      if (_loanMode &&
          error is ApiException &&
          error.statusCode == 400 &&
          mounted) {
        // A server 400 on a loan names its field: show it there.
        setState(() => _loanErrors = _loanErrorMap(error.message));
      }
      _toast(error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
}

enum _Kind { credit, debit, transfer, loan, sync }

/// Which editor text field last held focus (see [_lastTextFocus]).
enum _EditorTextFocus { amount, other }

class _ViewOnlyNote extends StatelessWidget {
  const _ViewOnlyNote();

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey('editor-view-only'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AppTheme.overlay,
        borderRadius: BorderRadius.circular(10),
      ),
      child: const Row(
        children: [
          Icon(Icons.visibility_outlined, size: 18, color: AppTheme.textMuted),
          SizedBox(width: 10),
          Expanded(
            child: Text('View only: you have viewer access to this stream.'),
          ),
        ],
      ),
    );
  }
}
