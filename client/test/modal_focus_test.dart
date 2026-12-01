// Opening a modal (especially from a popup menu) must leave its text
// field focused and able to accept typing — a closing MenuAnchor must
// not steal focus, and the iOS soft-keyboard primer must be called
// inside the opening tap.
import 'package:budget_client/data/models.dart';
import 'package:budget_client/data/sharing.dart';
import 'package:budget_client/features/categories/categories_manager.dart';
import 'package:budget_client/features/sharing/share_dialog.dart';
import 'package:budget_client/features/variables/variables_manager.dart';
import 'package:budget_client/state/auth_providers.dart';
import 'package:budget_client/state/providers.dart';
import 'package:budget_client/widgets/app_dialog.dart';
import 'package:budget_client/widgets/app_menu_anchor.dart';
import 'package:budget_client/widgets/stream_dialog.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:budget_client/boot/page_stub.dart' as page;

import 'sharing_test.dart' show FakeSharing;
import 'support/fake_auth.dart';
import 'support/fake_categories.dart';
import 'support/fake_streams.dart';
import 'variables/manager_support.dart';

Finder _field(String key) => find.descendant(
  of: find.byKey(ValueKey(key)),
  matching: find.byType(EditableText),
);

Future<void> _type(WidgetTester tester, String key, String text) async {
  final field = _field(key);
  expect(field, findsOneWidget, reason: 'no field $key');
  await tester.tap(field);
  await tester.pump();
  await tester.enterText(field, text);
  await tester.pump();
  expect(
    tester.widget<EditableText>(field).controller.text,
    text,
    reason: 'typing into $key',
  );
}

/// A menu whose item opens [open].
Future<void> _openFromMenu(
  WidgetTester tester, {
  required Future<void> Function(BuildContext context) open,
  List<Override> overrides = const [],
  String item = 'Open modal',
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: overrides,
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => AppMenuAnchor(
              menuChildren: [
                MenuItemButton(
                  key: const ValueKey('modal-menu-item'),
                  onPressed: () => open(context),
                  child: Text(item),
                ),
              ],
              builder: (context, controller, _) => TextButton(
                key: const ValueKey('modal-menu'),
                onPressed: () =>
                    controller.isOpen ? controller.close() : controller.open(),
                child: const Text('Menu'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byKey(const ValueKey('modal-menu')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('modal-menu-item')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'showAppDialog from a menu focuses the field and accepts typing',
    (tester) async {
      final ctrl = TextEditingController();
      addTearDown(ctrl.dispose);
      final before = page.primeSoftKeyboardCalls;
      await _openFromMenu(
        tester,
        open: (context) => showAppDialog<void>(
          context,
          builder: (_) => AlertDialog(
            title: const Text('Note'),
            content: TextField(
              key: const ValueKey('modal-field'),
              controller: ctrl,
              autofocus: true,
            ),
          ),
        ),
      );
      expect(page.primeSoftKeyboardCalls, greaterThan(before));
      expect(find.byKey(const ValueKey('modal-field')), findsOneWidget);
      final field = tester.widget<TextField>(
        find.byKey(const ValueKey('modal-field')),
      );
      expect(
        field.focusNode?.hasFocus ?? FocusManager.instance.primaryFocus != null,
        isTrue,
      );
      await _type(tester, 'modal-field', 'hello from the modal');
    },
  );

  testWidgets('New stream from a menu: Name is focused and accepts typing', (
    tester,
  ) async {
    await _openFromMenu(
      tester,
      open: (context) => showStreamDialog(context, onSave: (a) async => a),
    );
    expect(find.byKey(const ValueKey('stream-name')), findsOneWidget);
    final name = tester.widget<TextField>(
      find.byKey(const ValueKey('stream-name')),
    );
    expect(name.focusNode?.hasFocus, isTrue);
    await _type(tester, 'stream-name', 'Holiday fund');
  });

  testWidgets('Edit stream from a menu: Name is focused and accepts typing', (
    tester,
  ) async {
    final existing = BudgetStream(
      id: 'a1',
      name: 'Main',
      seedBalance: Decimal.zero,
      seedDate: DateTime(2026, 10, 16),
      lossThreshold: Decimal.zero,
    );
    await _openFromMenu(
      tester,
      open: (context) =>
          showStreamDialog(context, existing: existing, onSave: (a) async => a),
    );
    expect(find.text('Edit stream'), findsOneWidget);
    final name = tester.widget<TextField>(
      find.byKey(const ValueKey('stream-name')),
    );
    expect(name.focusNode?.hasFocus, isTrue);
    await _type(tester, 'stream-name', 'Everyday');
  });

  testWidgets('Create category from a menu: name accepts typing', (
    tester,
  ) async {
    await _openFromMenu(
      tester,
      overrides: [
        categoryRepositoryProvider.overrideWith(
          (ref) => FakeCategoryRepository(),
        ),
      ],
      open: (context) => showCreateCategoryDialog(context, streamId: 's1'),
    );
    expect(
      find.byKey(const ValueKey('create-category-dialog')),
      findsOneWidget,
    );
    final name = tester.widget<TextField>(
      find.byKey(const ValueKey('create-category-name')),
    );
    expect(
      name.focusNode?.hasFocus,
      isTrue,
      reason: 'Name should be focused on open',
    );
    await _type(tester, 'create-category-name', 'car insurance');
  });

  testWidgets(
    'Categories manager from a menu: the new-name row accepts typing',
    (tester) async {
      await _openFromMenu(
        tester,
        overrides: [
          categoryRepositoryProvider.overrideWith(
            (ref) => FakeCategoryRepository(null, const ['Rent']),
          ),
        ],
        open: (context) =>
            showCategoriesManager(context, streamId: 's1', canEdit: true),
      );
      expect(find.byKey(const ValueKey('categories-manager')), findsOneWidget);
      final name = tester.widget<TextField>(
        find.byKey(const ValueKey('category-new-name')),
      );
      expect(
        name.focusNode?.hasFocus,
        isTrue,
        reason: 'new category name should be focused on open',
      );
      await _type(tester, 'category-new-name', 'fuel');
    },
  );

  testWidgets('Share dialog from a menu: the email field accepts typing', (
    tester,
  ) async {
    await _openFromMenu(
      tester,
      overrides: [
        authRepositoryProvider.overrideWithValue(
          FakeAuthRepository(user: adminUser),
        ),
        sharingRepositoryProvider.overrideWithValue(FakeSharing()),
        streamRepositoryProvider.overrideWithValue(FakeStreamRepository()),
      ],
      open: (context) =>
          showShareDialog(context, const ShareTarget.stream('a1', 'Home')),
    );
    expect(find.byKey(const ValueKey('share-dialog')), findsOneWidget);
    await _type(tester, 'share-email', 'alex@example.com');
  });

  testWidgets(
    'Variables manager from a menu: the new-name row accepts typing',
    (tester) async {
      ServerFeatures.variables = true;
      addTearDown(() => ServerFeatures.variables = false);
      await _openFromMenu(
        tester,
        overrides: [
          variableRepositoryProvider.overrideWithValue(FakeVars(baseVars())),
          streamRepositoryProvider.overrideWithValue(FakeStreams(Role.owner)),
        ],
        open: (context) => showVariablesManager(context),
      );
      expect(find.byKey(const ValueKey('variables-manager')), findsOneWidget);
      await _type(tester, 'variable-new-name', 'rent_weekly');
    },
  );

  testWidgets('a closing menu that steals focus does not block typing once '
      'the dialog has settled', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showAppDialog<void>(
              context,
              builder: (_) => const AlertDialog(
                content: TextField(
                  key: ValueKey('modal-field'),
                  autofocus: true,
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await _type(tester, 'modal-field', 'still works');
  });
}
