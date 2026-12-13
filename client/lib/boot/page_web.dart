import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// Browser hooks for the version check.
void reloadPage() => web.window.location.reload();

bool get pageVisible => web.document.visibilityState == 'visible';

void onPageVisible(void Function() f) {
  web.document.addEventListener(
    'visibilitychange',
    ((web.Event _) {
      if (pageVisible) f();
    }).toJS,
  );
}

/// [f] runs whenever the page is hidden or unloaded (tab switch, app
/// switch, close, navigation away). Returns a handle for [offPageHidden].
Object onPageHidden(void Function() f) {
  final vis = ((web.Event _) {
    if (!pageVisible) f();
  }).toJS;
  final hide = ((web.Event _) => f()).toJS;
  web.document.addEventListener('visibilitychange', vis);
  web.window.addEventListener('pagehide', hide);
  return (vis, hide);
}

void offPageHidden(Object handle) {
  final (vis, hide) = handle as (JSFunction, JSFunction);
  web.document.removeEventListener('visibilitychange', vis);
  web.window.removeEventListener('pagehide', hide);
}

/// A request that outlives the page (fetch keepalive), for last-moment
/// saves on hide/unload. Fire and forget. Returns false where unsupported.
bool keepaliveRequest(
  String method,
  String url,
  Map<String, String> headers,
  String body,
) {
  final h = web.Headers();
  headers.forEach((k, v) => h.set(k, v));
  web.window
      .fetch(
        url.toJS,
        web.RequestInit(
          method: method,
          headers: h,
          body: body.toJS,
          keepalive: true,
          credentials: 'include',
        ),
      )
      .toDart
      .then((_) {}, onError: (Object _) {});
  return true;
}

String? sessionGet(String key) => web.window.sessionStorage.getItem(key);
void sessionSet(String key, String value) =>
    web.window.sessionStorage.setItem(key, value);

/// Survives reloads and new tabs (per browser profile).
String? localGet(String key) => web.window.localStorage.getItem(key);
void localSet(String key, String value) =>
    web.window.localStorage.setItem(key, value);
void localRemove(String key) => web.window.localStorage.removeItem(key);

/// Every key in local storage.
List<String> localKeys() {
  final s = web.window.localStorage;
  return [for (var i = 0; i < s.length; i++) ?s.key(i)];
}

/// The OS "reduce motion" setting (prefers-reduced-motion).
bool get prefersReducedMotion =>
    web.window.matchMedia('(prefers-reduced-motion: reduce)').matches;

/// iOS Safari / CriOS only raises the soft keyboard for a `focus()` that
/// happens synchronously inside `touchend` or `click`, on an `<input>`
/// that was already in the DOM and laid out before the gesture started.
/// Flutter's canvas is the event target, so a capture-phase listener
/// hit-tests registered button rects, focuses a pre-created hidden
/// proxy, and blocks Flutter's editing input from stealing focus until
/// the keyboard is up (`visualViewport` shrink). Focus then moves
/// input-to-input; typing on the proxy is synced into the Dart
/// controller until that handoff.
web.HTMLInputElement? _keyboardPrimer;
Timer? _handoffTimer;
int _handoffTries = 0;
bool _primerInstalled = false;

/// True when there is nothing to hand off: no gesture has focused the
/// proxy since the last handoff (or release). Starts true, so a
/// [handoffSoftKeyboard] that nothing primed (desktop, an Edit dialog
/// opened without a hotspot) never touches Flutter's own focus.
bool _handoffDone = true;
bool _handoffRafPending = false;

/// Bumped by every hotspot gesture. An editor remembers the session it
/// handed off in and releases only that one, so an editor closing late
/// (its route / switcher still animating out) cannot drop the keyboard
/// the next editor's tap just raised.
int _session = 0;

/// The current keyboard session (see [releaseSoftKeyboard]).
int get softKeyboardSession => _session;

/// Safety net for a hotspot tap that ends up handing off nothing (a
/// disabled type pill, a tap that opened no editor).
Timer? _primeSafetyNet;
bool _focusPatched = false;
bool _viewFocusBlocked = false;
String? _armedKind;
final _hotspots = <String, _KbHotspot>{};

/// Flutter web's editing input is either a semantics text-field
/// (Safari / iOS) or a node under `flt-text-editing-host`.
const _flutterInputSelector =
    'input[data-semantics-role="text-field"],'
    'textarea[data-semantics-role="text-field"],'
    'flt-text-editing-host input,flt-text-editing-host textarea,'
    'input.flt-text-editing,textarea.flt-text-editing';

/// Skip the New event / New stream open animation on touch web so the
/// field can exist as soon as possible after the tap. Desktop keeps
/// the usual animation and autofocus.
bool get instantSoftKeyboardOpen => _shouldPrimeKeyboard;

/// Install capture-phase listeners. Call once from main().
void installSoftKeyboardPrimer() {
  if (_primerInstalled) return;
  _primerInstalled = true;
  if (!_shouldPrimeKeyboard) return;
  _installFocusPatch();
  // The proxy must already be in the DOM and laid out before the first
  // tap. Creating it inside the gesture is why the first device tap
  // never raised the keyboard (later taps reused the existing node).
  if (web.document.body != null) {
    _ensurePrimer();
  } else {
    web.window.addEventListener(
      'load',
      ((web.Event _) => _ensurePrimer()).toJS,
    );
  }
  _listen('pointerdown', armOnly: true);
  _listen('touchstart', armOnly: true);
  _listen('touchend', prime: true);
  _listen('click', prime: true);
  // After touchend focus, a compatibility mousedown on the canvas can
  // move focus to <body>. Cancel it while the proxy is held.
  web.document.addEventListener(
    'mousedown',
    ((web.Event e) {
      if (_keyboardPrimer == null || _handoffDone || !_viewFocusBlocked) {
        return;
      }
      if (e.cancelable) e.preventDefault();
    }).toJS,
    true.toJS,
  );
}

void _listen(String type, {bool prime = false, bool armOnly = false}) {
  web.document.addEventListener(
    type,
    ((web.Event e) {
      final point = _eventPoint(e);
      final hit = point == null ? null : _hitHotspot(point.x, point.y);
      if (armOnly) {
        // A miss starts a new gesture: do not prime later events from
        // a leftover kind (that used to open the keyboard on a tap
        // anywhere after the first button press).
        if (hit == null) {
          if (type == 'pointerdown' || type == 'touchstart') {
            _armedKind = null;
          }
          return;
        }
        _armViewFocusBlock();
        _armedKind = hit.kind;
        // Set inputmode now so the proxy is already decimal (or text)
        // before touchend focus().
        _ensurePrimer(decimal: hit.kind == 'decimal');
        // Suppress compatibility mouse events that would blur the
        // proxy after the touchend focus.
        if (e.cancelable) e.preventDefault();
        return;
      }
      // Prime only if THIS gesture started on a New / FAB hotspot.
      // Never retarget a later click onto a hotspot that appeared under
      // the finger after the Transactions overlay opened: on a phone the
      // + New button sits where the list-icon tap was, and the
      // compatibility click would otherwise focus the hidden decimal
      // proxy and raise the number pad on an empty list.
      if (prime) {
        if (_armedKind == null) return;
        primeSoftKeyboard(decimal: _armedKind == 'decimal', via: type);
      }
    }).toJS,
    true.toJS,
  );
}

class _KbHotspot {
  _KbHotspot({
    required this.id,
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    required this.kind,
  });

  final String id;
  final double left;
  final double top;
  final double width;
  final double height;
  final String kind;

  bool contains(double x, double y, {double pad = 12}) =>
      x >= left - pad &&
      x <= left + width + pad &&
      y >= top - pad &&
      y <= top + height + pad;
}

/// Screen rect of a New event / New stream / FAB / day-add control.
/// The capture listener hit-tests the touch against these rects so it
/// can focus the proxy inside the gesture, without waiting for Dart
/// onTap and without walking event.target (on a real iPhone that is
/// the Flutter glass pane, not a labelled semantics node).
void registerKbHotspot({
  required String id,
  required double left,
  required double top,
  required double width,
  required double height,
  required String kind,
}) {
  _hotspots[id] = _KbHotspot(
    id: id,
    left: left,
    top: top,
    width: width,
    height: height,
    kind: kind,
  );
}

void unregisterKbHotspot(String id) {
  _hotspots.remove(id);
}

_KbHotspot? _hitHotspot(double x, double y) {
  _KbHotspot? best;
  var bestArea = double.infinity;
  for (final h in _hotspots.values) {
    if (!h.contains(x, y)) continue;
    final area = h.width * h.height;
    if (area < bestArea) {
      best = h;
      bestArea = area;
    }
  }
  return best;
}

({double x, double y})? _eventPoint(web.Event e) {
  if (e.isA<web.TouchEvent>()) {
    final te = e as web.TouchEvent;
    final list = te.changedTouches.length > 0 ? te.changedTouches : te.touches;
    if (list.length > 0) {
      final t = list.item(0);
      if (t != null) {
        return (x: t.clientX.toDouble(), y: t.clientY.toDouble());
      }
    }
    return null;
  }
  if (e.isA<web.MouseEvent>()) {
    final m = e as web.MouseEvent;
    return (x: m.clientX.toDouble(), y: m.clientY.toDouble());
  }
  return null;
}

/// Patch HTMLElement.focus / blur so Flutter's view-root focus
/// (Timer(0) requestViewFocusChange, safeBlur) and a raw blur()
/// cannot take focus off the proxy. A blur followed by refocus
/// can dismiss the iOS keyboard, so we skip the steal rather than
/// repairing it afterwards. The Flutter field is allowed through
/// only once [handoffSoftKeyboard] sets the block to `handoff`.
void _installFocusPatch() {
  if (_focusPatched) return;
  _focusPatched = true;
  final script = web.document.createElement('script') as web.HTMLScriptElement;
  script.text = [
    '(function () {',
    '  if (window.__kbFocusPatched) return;',
    '  window.__kbFocusPatched = true;',
    "  var attr = 'data-kb-block';",
    "  var primerSel = '[data-kb-primer=\"1\"]';",
    '  function blocked() {',
    '    var root = document.documentElement;',
    '    return root && root.getAttribute(attr) === "1";',
    '  }',
    '  function primer() { return document.querySelector(primerSel); }',
    '  function handingOff() {',
    '    var root = document.documentElement;',
    '    return root && root.getAttribute(attr) === "handoff";',
    '  }',
    '  function allowed(el) {',
    '    if (!el) return false;',
    '    if (el === primer()) return true;',
    '    if (!handingOff()) return false;',
    '    var role = el.getAttribute && el.getAttribute("data-semantics-role");',
    '    var cls = (el.className && String(el.className)) || "";',
    '    if (role === "text-field") return true;',
    '    if (cls.indexOf("flt-text-editing") !== -1) return true;',
    '    if (el.closest && el.closest("flt-text-editing-host")) return true;',
    '    return false;',
    '  }',
    '  var origFocus = HTMLElement.prototype.focus;',
    '  HTMLElement.prototype.focus = function (opts) {',
    '    if (blocked() && primer() && !allowed(this)) return;',
    '    return origFocus.call(this, opts);',
    '  };',
    '  var origBlur = HTMLElement.prototype.blur;',
    '  HTMLElement.prototype.blur = function () {',
    '    if (blocked() && this === primer()) return;',
    '    return origBlur.call(this);',
    '  };',
    '})();',
  ].join('\n');
  (web.document.head ?? web.document.documentElement)?.append(script);
}

void _armViewFocusBlock() {
  // A new hotspot gesture always starts a fresh handoff cycle, even
  // if the previous editor left the block armed or `_handoffDone` set.
  _session++;
  _handoffDone = false;
  _viewFocusBlocked = true;
  web.document.documentElement?.setAttribute('data-kb-block', '1');
}

void _disarmViewFocusBlock() {
  _viewFocusBlocked = false;
  _armedKind = null;
  web.document.documentElement?.removeAttribute('data-kb-block');
}

String _primerCss() =>
    'position:fixed;left:0;bottom:0;width:100%;height:40px;'
    'font-size:16px;line-height:40px;border:0;padding:0;margin:0;'
    'background:transparent;color:transparent;caret-color:transparent;'
    'opacity:0.02;z-index:99999;outline:none;pointer-events:none;';

void Function(String text)? _proxyTextHandler;
double? _viewportAtPrime;
bool _kbViewportHooked = false;
Timer? _inputModeLock;

void _applyInputMode(web.Element el, String mode) {
  if (mode.isEmpty) return;
  el.setAttribute('inputmode', mode);
  if (el.isA<web.HTMLInputElement>()) {
    (el as web.HTMLInputElement).inputMode = mode;
  } else if (el.isA<web.HTMLTextAreaElement>()) {
    (el as web.HTMLTextAreaElement).inputMode = mode;
  }
}

/// Flutter's iOS semantics input is `type=text` and strips `inputmode`
/// on each update, which would swap the decimal pad for the
/// alphanumeric keyboard after handoff. Keep the proxy's mode on that
/// one target while it stays focused, and stop as soon as focus moves
/// on: the next field (Label after Amount) has its own keyboard type
/// and must not inherit the number pad.
void _lockHandoffInputMode(web.Element el, String mode) {
  _applyInputMode(el, mode);
  _inputModeLock?.cancel();
  _inputModeLock = Timer.periodic(const Duration(milliseconds: 50), (t) {
    final current = web.document.activeElement;
    if (current == null || !identical(current, el) || !el.isConnected) {
      t.cancel();
      return;
    }
    if (current.getAttribute('inputmode') != mode) {
      _applyInputMode(current, mode);
    }
  });
}

void setSoftKeyboardTextHandler(void Function(String text)? handler) {
  _proxyTextHandler = handler;
}

/// A pointer landed on Amount (or another editor text field). If the
/// primer handoff is stuck with the focus patch still armed, drop the
/// patch so this gesture can focus Flutter's input. iOS will raise the
/// keyboard because `focus()` happens inside the tap.
void onSoftKeyboardFieldPointer() {
  if (!_shouldPrimeKeyboard) return;
  if (_handoffDone && !_viewFocusBlocked) return;
  if (_tryHandoff()) return;
  // Keep the patch until the keyboard is up or the handoff timer has
  // given up, so a leftover click from the opening tap cannot steal
  // focus from the primer before iOS has raised the pad.
  if (_keyboardIsUp() || _handoffTries >= 16) {
    _disarmViewFocusBlock();
  }
}

void _noteViewport() {
  final vv = web.window.visualViewport;
  _viewportAtPrime = (vv?.height ?? web.window.innerHeight).toDouble();
}

/// The soft keyboard is visibly up: the visual viewport shrank since the
/// prime, or is already well short of the layout viewport (the keyboard
/// was up before the prime: a type pill tap while typing, or moving
/// between fields). Without the second check a prime with the keyboard
/// already up waited for a shrink that never came, and keystrokes went
/// to the hidden proxy for the whole fallback delay.
bool _keyboardIsUp() {
  final vv = web.window.visualViewport;
  final now = (vv?.height ?? web.window.innerHeight).toDouble();
  final start = _viewportAtPrime;
  if (start != null && start - now > 80) return true;
  return vv != null && web.window.innerHeight - now > 120;
}

void _onProxyTyped(String text) {
  _proxyTextHandler?.call(text);
  final field = _findFlutterField();
  if (field == null) return;
  if (field.isA<web.HTMLInputElement>()) {
    final inp = field as web.HTMLInputElement;
    if (inp.value != text) {
      inp.value = text;
      inp.dispatchEvent(web.Event('input'));
    }
  } else if (field.isA<web.HTMLTextAreaElement>()) {
    final area = field as web.HTMLTextAreaElement;
    if (area.value != text) {
      area.value = text;
      area.dispatchEvent(web.Event('input'));
    }
  }
}

/// Create (or reuse) the standing proxy. Does not focus it.
web.HTMLInputElement? _ensurePrimer({bool decimal = false}) {
  var existing = _keyboardPrimer;
  if (existing == null || !existing.isConnected) {
    final listed = web.document.querySelector('[data-kb-primer="1"]');
    if (listed != null && listed.isA<web.HTMLInputElement>()) {
      existing = listed as web.HTMLInputElement;
    }
  }
  if (existing != null && existing.isConnected) {
    existing.inputMode = decimal ? 'decimal' : 'text';
    existing.style.cssText = _primerCss();
    _keyboardPrimer = existing;
    return existing;
  }
  existing?.remove();
  final input = web.document.createElement('input') as web.HTMLInputElement
    ..type = 'text'
    ..inputMode = decimal ? 'decimal' : 'text'
    ..tabIndex = -1
    ..setAttribute('data-kb-primer', '1')
    ..setAttribute('autocomplete', 'off')
    ..setAttribute('autocorrect', 'off')
    ..setAttribute('autocapitalize', 'none')
    ..setAttribute('spellcheck', 'false')
    ..enterKeyHint = 'done';
  input.style.cssText = _primerCss();
  web.document.body?.append(input);
  _keyboardPrimer = input;
  input.addEventListener('blur', ((web.Event _) => _onPrimerBlur()).toJS);
  input.addEventListener(
    'input',
    ((web.Event _) => _onProxyTyped(input.value)).toJS,
  );
  return input;
}

void primeSoftKeyboard({bool decimal = false, String? via}) {
  if (!_shouldPrimeKeyboard) return;
  final input = _ensurePrimer(decimal: decimal);
  if (input == null) return;
  // Dart onPointerUp / showDialog must not focus: on CriOS that ran
  // at pointerup, before touchend. Capture-phase touchend/click owns
  // focus().
  if (via == null || via == 'dart') return;
  // A touch tap delivers touchend and then a compatibility click, and
  // the editor may already have started the primer → field handoff in
  // between (type-pill tap). Cancelling that poll here left the proxy
  // holding focus with data-kb-block=1 forever, so the field never got
  // the keyboard back. Keep a running poll; only start a fresh cycle
  // when none is running.
  final polling = _handoffRafPending && _handoffTimer != null;
  if (!polling) {
    _handoffTimer?.cancel();
    _handoffTries = 0;
    _handoffRafPending = false;
  }
  _inputModeLock?.cancel();
  _handoffDone = false;
  _noteViewport();
  // Re-priming while a field is being edited (a type pill tap): start the
  // proxy from that field's text, so what is typed before the handoff is
  // appended to it instead of replacing it.
  if (!identical(web.document.activeElement, input)) {
    final active = web.document.activeElement;
    input.value = active != null && _isFlutterField(active)
        ? _inputValue(active)
        : '';
  }
  input.focus(web.FocusOptions(preventScroll: true));
  // Normally the editor / dialog that opens starts the handoff within a
  // frame or two. If nothing does (a disabled pill, a tap that opened
  // nothing), hand back to whatever Flutter is editing, or give up and
  // hide the keyboard: never leave the proxy holding focus (and the
  // focus patch armed) indefinitely.
  _primeSafetyNet?.cancel();
  final session = _session;
  _primeSafetyNet = Timer(const Duration(milliseconds: 600), () {
    if (session != _session || _handoffDone || _handoffRafPending) return;
    handoffSoftKeyboard();
  });
}

String _inputValue(web.Element el) {
  if (el.isA<web.HTMLInputElement>()) return (el as web.HTMLInputElement).value;
  if (el.isA<web.HTMLTextAreaElement>()) {
    return (el as web.HTMLTextAreaElement).value;
  }
  return '';
}

void _onPrimerBlur() {
  final input = _keyboardPrimer;
  if (input == null || _handoffDone) return;
  final active = web.document.activeElement;
  if (active != null && _isFlutterField(active)) {
    scheduleMicrotask(_dropPrimer);
    return;
  }
  // _tryHandoff sets data-kb-block=handoff, then focuses the field.
  // During that transition WebKit reports activeElement as <body>.
  final block = web.document.documentElement?.getAttribute('data-kb-block');
  if (block == 'handoff') return;
}

/// Move focus from the proxy to Flutter's text-editing input, once
/// the keyboard is visibly up (visualViewport shrink). Safe to call
/// on every requestFocus; it no-ops when nothing was primed (desktop,
/// edit views). Until then, typed text is synced into the Dart
/// controller via [setSoftKeyboardTextHandler].
///
/// Returns the keyboard session this handoff belongs to, for
/// [releaseSoftKeyboard].
int handoffSoftKeyboard() {
  if (_keyboardPrimer == null) return _session;
  if (_handoffDone) return _session;
  if (_handoffRafPending) return _session;
  _primeSafetyNet?.cancel();
  _handoffRafPending = true;
  _noteViewport();
  if (!_kbViewportHooked) {
    _kbViewportHooked = true;
    web.window.visualViewport?.addEventListener(
      'resize',
      ((web.Event _) {
        if (_handoffDone || _keyboardPrimer == null) return;
        if (_keyboardIsUp()) _tryHandoff();
      }).toJS,
    );
  }
  _handoffTimer?.cancel();
  _handoffTries = 0;
  _handoffTimer = Timer.periodic(const Duration(milliseconds: 50), (t) {
    if (_handoffDone || _keyboardPrimer == null) {
      t.cancel();
      _handoffRafPending = false;
      return;
    }
    _handoffTries++;
    // Keep polling until a field actually takes focus: the field may
    // not have its editing input yet on the first ticks (a type switch
    // that swaps Amount for "Actual balance"), and stopping after one
    // failed try left the proxy holding focus for good.
    if (_keyboardIsUp() && _tryHandoff()) {
      t.cancel();
      _handoffRafPending = false;
      return;
    }
    // Give the keyboard time to appear; then hand off anyway so
    // desktop / WebKit emulation (no visualViewport shrink) still
    // reaches the Flutter field.
    if (_handoffTries >= 16) {
      // If no Flutter field could take focus, drop the patch so a
      // later tap on Amount is not blocked forever (DEV-12).
      if (!_tryHandoff(lastResort: true)) _abandonHandoff();
      t.cancel();
      _handoffRafPending = false;
    }
  });
  return _session;
}

bool _isPrimer(web.Element el) =>
    identical(el, _keyboardPrimer) || el.getAttribute('data-kb-primer') == '1';

/// Flutter's iOS autofill form adds a hidden `input.submitBtn`. It sits
/// inside `flt-text-editing-host`, so it looked like a text field and
/// could win a handoff; focusing it shows no keyboard.
bool _isSubmitButton(web.Element el) =>
    (el.getAttribute('class') ?? '').split(' ').contains('submitBtn') ||
    el.getAttribute('type') == 'submit';

/// Dormant autofill inputs from a field that was closed or replaced
/// (Debit → Sync swaps Amount for "Actual balance"): Flutter keeps them
/// in the DOM for autofill but parks them with an inline `top` / `left`
/// of -9999px. They are still connected, so a handoff could focus one:
/// no keyboard, and the visible field looks unfocused.
///
/// Only that inline style marks them. The live editing input on iOS is
/// *also* off screen until it is focused (Flutter moves it there with a
/// `transform` and places it 100ms after its `focus` event), so a
/// bounding-box test would reject exactly the field the handoff is for:
/// with Flutter's own focus() held back by the patch it never moves, and
/// the proxy kept the keyboard for good.
bool _isDormant(web.Element el) {
  final st = (el as web.HTMLElement).style;
  return st.top == '-9999px' || st.left == '-9999px';
}

bool _isFlutterField(web.Element el) {
  if (_isPrimer(el)) return false;
  if (_isSubmitButton(el)) return false;
  if (_isDormant(el)) return false;
  if (el.getAttribute('data-semantics-role') == 'text-field') return true;
  final cls = el.getAttribute('class') ?? '';
  if (cls.contains('flt-text-editing')) return true;
  var p = el.parentElement;
  while (p != null) {
    if (p.nodeName == 'FLT-TEXT-EDITING-HOST') return true;
    p = p.parentElement;
  }
  return false;
}

/// Flutter text-editing inputs, excluding the primer, autofill submit
/// buttons and dormant inputs of closed fields.
Iterable<web.Element> _flutterFields() sync* {
  final list = web.document.querySelectorAll(_flutterInputSelector);
  for (var i = 0; i < list.length; i++) {
    final node = list.item(i);
    if (node == null || node.nodeName == '#text') continue;
    final el = node as web.Element;
    if (_isPrimer(el)) continue;
    if (_isSubmitButton(el)) continue;
    if (_isDormant(el)) continue;
    yield el;
  }
}

web.Element? _findFlutterField() {
  final candidates = _handoffCandidates();
  return candidates.isEmpty ? null : candidates.first;
}

/// Usable handoff targets. Prefer the field Flutter is already
/// editing (its text-editing host), then the primer's inputMode,
/// then the topmost match.
///
/// Amount sits above Label on a new event; a Loan puts Label above
/// "Amount borrowed". A "topmost only" or "newest in the DOM" pick
/// was handing the decimal primer to Label (DEV-12).
List<web.Element> _handoffCandidates({bool requireMode = false}) {
  final want = _keyboardPrimer?.inputMode ?? '';
  final usable = [
    for (final el in _flutterFields())
      if (_isCandidateHandoffTarget(el, requireMode: requireMode)) el,
  ];
  int top(web.Element el) =>
      (el as web.HTMLElement).getBoundingClientRect().top.round();
  usable.sort((a, b) {
    final ae = _isLiveEditingField(a);
    final be = _isLiveEditingField(b);
    if (ae != be) return ae ? -1 : 1;
    if (want.isNotEmpty) {
      final am = (a as web.HTMLElement).inputMode == want;
      final bm = (b as web.HTMLElement).inputMode == want;
      if (am != bm) return am ? -1 : 1;
    }
    return top(a) - top(b);
  });
  return usable;
}

/// True when [el] is the input Flutter is currently editing.
bool _isLiveEditingField(web.Element el) {
  final cls = el.getAttribute('class') ?? '';
  if (cls.contains('flt-text-editing')) return true;
  var p = el.parentElement;
  while (p != null) {
    if (p.nodeName == 'FLT-TEXT-EDITING-HOST') return true;
    p = p.parentElement;
  }
  return false;
}

bool _isCandidateHandoffTarget(web.Element el, {bool requireMode = false}) {
  if (!el.isConnected) return false;
  if (el.getAttribute('disabled') != null) return false;
  if (requireMode) {
    final want = _keyboardPrimer?.inputMode ?? '';
    if (want.isNotEmpty && (el as web.HTMLElement).inputMode != want) {
      return false;
    }
  }
  final st = web.window.getComputedStyle(el as web.HTMLElement);
  if (st.display == 'none' || st.visibility == 'hidden') return false;
  return true;
}

/// Make the semantics input a keyboard-worthy target (attached, not
/// display:none, non-zero size, font-size 16, not fully transparent)
/// so the handoff is a direct input→input focus, not proxy→body.
bool _prepareHandoffTarget(web.Element el) {
  if (!el.isConnected) return false;
  if (el.getAttribute('disabled') != null) return false;
  final he = el as web.HTMLElement;
  final st = web.window.getComputedStyle(he);
  if (st.display == 'none' || st.visibility == 'hidden') return false;
  he.style.fontSize = '16px';
  if (he.offsetWidth < 16) he.style.minWidth = '16px';
  if (he.offsetHeight < 16) he.style.minHeight = '16px';
  if (st.opacity == '0') he.style.opacity = '0.02';
  // Do not stamp the primer's inputMode on every candidate: a failed
  // try on Label would leave it looking decimal, and a later Loan
  // handoff would pick Label over "Amount borrowed".
  return he.offsetWidth >= 16 && he.offsetHeight >= 16;
}

bool _tryHandoff({bool lastResort = false}) {
  if (_handoffDone || _keyboardPrimer == null) return true;
  final active = web.document.activeElement;
  if (active != null && _isFlutterField(active)) {
    final mode = _keyboardPrimer?.inputMode ?? '';
    if (mode.isNotEmpty) _lockHandoffInputMode(active, mode);
    scheduleMicrotask(_dropPrimer);
    return true;
  }
  // Copy anything already typed on the proxy once, then try each
  // usable Flutter field (never get stuck on a hidden leftover from
  // the previous editor).
  final typed = _keyboardPrimer?.value ?? '';
  if (typed.isNotEmpty) _onProxyTyped(typed);
  final mode = _keyboardPrimer?.inputMode ?? '';
  for (final next in _handoffCandidates(requireMode: !lastResort)) {
    if (!_prepareHandoffTarget(next)) continue;
    // Allow this field through the focus patch and move focus directly.
    web.document.documentElement?.setAttribute('data-kb-block', 'handoff');
    (next as web.HTMLElement).focus(web.FocusOptions(preventScroll: true));
    final now = web.document.activeElement;
    if (now != null && _isFlutterField(now)) {
      if (mode.isNotEmpty) _lockHandoffInputMode(now, mode);
      scheduleMicrotask(_dropPrimer);
      return true;
    }
  }
  // Nothing took focus: put the patch back as it was, so Flutter's own
  // focus() calls stay held until the next try.
  if (_viewFocusBlocked) {
    web.document.documentElement?.setAttribute('data-kb-block', '1');
  }
  return false;
}

/// Visible Flutter editing input whose box overlaps the field rect the
/// most (iOS editing host inputs are laid over the focused field; dormant
/// autofill inputs are parked far off-screen).
web.Element? _fieldOverlapping(
  List<web.Element> fields,
  double left,
  double top,
  double width,
  double height,
) {
  web.Element? best;
  var bestArea = 0.0;
  final right = left + width;
  final bottom = top + height;
  for (final el in fields) {
    if (!_isCandidateHandoffTarget(el)) continue;
    final r = (el as web.HTMLElement).getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0) continue;
    final ox =
        math.min(right, r.right.toDouble()) - math.max(left, r.left.toDouble());
    final oy =
        math.min(bottom, r.bottom.toDouble()) - math.max(top, r.top.toDouble());
    if (ox <= 0 || oy <= 0) continue;
    final area = ox * oy;
    if (area > bestArea) {
      bestArea = area;
      best = el;
    }
  }
  return best;
}

String _ariaFirstLine(web.Element el) => (el.getAttribute('aria-label') ?? '')
    .split('\n')
    .first
    .trim()
    .toLowerCase();

/// Hand the keyboard to the Flutter field whose label starts with one of
/// [labels] (checked in order), e.g. "Amount borrowed" on a Loan where
/// Label sits above it and would otherwise win the generic handoff.
///
/// Unlike [handoffSoftKeyboard] this also works after an earlier handoff
/// finished (`_handoffDone`) and when the proxy was dropped: it focuses
/// the target input directly, input → input, so a keyboard that is up
/// stays up. Returns true if that field is the active element.
bool handoffSoftKeyboardToField(
  List<String> labels, {
  double? left,
  double? top,
  double? width,
  double? height,
}) {
  if (!_shouldPrimeKeyboard) return false;
  final fields = _flutterFields().toList();
  web.Element? target;
  // Without the semantics tree (a normal iPhone, no screen reader) the
  // editing inputs carry no aria-label, so match the DOM input that
  // Flutter laid over the field's box instead.
  if (left != null && top != null && width != null && height != null) {
    target = _fieldOverlapping(fields, left, top, width, height);
  }
  for (final want in labels) {
    if (target != null) break;
    final w = want.toLowerCase();
    for (final el in fields) {
      if (_ariaFirstLine(el).startsWith(w) && _prepareHandoffTarget(el)) {
        target = el;
        break;
      }
    }
    if (target != null) break;
  }
  if (target == null) return false;
  final active = web.document.activeElement;
  if (identical(active, target)) {
    if (_keyboardPrimer != null && !_handoffDone) {
      scheduleMicrotask(_dropPrimer);
    }
    return true;
  }
  final mode = _keyboardPrimer?.inputMode ?? '';
  final root = web.document.documentElement;
  final hadBlock = root?.getAttribute('data-kb-block');
  root?.setAttribute('data-kb-block', 'handoff');
  (target as web.HTMLElement).focus(web.FocusOptions(preventScroll: true));
  final now = web.document.activeElement;
  final ok = identical(now, target);
  if (ok) {
    if (mode.isNotEmpty) _lockHandoffInputMode(target, mode);
    if (_keyboardPrimer != null) {
      scheduleMicrotask(_dropPrimer);
    } else {
      _disarmViewFocusBlock();
    }
  } else if (hadBlock == null) {
    root?.removeAttribute('data-kb-block');
  } else {
    root?.setAttribute('data-kb-block', hadBlock);
  }
  return ok;
}

final _handoffSettledListeners = <void Function()>[];

/// True while the keyboard proxy holds focus (or its handoff is still
/// polling) and has not yet been handed to a Flutter field.
bool get softKeyboardHandoffPending =>
    _keyboardPrimer != null &&
    !_handoffDone &&
    (_viewFocusBlocked || _handoffRafPending);

/// Runs [cb] after the primer → Flutter field handoff has settled
/// (handed off, or given up). Runs it in a microtask when no handoff is
/// pending (desktop, or the proxy was never primed).
void whenSoftKeyboardHandoffSettled(void Function() cb) {
  if (!softKeyboardHandoffPending) {
    scheduleMicrotask(cb);
    return;
  }
  _handoffSettledListeners.add(cb);
}

void _notifyHandoffSettled() {
  if (_handoffSettledListeners.isEmpty) return;
  final listeners = List.of(_handoffSettledListeners);
  _handoffSettledListeners.clear();
  for (final l in listeners) {
    scheduleMicrotask(l);
  }
}

void _dropPrimer() {
  _handoffTimer?.cancel();
  _handoffTimer = null;
  _primeSafetyNet?.cancel();
  _handoffDone = true;
  _disarmViewFocusBlock();
  final input = _keyboardPrimer;
  if (input != null) {
    // Keep the standing proxy in the DOM so the next first tap does
    // not have to create it inside the gesture.
    input.value = '';
  }
  _notifyHandoffSettled();
}

/// No Flutter field took the keyboard in time: drop the focus patch and
/// hide the keyboard rather than leave it up over nothing (typing into an
/// invisible proxy). A later tap on a field focuses it directly.
void _abandonHandoff() {
  _handoffTimer?.cancel();
  _handoffTimer = null;
  _primeSafetyNet?.cancel();
  _handoffRafPending = false;
  _handoffDone = true;
  _disarmViewFocusBlock();
  _blurPrimerIfFocused();
  _notifyHandoffSettled();
}

/// Blur the proxy if it holds focus (the focus patch must already be
/// disarmed: while it is armed the patched `blur()` on the proxy is a
/// no-op) and swap in a fresh one for the next gesture.
void _blurPrimerIfFocused() {
  final input = _keyboardPrimer;
  if (input == null) return;
  input.value = '';
  if (!identical(web.document.activeElement, input)) return;
  input.blur();
  _recyclePrimer();
}

/// Replace the standing proxy with a fresh, already-laid-out input so
/// the next first tap does not have to focus a node that iOS has
/// already used for a previous keyboard session.
void _recyclePrimer() {
  final old = _keyboardPrimer;
  final decimal = old?.inputMode == 'decimal';
  _keyboardPrimer = null;
  old?.remove();
  _ensurePrimer(decimal: decimal);
}

/// Copy any text still sitting in the keyboard proxy (or the focused
/// Flutter field) into the registered handler, then blur so the
/// controller holds the value currently being typed. Call this before
/// Accept / Save when the keyboard may still be up (iOS).
void flushSoftKeyboard() {
  final primer = _keyboardPrimer;
  if (primer != null && primer.value.isNotEmpty) {
    _onProxyTyped(primer.value);
  }
  final active = web.document.activeElement;
  if (active == null || !_isFlutterField(active)) return;
  var text = '';
  if (active.isA<web.HTMLInputElement>()) {
    text = (active as web.HTMLInputElement).value;
  } else if (active.isA<web.HTMLTextAreaElement>()) {
    text = (active as web.HTMLTextAreaElement).value;
  }
  if (text.isNotEmpty) {
    _proxyTextHandler?.call(text);
    active.dispatchEvent(web.Event('input'));
  }
  (active as web.HTMLElement).blur();
}

/// Drop a primed proxy (and its focus patch) so the keyboard hides when
/// a view with nothing to type into is shown, or an editor closes.
///
/// [session] (from [handoffSoftKeyboard] / [softKeyboardSession]): only
/// release that keyboard session. An editor that is still animating out
/// when the user has already tapped New elsewhere must not drop the new
/// editor's keyboard. Without [session] (the Transactions list) only an
/// idle prime is dropped, never a handoff in progress.
///
/// Never blurs Flutter's own editing input: that would close the text
/// connection of whatever field is being edited (a dialog over the
/// list, the next editor).
void releaseSoftKeyboard({int? session}) {
  if (session != null) {
    if (session != _session) return;
  } else if (_handoffRafPending) {
    return;
  }
  if (_handoffDone && !_viewFocusBlocked) {
    // Nothing primed: just make sure no stray proxy keeps the keyboard.
    if (identical(web.document.activeElement, _keyboardPrimer)) {
      _blurPrimerIfFocused();
    }
    return;
  }
  _handoffTimer?.cancel();
  _handoffTimer = null;
  _primeSafetyNet?.cancel();
  _inputModeLock?.cancel();
  _handoffRafPending = false;
  _handoffDone = true;
  _disarmViewFocusBlock();
  _blurPrimerIfFocused();
  _notifyHandoffSettled();
}

bool get _shouldPrimeKeyboard {
  final w = web.window;
  if (w.matchMedia('(pointer: coarse)').matches) return true;
  if (w.navigator.maxTouchPoints > 0 && w.matchMedia('(hover: none)').matches) {
    return true;
  }
  return false;
}

/// The clipboard's text, read with `navigator.clipboard.readText()`. Call it
/// synchronously from the tap (iOS Safari only allows the read inside the
/// user's gesture, and then shows its own "Paste" button to confirm).
/// Throws a [ClipboardReadException] when the read is denied or the
/// browser has no clipboard API (e.g. an insecure origin).
Future<String?> readClipboardText() async {
  final web.Clipboard? clip = web.window.navigator.clipboard as web.Clipboard?;
  if (clip == null) {
    throw const ClipboardReadException('This browser can’t read the clipboard');
  }
  try {
    final text = await clip.readText().toDart;
    return text.toDart;
  } catch (e) {
    throw ClipboardReadException('$e');
  }
}

/// The clipboard could not be read (denied, unavailable or failed).
class ClipboardReadException implements Exception {
  const ClipboardReadException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The primary pointer is a finger (phones, tablets).
bool get coarsePointer => web.window.matchMedia('(pointer: coarse)').matches;

/// The browser's visible area in CSS pixels, including [VisualViewport.offsetLeft]
/// / [VisualViewport.offsetTop] when iOS chrome or a scroll insets the layout
/// viewport. Null only if the browser has no VisualViewport.
Rect? visualViewportRect() {
  final vv = web.window.visualViewport;
  if (vv == null) return null;
  return Rect.fromLTWH(
    vv.offsetLeft.toDouble(),
    vv.offsetTop.toDouble(),
    vv.width.toDouble(),
    vv.height.toDouble(),
  );
}

/// [f] runs when the visual or window viewport is resized or scrolled
/// (iOS browser bars, the soft keyboard, rotation).
Object onVisualViewportChange(void Function() f) {
  final handler = ((web.Event _) => f()).toJS;
  web.window.visualViewport?.addEventListener('resize', handler);
  web.window.visualViewport?.addEventListener('scroll', handler);
  web.window.addEventListener('resize', handler);
  return handler;
}

void offVisualViewportChange(Object handle) {
  final handler = handle as JSFunction;
  web.window.visualViewport?.removeEventListener('resize', handler);
  web.window.visualViewport?.removeEventListener('scroll', handler);
  web.window.removeEventListener('resize', handler);
}
