/// The Flutter side of the mobile-web soft keyboard (the DOM side, with
/// the hidden proxy input, hotspots and focus patch, is in page_web.dart).
///
/// Every place that moves focus into a text field for the user (a new
/// event's Amount, a new stream's Name, the field that replaces Amount
/// when the type changes) goes through [focusTextField], so the three
/// steps it needs always happen in the same order:
///
/// 1. Flutter focus on the field's node;
/// 2. a live text-input connection for the field that owns that node now
///    (a field rebuilt under an already-focused node gets no focus change,
///    so it would never open one, and typing went nowhere);
/// 3. the proxy → field handoff, which moves the DOM focus (and so the
///    keyboard a tap raised on the proxy) onto Flutter's editing input.
///
/// Text typed on the proxy before the handoff is applied to whichever
/// field has focus by [applySoftKeyboardText], so it lands in the field
/// the user sees (Amount, "Actual balance", "Amount borrowed", a name).
library;

import 'package:flutter/widgets.dart';

import 'page_stub.dart' if (dart.library.js_interop) 'page_web.dart' as page;

/// The [EditableTextState] behind [node] when [node] is a text field's
/// focus node (EditableText hosts it in its own Focus widget).
EditableTextState? editableTextOf(FocusNode? node) {
  final ctx = node?.context;
  if (ctx == null || !ctx.mounted) return null;
  if (ctx is StatefulElement) {
    final state = ctx.state;
    if (state is EditableTextState) return state;
  }
  return ctx.findAncestorStateOfType<EditableTextState>();
}

/// Focuses [node]'s text field for typing (see the library comment) and
/// returns the keyboard session the handoff belongs to, for
/// `releaseSoftKeyboard(session: …)` when the owner goes away. A node
/// that is not in the tree yet is left alone.
int focusTextField(FocusNode node, {bool handoff = true}) {
  if (node.context == null) return page.softKeyboardSession;
  page.setSoftKeyboardTextHandler(applySoftKeyboardText);
  if (!node.hasFocus) {
    node.requestFocus();
  } else {
    final field = editableTextOf(node);
    if (field != null && field.mounted && !field.widget.readOnly) {
      field.requestKeyboard();
    }
  }
  return handoff ? page.handoffSoftKeyboard() : page.softKeyboardSession;
}

/// Puts [text] (everything typed on the keyboard proxy so far) into the
/// focused text field, as typing would (formatters, onChanged). No-op
/// when no editable text field has focus.
void applySoftKeyboardText(String text) {
  final field = editableTextOf(FocusManager.instance.primaryFocus);
  if (field == null || !field.mounted || field.widget.readOnly) return;
  if (field.textEditingValue.text == text) return;
  field.userUpdateTextEditingValue(
    TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    ),
    SelectionChangedCause.keyboard,
  );
}
