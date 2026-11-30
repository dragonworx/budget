import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../boot/page_stub.dart'
    if (dart.library.js_interop) '../boot/page_web.dart';
import 'app_menu_anchor.dart';

/// Opens a [showDialog] after any [AppMenuAnchor] popup has finished
/// closing, so the closing menu cannot restore focus to its trigger
/// (which leaves the dialog's fields unfocusable).
///
/// When [textInput] is true, [primeSoftKeyboard] runs synchronously
/// during the current tap — required on iOS / Android web, where a
/// `focus()` after the gesture will not raise the keyboard. The open
/// animation is skipped on those platforms so the field exists as soon
/// as possible for the primer handoff.
///
/// The dialog is wrapped in a [FocusScope] (autofocus) and a pointer
/// listener that can unstick a blocked iOS primer handoff when the user
/// taps a field.
Future<T?> showAppDialog<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool textInput = true,
  bool decimal = false,
  bool barrierDismissible = true,
  Color? barrierColor,
  String? barrierLabel,
  bool useRootNavigator = true,
  RouteSettings? routeSettings,
  Offset? anchorPoint,
  TraversalEdgeBehavior? traversalEdgeBehavior,
  AnimationStyle? animationStyle,
}) {
  // Must stay synchronous: iOS only raises the keyboard for a focus()
  // inside the same user gesture that opened the dialog.
  if (textInput) primeSoftKeyboard(decimal: decimal);
  final style =
      animationStyle ??
      (textInput && instantSoftKeyboardOpen
          ? const AnimationStyle(
              duration: Duration.zero,
              reverseDuration: Duration.zero,
            )
          : null);

  Future<T?> present() {
    if (!context.mounted) return Future<T?>.value(null);
    return showDialog<T>(
      context: context,
      barrierDismissible: barrierDismissible,
      barrierColor: barrierColor,
      barrierLabel: barrierLabel,
      useRootNavigator: useRootNavigator,
      routeSettings: routeSettings,
      anchorPoint: anchorPoint,
      traversalEdgeBehavior: traversalEdgeBehavior,
      animationStyle: style,
      builder: (ctx) => ModalKeyboardScope(child: builder(ctx)),
    );
  }

  if (!AppMenuAnchor.isAnyOpen && !AppMenuAnchor.closedThisFrame) {
    return present();
  }
  return waitForPopupMenusToClose().then((_) => present());
}

/// Waits until every [AppMenuAnchor] has closed and one extra frame has
/// passed (the trigger often re-takes focus on that frame).
Future<void> waitForPopupMenusToClose() async {
  var frames = 0;
  while ((AppMenuAnchor.isAnyOpen || AppMenuAnchor.closedThisFrame) &&
      frames < 24) {
    await _nextFrame();
    frames++;
  }
  await _nextFrame();
}

Future<void> _nextFrame() {
  final done = Completer<void>();
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!done.isCompleted) done.complete();
  });
  SchedulerBinding.instance.scheduleFrame();
  return done.future;
}

/// Focus scope for a modal that contains text fields. Autofocuses the
/// scope so keys are not swallowed by a parent page, and forwards
/// pointer-downs to [onSoftKeyboardFieldPointer] so a stuck iOS primer
/// patch can drop on a field tap.
class ModalKeyboardScope extends StatelessWidget {
  const ModalKeyboardScope({
    super.key,
    required this.child,
    this.autofocus = true,
  });

  final Widget child;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    return FocusScope(
      autofocus: autofocus,
      child: Listener(
        behavior: HitTestBehavior.deferToChild,
        onPointerDown: (_) => onSoftKeyboardFieldPointer(),
        child: child,
      ),
    );
  }
}
