// FormulaField (spec 011): the numeric input every amount, rate and count
// will use. Plain numbers behave exactly as today; formulas (grammar v1)
// are styled, previewed and validated live, with variable-name autocomplete.
import 'dart:async';
import 'dart:math' as math;

import 'package:budget_formula/budget_formula.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

import '../../boot/page_stub.dart'
    if (dart.library.js_interop) '../../boot/page_web.dart';
import '../../data/models.dart';
import '../../theme/app_theme.dart';
import 'formula_cheat_sheet.dart';
import 'formula_controller.dart';
import 'formula_keys_row.dart';
import 'formula_style.dart';
import 'formula_suggestions.dart';
import 'variable_scope.dart';
import 'variable_icon.dart';

export 'formula_controller.dart' show FormulaEditingController, FormulaValue;
export 'variable_scope.dart';

/// The − / + tooltip while a stepped box holds a formula (spec 013).
const formulaStepperTip = 'Clear the formula to use − / +';

class FormulaField extends StatefulWidget {
  const FormulaField({
    super.key,
    required this.spec,
    this.legacyFormatters = const [],
    this.legacyKeyboardType = const TextInputType.numberWithOptions(
      decimal: true,
    ),
    required this.scope,
    this.controller,
    this.focusNode,
    this.label,
    this.prefixText,
    this.suffixText,
    this.hintText,
    this.helperText,
    this.autofocus = false,
    this.enabled = true,
    this.readOnly = false,
    this.allowEmpty = false,
    this.extraValidator,
    this.onChanged,
    this.onSubmitted,
    this.textInputAction = TextInputAction.done,
    this.dense = false,
    this.textAlign = TextAlign.start,
    this.autovalidateMode = AutovalidateMode.onUserInteraction,
    this.formulasEnabled,
    this.touchMode,
    this.errorText,
    this.plainErrors = true,
    this.helperMaxLines,
    this.errorMaxLines,
    this.previewInTooltip = false,
    this.contentPadding,
    this.hintStyle,
    this.enabledBorder,
    this.growWidth,
    this.prefixIcon,
    this.floatingLabelBehavior,
    this.helperStyle,
    this.trailing,
  });

  /// Range, scale, unit, today's parser and messages.
  final FieldSpec spec;

  /// Today's input formatters; applied only while formulas are off.
  final List<TextInputFormatter> legacyFormatters;

  /// OS keyboard for this field (decimal, integer, …). Kept even when
  /// formulas are on: the iOS decimal pad has no minus or operators,
  /// those come from the inline keys row, and variable names from the
  /// picker. Switching to a text keyboard here is what made Amount
  /// open the alphanumeric keyboard on iPhone.
  final TextInputType legacyKeyboardType;
  final VariableScope scope;
  final FormulaEditingController? controller;
  final FocusNode? focusNode;
  final String? label, prefixText, suffixText, hintText, helperText;
  final bool autofocus, enabled, readOnly;

  /// Empty means the spec's empty value (e.g. a threshold of 0).
  final bool allowEmpty;

  /// Field-specific checks after resolution.
  final String? Function(FormulaValue value)? extraValidator;
  final ValueChanged<FormulaValue>? onChanged;

  /// Enter / keyboard Done, only when no suggestion list is open.
  final ValueChanged<FormulaValue>? onSubmitted;
  final TextInputAction textInputAction;
  final bool dense;
  final TextAlign textAlign;
  final AutovalidateMode autovalidateMode;

  /// Null: `features.variables`.
  final bool? formulasEnabled;

  /// Null: iOS / Android. Forces the touch layout (operator row, picker
  /// dialog, 48 px rows) for tests and the demo.
  final bool? touchMode;

  /// An error the screen manages itself (e.g. shown only after Save, as
  /// the stream dialog does); wins over the field's own validation.
  /// Spec 013 rule 6 for narrow boxes (rate rows, side-by-side terms,
  /// the interval box): the value in a ✦ suffix tooltip instead of the
  /// line below, no picker button in the box, help only while focused.
  final bool previewInTooltip;

  /// As the [InputDecoration] settings of the stock field this replaces.
  final EdgeInsetsGeometry? contentPadding;
  final TextStyle? hintStyle;
  final InputBorder? enabledBorder;

  /// A fixed-width box (min, max) that widens to fit a formula: today's
  /// width (min) for a plain number, else as wide as the text needs up to
  /// max (spec 013, the interval box). Also wide while the touch keys row
  /// shows, so its keys don't wrap one a line.
  final (double, double)? growWidth;

  /// Passed to the decoration as is (the planner's ✦ / ? icons).
  final Widget? prefixIcon;
  final FloatingLabelBehavior? floatingLabelBehavior;
  final TextStyle? helperStyle;

  /// After the formula suffix (picker, help): e.g. a clear button.
  final Widget? trailing;

  /// As [InputDecoration.errorMaxLines] (the stock field's setting).
  final int? errorMaxLines;

  final String? errorText;

  /// False: a plain number's errors are not shown (the screen only
  /// disables its button, as the loan setup dialog does); a formula's
  /// still are.
  final bool plainErrors;

  /// As [InputDecoration.helperMaxLines] for [helperText].
  final int? helperMaxLines;

  @override
  State<FormulaField> createState() => _FormulaFieldState();
}

class _FormulaFieldState extends State<FormulaField> {
  FormulaEditingController? _ownController;
  FocusNode? _ownFocus;
  final _link = LayerLink();

  /// The suggestion list. An [OverlayEntry], not an [OverlayPortal]: on
  /// web with the accessibility tree on, showing an OverlayPortal child
  /// regroups the route's semantics nodes (traversal parent/child), which
  /// moves the focused input's DOM subtree and blurs it on the first suggestion.
  OverlayEntry? _entry;
  bool _entryDirty = false;
  final _targetKey = GlobalKey();
  final _formKey = GlobalKey<FormFieldState<FormulaValue>>();
  final _scroll = ScrollController();

  /// The controller's scope for an open touch picker (kept current).
  final _liveScope = ValueNotifier<VariableScope>(VariableScope.empty);

  CompletionContext? _ctx;
  List<VariableValue> _items = const [];
  int _hi = 0;
  bool _picker = false;
  CompletionContext? _pickerCtx;

  /// (text, caret) where the list was closed by Esc or an insertion: it
  /// stays closed until either changes.
  (String, int)? _quiet;

  /// Set for 400 ms after a key inserted a suggestion: the web engine
  /// also sends the keyboard action for that Enter.
  Timer? _swallowSubmit;

  /// Set for 400 ms after Esc closed the list (key repeat must not close
  /// the dialog too).
  Timer? _escGuard;
  bool _helpOpen = false;
  late String _lastText;
  int? _announced;

  FormulaEditingController get _c => widget.controller ?? _ownController!;
  FocusNode get _focus => widget.focusNode ?? _ownFocus!;
  bool get _formulas => widget.formulasEnabled ?? ServerFeatures.variables;
  bool get _touch =>
      widget.touchMode ??
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android ||
          coarsePointer);
  bool get _open => _entry != null;

  void _showList() {
    if (_entry != null) return;
    final overlay = Overlay.of(context);
    final themes = InheritedTheme.capture(from: context, to: overlay.context);
    final entry = OverlayEntry(builder: (ctx) => themes.wrap(_overlay(ctx)));
    _entry = entry;
    overlay.insert(entry);
  }

  void _hideList() {
    final entry = _entry;
    _entry = null;
    entry?.remove();
    entry?.dispose();
  }

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _entry?.markNeedsBuild();
  }

  String get _keyBase {
    final k = widget.key;
    return k is ValueKey<String> ? k.value : 'formula';
  }

  FieldSpec get _spec => widget.allowEmpty && !widget.spec.allowEmpty
      ? FieldSpec(
          id: widget.spec.id,
          unit: widget.spec.unit,
          scale: widget.spec.scale,
          legacyParse: widget.spec.legacyParse,
          min: widget.spec.min,
          minExclusive: widget.spec.minExclusive,
          max: widget.spec.max,
          signed: widget.spec.signed,
          formulaMax: widget.spec.formulaMax,
          checkPlainRange: widget.spec.checkPlainRange,
          allowEmpty: true,
          emptyValue: widget.spec.emptyValue ?? Decimal.zero,
          messages: widget.spec.messages,
        )
      : widget.spec;
  FieldSpec? _specCache;
  FieldSpec? _specFor;

  FieldSpec get _effectiveSpec {
    if (_specCache == null || !identical(_specFor, widget.spec)) {
      _specFor = widget.spec;
      _specCache = _spec;
    }
    return _specCache!;
  }

  @override
  void initState() {
    super.initState();
    if (widget.controller == null) _ownController = FormulaEditingController();
    if (widget.focusNode == null) _ownFocus = FocusNode(debugLabel: 'formula');
    _configure();
    _c.addListener(_onValue);
    _focus.addListener(_onFocus);
    _lastText = _c.text;
    // Flagged before this field was built (a form's initState): show it
    // on the first frame, as a later flag does.
    if (_c.formula.flagged) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (mounted) _formKey.currentState?.validate();
      });
    }
  }

  /// The widget's settings win when they change (a new scope from the
  /// provider, i.e. a live hint); a scope set on the controller directly
  /// stays until then.
  void _configure({bool scope = true}) => _c.configure(
    spec: _effectiveSpec,
    scope: scope ? widget.scope : null,
    formulasEnabled: _formulas,
    notify: false,
  );

  @override
  void didUpdateWidget(FormulaField old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      (old.controller ?? _ownController)?.removeListener(_onValue);
      if (widget.controller == null) {
        _ownController ??= FormulaEditingController(text: old.controller?.text);
      } else {
        _ownController?.dispose();
        _ownController = null;
      }
      _c.addListener(_onValue);
      _lastText = _c.text;
    }
    if (old.focusNode != widget.focusNode) {
      (old.focusNode ?? _ownFocus)?.removeListener(_onFocus);
      if (widget.focusNode == null) {
        _ownFocus ??= FocusNode(debugLabel: 'formula');
      } else {
        _ownFocus?.dispose();
        _ownFocus = null;
      }
      _focus.addListener(_onFocus);
    }
    _configure(
      scope:
          old.controller != widget.controller ||
          !identical(old.scope, widget.scope),
    );
    if (_open) {
      // New variables (live hint): refresh the list after this frame.
      SchedulerBinding.instance.addPostFrameCallback((_) => _sync());
    }
    if (!identical(_liveScope.value, _c.scope)) {
      // Another route (the touch picker) listens: not during this build.
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (mounted) _liveScope.value = _c.scope;
      });
    }
  }

  @override
  void dispose() {
    _c.removeListener(_onValue);
    _focus.removeListener(_onFocus);
    _ownController?.dispose();
    _ownFocus?.dispose();
    _scroll.dispose();
    _liveScope.dispose();
    _swallowSubmit?.cancel();
    _escGuard?.cancel();
    _hideList();
    super.dispose();
  }

  // --- state sync -------------------------------------------------------

  void _onFocus() {
    if (!mounted) return;
    if (!_focus.hasFocus) {
      _close();
    } else {
      _sync();
    }
    _rebuild();
  }

  void _onValue() {
    final t = _c.text;
    if (t != _lastText) {
      _lastText = t;
      _picker = false;
    }
    _sync();
    // Scope (live hint) or server flag changes keep the text: redraw the
    // line under the field too; a flag shows at once.
    _rebuild();
    if (_c.formula.flagged) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (mounted) _formKey.currentState?.validate();
      });
    }
  }

  void _rebuild() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) => _rebuild());
      return;
    }
    setState(() {});
  }

  void _sync() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) => _sync());
      return;
    }
    final can =
        _formulas && _focus.hasFocus && widget.enabled && !widget.readOnly;
    final t = _c.text;
    final sel = _c.selection;
    final caret = sel.isValid ? sel.baseOffset : t.length;
    if (_quiet != null && _quiet != (t, caret)) _quiet = null;
    CompletionContext? ctx;
    if (can && _picker) {
      ctx = _pickerCtx;
    } else if (can && sel.isValid && sel.isCollapsed && _quiet == null) {
      ctx = completionAt(t, caret);
    }
    if (ctx == null) {
      _close();
      return;
    }
    final items = rankCompletions(ctx.prefix, _c.scope.variables);
    // Typing a word nothing matches: only worth a popup when it can offer
    // 'Create "x"…' (owner); otherwise the line under the field says
    // "Unknown variable".
    if (items.isEmpty &&
        !_picker &&
        (_c.scope.variables.isEmpty || !_c.scope.offersManage)) {
      _close();
      return;
    }
    final moved =
        _ctx?.prefix != ctx.prefix || _ctx?.replaceStart != ctx.replaceStart;
    setState(() {
      _ctx = ctx;
      _items = items;
      if (moved || _hi >= items.length) _hi = 0;
    });
    if (_entry == null) _showList();
    if (moved && _scroll.hasClients) _scroll.jumpTo(0);
    if (_announced != items.length) {
      _announced = items.length;
      final n = items.length;
      SemanticsService.sendAnnouncement(
        View.of(context),
        n == 0
            ? 'No variable suggestions'
            : '$n variable ${n == 1 ? 'suggestion' : 'suggestions'}',
        TextDirection.ltr,
      );
    }
  }

  void _close({bool quiet = false}) {
    if (quiet) {
      final sel = _c.selection;
      _quiet = (_c.text, sel.isValid ? sel.baseOffset : _c.text.length);
    }
    _picker = false;
    _announced = null;
    if (_entry != null) {
      _hideList();
      if (mounted) setState(() => _ctx = null);
    } else {
      _ctx = null;
    }
  }

  void _changed() {
    final f = _c.formula;
    _formKey.currentState?.didChange(f);
    widget.onChanged?.call(f);
  }

  // --- editing ------------------------------------------------------------

  void _insert(VariableValue v) => _insertName(v.name);

  void _insertName(String name) {
    final ctx = _ctx;
    if (ctx == null) return;
    final t = _c.text;
    final start = ctx.replaceStart.clamp(0, t.length);
    final end = ctx.replaceEnd.clamp(start, t.length);
    // Bare name, replacing the partial word; a space only where it would
    // otherwise glue to a neighbouring number or word.
    final rep = insertionFor(t, start, end, name);
    final next = t.replaceRange(start, end, rep);
    final caret = start + rep.length;
    _picker = false;
    _quiet = (next, caret);
    _c.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: caret),
    );
    _close(quiet: true);
    _changed();
    if (!_focus.hasFocus) _focus.requestFocus();
  }

  void _type(String s) {
    final t = _c.text;
    final sel = _c.selection.isValid
        ? _c.selection
        : TextSelection.collapsed(offset: t.length);
    final next = t.replaceRange(sel.start, sel.end, s);
    _c.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: sel.start + s.length),
    );
    _changed();
    if (!_focus.hasFocus) _focus.requestFocus();
  }

  /// Opens the manager (owner, 012); a variable created there replaces the
  /// word being typed ([createName] prefills its add row).
  Future<void> _openManager({String? createName, CompletionContext? at}) async {
    final open = _c.scope.manage;
    if (open == null) return;
    final ctx = at ?? _ctx;
    _close(quiet: true);
    final name = await open(context, createName: createName);
    if (!mounted || name == null || ctx == null) return;
    _ctx = ctx;
    _insertName(name);
  }

  Future<void> _openPicker() async {
    final t = _c.text;
    final sel = _c.selection.isValid
        ? _c.selection
        : TextSelection.collapsed(offset: t.length);
    final token = sel.isCollapsed ? completionAt(t, sel.baseOffset) : null;
    final ctx = token ?? CompletionContext(sel.start, sel.end, '');
    if (_touch) {
      _liveScope.value = _c.scope;
      final v = await showVariablePicker(
        context,
        scope: _c.scope,
        live: _liveScope,
        onManage: _c.scope.offersManage
            ? (name) => _openManager(createName: name, at: ctx)
            : null,
      );
      if (!mounted || v == null) return;
      _ctx = ctx;
      _insert(v);
      return;
    }
    _pickerCtx = ctx;
    _picker = true;
    _quiet = null;
    if (!_focus.hasFocus) {
      _focus.requestFocus();
      _c.selection = sel;
    }
    _sync();
  }

  void _move(int d) {
    final n = _items.length;
    if (n == 0) return;
    setState(() => _hi = (_hi + d) % n < 0 ? n - 1 : (_hi + d) % n);
    if (_scroll.hasClients) {
      final rowH = _touch ? suggestionRowTouch : suggestionRowDesktop;
      final top = 4 + _hi * rowH;
      final view = _scroll.position.viewportDimension;
      if (top < _scroll.offset) {
        _scroll.jumpTo(top - 4);
      } else if (top + rowH > _scroll.offset + view) {
        _scroll.jumpTo(top + rowH + 4 - view);
      }
    }
  }

  void _accept() {
    if (_items.isEmpty) {
      _close(quiet: true);
      return;
    }
    _armSwallow();
    _insert(_items[_hi.clamp(0, _items.length - 1)]);
  }

  void _armSwallow() {
    _swallowSubmit?.cancel();
    _swallowSubmit = Timer(const Duration(milliseconds: 400), () {
      _swallowSubmit = null;
    });
  }

  /// Consumes the pending swallow, if any.
  bool _swallowed() {
    final t = _swallowSubmit;
    if (t == null) return false;
    t.cancel();
    _swallowSubmit = null;
    return true;
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final k = e.logicalKey;
    if (!_open) {
      // Ctrl/Alt+Space: the full list (desktop "show all").
      if (k == LogicalKeyboardKey.space &&
          e is KeyDownEvent &&
          (HardwareKeyboard.instance.isControlPressed ||
              HardwareKeyboard.instance.isAltPressed) &&
          _formulas &&
          widget.enabled &&
          !widget.readOnly) {
        _openPicker();
        return KeyEventResult.handled;
      }
      // Key repeat right after Esc closed the list: don't close the dialog.
      if (k == LogicalKeyboardKey.escape && _escGuard != null) {
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (HardwareKeyboard.instance.isShiftPressed ||
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isAltPressed) {
      return KeyEventResult.ignored;
    }
    if (k == LogicalKeyboardKey.arrowDown) {
      _move(1);
    } else if (k == LogicalKeyboardKey.arrowUp) {
      _move(-1);
    } else if (e is KeyRepeatEvent) {
      return KeyEventResult.ignored;
    } else if (k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.numpadEnter ||
        k == LogicalKeyboardKey.tab) {
      _accept();
    } else if (k == LogicalKeyboardKey.escape) {
      _escGuard?.cancel();
      _escGuard = Timer(const Duration(milliseconds: 400), () {
        _escGuard = null;
      });
      _close(quiet: true);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  /// Formulas on: Enter / Done while the list is open inserts instead.
  void _onEditingComplete() {
    if (_open) {
      _accept();
      _armSwallow();
      return;
    }
    if (_swallowSubmit != null) return;
    _c.clearComposing();
    switch (widget.textInputAction) {
      case TextInputAction.next:
        _focus.nextFocus();
      case TextInputAction.previous:
        _focus.previousFocus();
      default:
        _focus.unfocus();
    }
  }

  void _onSubmitted(String _) {
    if (_formulas && _swallowed()) return;
    widget.onSubmitted?.call(_c.formula);
  }

  String? _validate(FormulaValue? _) {
    final f = _c.formula;
    if (f.message != null) {
      return widget.plainErrors || f.isFormula ? f.message : null;
    }
    if (f.pending) return null;
    return widget.extraValidator?.call(f);
  }

  // --- build --------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    _configure(scope: false);
    return FormField<FormulaValue>(
      key: _formKey,
      initialValue: _c.formula,
      enabled: widget.enabled,
      autovalidateMode: widget.autovalidateMode,
      validator: _validate,
      builder: _buildField,
    );
  }

  Widget _buildField(FormFieldState<FormulaValue> field) {
    final context = field.context;
    final theme = Theme.of(context);
    final on = _formulas;
    final f = _c.formula;
    final editable = widget.enabled && !widget.readOnly;
    final focused = _focus.hasFocus;
    final scope = _c.scope;
    final showPicker =
        on && editable && (scope.variables.isNotEmpty || scope.canManage);
    // Dense / side-by-side boxes (spec 013 rule 6): no picker button in
    // the box (the keys row's picker on touch, autocomplete on desktop), the help
    // only while focused, the value in the ✦ tooltip.
    final compact = widget.previewInTooltip;
    final showHelp =
        on &&
        editable &&
        (focused || _helpOpen || (!compact && !_touch && _c.showsFormula));
    // While a name is being completed ("r" with the list open) the
    // "no variable" error would flash under the list: it shows once the
    // list closes. The value stays invalid either way.
    final errorText = _open && f.message != null
        ? null
        : widget.errorText ?? field.errorText;
    final preview = on && _c.showsFormula && errorText == null
        ? (f.pending
              ? '…'
              : (f.value == null ? null : formatFieldValue(f.value!, _c.spec)))
        : null;

    Widget? helper;
    // Dense rows (rate periods, the interval box, term side by side): the
    // preview sits in a tooltip on a ✦ suffix icon so the row keeps its
    // height; the line below shows only errors (spec 013 rule 6).
    Widget? densePreview;
    if (preview != null && compact) {
      final primary = theme.colorScheme.primary;
      final tip = ['= $preview', for (final h in f.hints) h.message].join('\n');
      densePreview = Tooltip(
        key: ValueKey('$_keyBase-preview'),
        message: tip,
        triggerMode: TooltipTriggerMode.tap,
        child: Semantics(
          label: 'Formula value $tip',
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Icon(Icons.auto_awesome, size: 16, color: primary),
          ),
        ),
      );
    } else if (preview != null) {
      final primary = theme.colorScheme.primary;
      helper = Text.rich(
        TextSpan(
          children: [
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: Icon(Icons.auto_awesome, size: 14, color: primary),
            ),
            TextSpan(
              text: ' = $preview',
              style: TextStyle(
                color: primary,
                fontStyle: FontStyle.italic,
                fontWeight: FontWeight.w700,
              ),
            ),
            for (final h in f.hints)
              TextSpan(
                text: '  ${h.message}',
                style: const TextStyle(color: AppTheme.textFaint),
              ),
          ],
        ),
        key: ValueKey('$_keyBase-preview'),
        style: theme.textTheme.bodySmall,
      );
    }

    final suffix = <Widget>[
      ?densePreview,
      if (showPicker && !compact)
        IconButton(
          key: ValueKey('$_keyBase-var-picker'),
          tooltip: 'Insert a variable',
          constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
          iconSize: 20,
          color: AppTheme.accent,
          icon: const VariableGlyph(),
          onPressed: _openPicker,
        ),
      if (showHelp)
        FormulaHelpButton(
          buttonKey: ValueKey('$_keyBase-help'),
          compact: compact,
          onManage: _c.scope.offersManage && editable
              ? () => _openManager()
              : null,
          onOpenChanged: (open) {
            // The help popover paints over the field: close the list.
            if (open) _close();
            setState(() => _helpOpen = open);
          },
        ),
      ?widget.trailing,
    ];

    // Touch: the operator row sits right under the field box and the line
    // under the field moves below it, so the keys don't jump as the
    // preview or error comes and goes (the border still turns red).
    final showKeys = on && editable && focused && _touch;
    final lineBelowKeys = showKeys && (helper != null || errorText != null);

    var decoration = InputDecoration(
      labelText: widget.label,
      prefixText: widget.prefixText,
      suffixText: widget.suffixText,
      hintText: widget.hintText,
      hintStyle: widget.hintStyle,
      prefixIcon: widget.prefixIcon,
      floatingLabelBehavior: widget.floatingLabelBehavior,
      helperStyle: widget.helperStyle,
      contentPadding: widget.contentPadding,
      enabledBorder: widget.enabledBorder,
      helperText: helper == null ? widget.helperText : null,
      helper: lineBelowKeys ? null : helper,
      helperMaxLines: helper == null ? widget.helperMaxLines : 3,
      errorMaxLines: widget.errorMaxLines,
      isDense: widget.dense ? true : null,
      suffixIcon: suffix.isEmpty
          ? null
          : Row(mainAxisSize: MainAxisSize.min, children: suffix),
      // Narrow boxes: the ✦ / help take only their own width.
      suffixIconConstraints: compact && suffix.isNotEmpty
          ? const BoxConstraints(minHeight: 40)
          : null,
    ).applyDefaults(InputDecorationTheme.of(context));
    Widget? lineUnderKeys;
    if (errorText != null) {
      decoration = lineBelowKeys
          ? decoration.copyWith(error: const SizedBox.shrink())
          : decoration.copyWith(errorText: errorText);
    }
    if (lineBelowKeys) {
      final pad =
          decoration.contentPadding?.resolve(Directionality.of(context)) ??
          const EdgeInsets.symmetric(horizontal: 12);
      lineUnderKeys = Padding(
        padding: EdgeInsets.fromLTRB(pad.left, 6, pad.right, 0),
        child: errorText != null
            ? Semantics(
                liveRegion: true,
                child: Text(
                  errorText,
                  key: ValueKey('$_keyBase-error'),
                  maxLines: decoration.errorMaxLines ?? 3,
                  overflow: TextOverflow.ellipsis,
                  style:
                      decoration.errorStyle ??
                      theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                ),
              )
            : helper,
      );
    }

    final label = widget.label;
    final semantics = preview != null && f.isFormula
        ? '${label == null ? '' : '$label, '}formula ${f.text}, equals $preview'
        : null;

    final textField = Listener(
      behavior: HitTestBehavior.deferToChild,
      onPointerDown: (_) => onSoftKeyboardFieldPointer(),
      child: TextField(
        controller: _c,
        focusNode: _focus,
        decoration: decoration,
        keyboardType: widget.legacyKeyboardType,
        textInputAction: widget.textInputAction,
        textAlign: widget.textAlign,
        autofocus: widget.autofocus,
        readOnly: widget.readOnly,
        enabled: widget.enabled,
        autocorrect: !on,
        enableSuggestions: !on,
        smartDashesType: on
            ? SmartDashesType.disabled
            : SmartDashesType.enabled,
        smartQuotesType: on
            ? SmartQuotesType.disabled
            : SmartQuotesType.enabled,
        enableIMEPersonalizedLearning: !on,
        inputFormatters: on || widget.legacyFormatters.isEmpty
            ? null
            : widget.legacyFormatters,
        onChanged: (_) => _changed(),
        onEditingComplete: on ? _onEditingComplete : null,
        onSubmitted: _onSubmitted,
      ),
    );

    _markEntry();
    final column = Column(
      key: _targetKey,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _onKey,
          child: Semantics(label: semantics, child: textField),
        ),
        if (showKeys)
          FormulaKeysRow(
            keyPrefix: _keyBase,
            onKey: _type,
            onPicker: showPicker ? _openPicker : null,
          ),
        ?lineUnderKeys,
      ],
    );
    Widget box = column;
    if (widget.growWidth case (final min, final max)) {
      final wide = on && (_c.showsFormula || showKeys || suffix.isNotEmpty);
      var width = min;
      if (wide) {
        // As wide as the text and its suffix (✦, help) need; all of max
        // while the keys row shows (fewer wrapped lines).
        final painter = TextPainter(
          text: TextSpan(text: _c.text, style: theme.textTheme.bodyLarge),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1,
        )..layout();
        final suffixWidth =
            (densePreview != null ? 24.0 : 0) + (showHelp ? 48.0 : 0);
        width = showKeys
            ? max
            : (painter.width + suffixWidth + 16).clamp(min, max);
        painter.dispose();
      }
      box = SizedBox(
        key: wide ? ValueKey('$_keyBase-wide') : null,
        width: width,
        child: column,
      );
    }
    // A fixed traversal order for the field and its help popover (an
    // OverlayPortal, so a separate semantics node): without it the two swap
    // as the touch error line comes and goes, and the web engine moves the
    // focused input's DOM node, which blurs it.
    return CompositedTransformTarget(
      link: _link,
      child: Semantics(
        container: true,
        sortKey: const OrdinalSortKey(0, name: formulaSortName),
        child: box,
      ),
    );
  }

  /// The list follows this field's state: rebuild it after a parent-driven
  /// rebuild too (scope, spec), as the portal did.
  void _markEntry() {
    if (_entry == null || _entryDirty) return;
    _entryDirty = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _entryDirty = false;
      _entry?.markNeedsBuild();
    });
  }

  Widget _overlay(BuildContext context) {
    final box = _targetKey.currentContext?.findRenderObject() as RenderBox?;
    final ctx = _ctx;
    if (box == null || !box.hasSize || !box.attached || ctx == null) {
      return const SizedBox.shrink();
    }
    final mq = MediaQuery.of(context);
    final screen = mq.size;
    final origin = box.localToGlobal(Offset.zero);
    final size = box.size;
    final rowH = _touch ? suggestionRowTouch : suggestionRowDesktop;
    final manage = _c.scope.offersManage;
    final action =
        _items.isEmpty &&
        emptyActionFor(
              _c.scope,
              ctx.prefix,
              onManage: manage ? () {} : null,
              onCreate: manage ? (_) {} : null,
            ) !=
            null;
    final rows = action
        ? 2
        : math.max(1, math.min(_items.length, suggestionMaxRows));
    final want = rows * rowH + 8;
    const gap = 4.0;
    final below =
        screen.height -
        mq.viewInsets.bottom -
        (origin.dy + size.height) -
        gap -
        8;
    final above = origin.dy - mq.padding.top - gap - 8;
    final flip = below < 260 && above > below;
    final avail = flip ? above : below;
    final height = math.min(want, math.max(rowH + 8, avail));
    final width = math.min(size.width.clamp(240.0, 420.0), screen.width - 16);
    var dx = 0.0;
    final overflow = origin.dx + width - (screen.width - 8);
    if (overflow > 0) dx = -overflow;
    if (origin.dx + dx < 8) dx = 8 - origin.dx;
    return CompositedTransformFollower(
      link: _link,
      showWhenUnlinked: false,
      targetAnchor: flip ? Alignment.topLeft : Alignment.bottomLeft,
      followerAnchor: flip ? Alignment.bottomLeft : Alignment.topLeft,
      offset: Offset(dx, flip ? -gap : gap),
      child: Align(
        alignment: flip ? Alignment.bottomLeft : Alignment.topLeft,
        child: TextFieldTapRegion(
          child: SizedBox(
            key: ValueKey(
              flip ? 'formula-suggestions-above' : 'formula-suggestions-below',
            ),
            width: width,
            child: FormulaSuggestionList(
              items: _items,
              prefix: ctx.prefix,
              highlighted: _hi,
              scope: _c.scope,
              rowHeight: rowH,
              maxHeight: height,
              scrollController: _scroll,
              onPick: _insert,
              onManage: manage ? () => _openManager() : null,
              onCreate: manage ? (n) => _openManager(createName: n) : null,
              onHover: (i) {
                if (i != _hi) setState(() => _hi = i);
              },
            ),
          ),
        ),
      ),
    );
  }
}
