// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/ui/material/frosted_surface.dart';
import 'package:xdremux/ui/primitives/coloros_button.dart';
import 'package:xdremux/ui/primitives/coloros_confirm_dialog.dart';
import 'package:xdremux/ui/theme/coloros_theme.dart';

void main() {
  Future<void> openDialog(WidgetTester tester, List<bool?> results) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: colorOsTheme(Brightness.dark),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                results.add(
                  await showDialog<bool>(
                    context: context,
                    useSafeArea: false,
                    builder: (_) => const ColorOsConfirmDialog(
                      title: 'Clear output directory?',
                      content: Text(
                        'Converted files in the output directory will be deleted.',
                      ),
                      cancelLabel: 'Cancel',
                      confirmLabel: 'Confirm clear',
                      destructive: true,
                    ),
                  ),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  testWidgets('opaque photo dialogs avoid sampling the native preview', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: ColorOsDialog(
          title: 'Background conversion',
          backgroundColor: Colors.white,
          content: Text('Allow background conversion'),
          actions: Text('Later'),
        ),
      ),
    );
    expect(find.byType(FrostedSurface), findsNothing);
    expect(find.text('Allow background conversion'), findsOneWidget);
    expect(
      tester.widget<Dialog>(find.byType(Dialog)).backgroundColor,
      Colors.white,
    );
  });

  testWidgets(
    'action corners share the dialog inset and cancellation is explicit',
    (tester) async {
      final results = <bool?>[];
      await openDialog(tester, results);
      final surface = tester.getRect(find.byType(SingleChildScrollView));
      final cancel = find.widgetWithText(ColorOsButton, 'Cancel');
      final button = tester.getRect(cancel);
      final shape =
          tester.widget<Dialog>(find.byType(Dialog)).shape
              as RoundedSuperellipseBorder;
      final inner =
          tester
                  .widget<Material>(
                    find.descendant(
                      of: cancel,
                      matching: find.byType(Material),
                    ),
                  )
                  .shape
              as RoundedSuperellipseBorder;
      final outerRadius = shape.borderRadius
          .resolve(TextDirection.ltr)
          .bottomLeft
          .x;
      final innerRadius = inner.borderRadius
          .resolve(TextDirection.ltr)
          .bottomLeft
          .x;
      final confirm = tester.getRect(
        find.ancestor(
          of: find.text('Confirm clear'),
          matching: find.byType(ColorOsButton),
        ),
      );
      expect(button.height, greaterThanOrEqualTo(48));
      expect(button.size, confirm.size);
      expect(button.bottom, confirm.bottom);
      expect(surface.right - confirm.right, outerRadius - innerRadius);
      expect(outerRadius, 38);
      expect(innerRadius, 24);
      expect(button.left - surface.left, outerRadius - innerRadius);
      expect(surface.bottom - button.bottom, outerRadius - innerRadius);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      expect(results, [false]);

      await openDialog(tester, results);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(results, [false, null]);
    },
  );

  testWidgets(
    'large text stacks both actions and the last action is reachable',
    (tester) async {
      tester.view.physicalSize = const Size(320, 360);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final results = <bool?>[];
      await openDialog(tester, results);
      final confirm = find.text('Confirm clear');
      expect(
        tester.getTopLeft(confirm).dy,
        greaterThan(tester.getBottomLeft(find.text('Cancel')).dy),
      );
      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      expect(confirm.hitTestable(), findsOneWidget);
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(results, [true]);
    },
  );

  testWidgets(
    'long reports keep the actions visible on desktop and reachable in a short window',
    (tester) async {
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 820);
      await tester.pumpWidget(
        MaterialApp(
          theme: colorOsTheme(Brightness.light),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  useSafeArea: false,
                  builder: (ctx) => ColorOsDialog.report(
                    title: 'Preflight check',
                    content: SingleChildScrollView(
                      child: Column(
                        children: [
                          for (var i = 0; i < 60; i++) Text('File $i'),
                        ],
                      ),
                    ),
                    actions: ColorOsButtonGroup(
                      children: [
                        ColorOsButton(
                          tone: ColorOsButtonTone.secondary,
                          label: 'Cancel',
                          onPressed: () => Navigator.pop(ctx),
                        ),
                        ColorOsButton(
                          label: 'Continue',
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                  ),
                ),
                child: const Text('Review'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      final action = find.widgetWithText(ColorOsButton, 'Continue');
      final button = tester.getRect(action);
      expect(action.hitTestable(), findsOneWidget);
      await tester.ensureVisible(find.text('File 59'));
      await tester.pumpAndSettle();
      expect(find.text('File 59').hitTestable(), findsOneWidget);
      expect(tester.getRect(action), button);
      tester.view.physicalSize = const Size(448, 280);
      await tester.pumpAndSettle();
      await tester.ensureVisible(action);
      await tester.pumpAndSettle();
      expect(action.hitTestable(), findsOneWidget);
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(find.text('Preflight check'), findsNothing);
    },
  );
}
