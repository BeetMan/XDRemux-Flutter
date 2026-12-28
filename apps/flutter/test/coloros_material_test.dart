import 'dart:ui' as ui;

// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/ui/material/coloros_shaders.dart';
import 'package:xdremux/ui/material/frosted_surface.dart';
import 'package:xdremux/ui/primitives/coloros_button.dart';
import 'package:xdremux/ui/primitives/coloros_floating_bar.dart';
import 'package:xdremux/ui/primitives/coloros_floating_menu.dart';
import 'package:xdremux/ui/theme/coloros_theme.dart';
import 'package:xdremux/widgets/photo_library.dart';

void main() {
  testWidgets('compact and anchored menus respect the current queue lock', (
    tester,
  ) async {
    for (final floating in [true, false]) {
      var locked = true;
      final selected = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: Scaffold(
            body: ColorOsOverflowButton<String>(
              tooltip: 'Actions',
              floating: floating,
              itemBuilder: () => [
                ColorOsMenuItem(
                  'remove',
                  Icons.delete_outline,
                  'Remove',
                  enabled: !locked,
                ),
              ],
              onSelected: selected.add,
            ),
          ),
        ),
      );
      await tester.tap(find.byTooltip('Actions'));
      await tester.pumpAndSettle();
      expect(find.byType(FrostedSurface), findsOneWidget);
      expect(
        find.byType(BackdropFilter),
        floating ? findsNothing : findsOneWidget,
      );
      if (!floating) {
        final popup = tester.getRect(find.byKey(const Key('coloros-commands')));
        expect(
          popup.top,
          greaterThanOrEqualTo(
            tester.getRect(find.byTooltip('Actions')).bottom,
          ),
        );
        expect(popup.left, greaterThanOrEqualTo(16));
      }
      await tester.tap(find.text('Remove'));
      await tester.pumpAndSettle();
      expect(selected, isEmpty);
      expect(find.text('Remove'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      locked = false;
      await tester.tap(find.byTooltip('Actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove'));
      await tester.pumpAndSettle();
      expect(selected, ['remove']);
      expect(find.text('Remove'), findsNothing);
    }
  });

  testWidgets('the packaged rim and shadow draw in both themes', (
    tester,
  ) async {
    final shaders = ColorOsShaders.instance;
    await tester.runAsync(shaders.warmUp);
    expect(shaders.shadowProgram, isNotNull);
    expect(shaders.rimProgram, isNotNull);
    for (final brightness in Brightness.values) {
      final spec = ColorOsGlassSpec.forPreset(
        ColorOsGlassPreset.floatingPanel,
        brightness == Brightness.dark,
      );
      final shader = shaders.createGlassShader(spec);
      expect(shader != null, ui.ImageFilter.isShaderFilterSupported);
      shader?.dispose();
      await tester.pumpWidget(
        MaterialApp(
          theme: colorOsTheme(brightness),
          home: const Scaffold(
            body: Center(
              child: FrostedSurface(
                preset: ColorOsGlassPreset.dialog,
                child: SizedBox(width: 240, height: 120),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(BackdropFilter), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
    'Android keeps floating rims and shadows without backdrop filters',
    (tester) async {
      for (final brightness in Brightness.values) {
        final theme = colorOsTheme(
          brightness,
        ).copyWith(platform: TargetPlatform.android);
        final spec = ColorOsGlassSpec.forPreset(
          ColorOsGlassPreset.floatingBar,
          brightness == Brightness.dark,
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Builder(
              builder: (context) => Scaffold(
                extendBody: true,
                body: ListView(children: const [SizedBox(height: 2000)]),
                bottomNavigationBar: ColorOsFloatingBottomBar(
                  action: ColorOsButton(
                    label: '添加',
                    onPressed: () => chooseLibrarySource(context),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        void expectSurface(String label) {
          final ancestors = find.ancestor(
            of: find.text(label),
            matching: find.byWidgetPredicate(
              (w) =>
                  w is CustomPaint &&
                  w.painter != null &&
                  w.foregroundPainter != null,
            ),
          );
          expect(ancestors, findsOneWidget);
          expect(
            find.ancestor(
              of: find.text(label),
              matching: find.byWidgetPredicate(
                (w) => w is ColoredBox && w.color == spec.fallbackSurface,
              ),
            ),
            findsWidgets,
          );
          expect(find.byType(BackdropFilter), findsNothing);
        }

        expectSurface('添加');
        final button = tester.state(find.byType(ColorOsButton));
        await tester.fling(find.byType(ListView), const Offset(0, -280), 1400);
        await tester.pumpAndSettle();
        expectSurface('添加');
        expect(tester.state(find.byType(ColorOsButton)), same(button));
        await tester.tap(find.text('添加'));
        await tester.pumpAndSettle();
        expectSurface('从相册选择');
        await tester.tap(find.text('从相册选择'));
        await tester.pumpAndSettle();
        expectSurface('添加');
      }
    },
  );

  testWidgets('only disjoint queue actions share a backdrop', (tester) async {
    var conversions = 0;
    final choices = <LibrarySource?>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: colorOsTheme(
          Brightness.light,
        ).copyWith(platform: TargetPlatform.iOS),
        home: Builder(
          builder: (context) => Scaffold(
            bottomNavigationBar: ColorOsFloatingBottomBar(
              action: ColorOsButton(
                label: '转换',
                onPressed: () => conversions++,
              ),
              save: IconButton(
                onPressed: () {},
                icon: const Icon(Icons.photo_library_outlined),
              ),
              add: SizedBox.square(
                dimension: 56,
                child: FrostedSurface(
                  child: FloatingActionButton(
                    onPressed: () async {
                      choices.add(await chooseLibrarySource(context));
                    },
                    child: const Icon(Icons.add),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final filters = find.byType(BackdropFilter);
    expect(filters, findsNWidgets(3));
    final surfaces = tester.renderObjectList<RenderBackdropFilter>(filters);
    final group = surfaces.first.backdropKey;
    expect(group, isNotNull);
    expect(surfaces.every((surface) => surface.backdropKey == group), isTrue);
    for (var i = 0; i < 2; i++) {
      expect(
        tester.getRect(filters.at(i)).right + 12,
        tester.getRect(filters.at(i + 1)).left,
      );
    }

    await tester.drag(find.text('转换'), const Offset(-110, -100));
    await tester.pumpAndSettle();
    expect(conversions, 0);
    await tester.tap(find.byIcon(Icons.add));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(
      tester
          .widgetList<BackdropFilter>(filters)
          .any((filter) => filter.enabled),
      isFalse,
    );
    await tester.pumpAndSettle();
    final menu = find.ancestor(of: find.text('从相册选择'), matching: filters);
    expect(tester.renderObject<RenderBackdropFilter>(menu).backdropKey, isNull);
    expect(
      tester
          .widgetList<BackdropFilter>(filters)
          .where((filter) => filter.enabled),
      hasLength(1),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(
      tester
          .widgetList<BackdropFilter>(filters)
          .any((filter) => filter.enabled),
      isFalse,
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widgetList<BackdropFilter>(filters)
          .every((filter) => filter.enabled),
      isTrue,
    );
    expect(choices, [null]);
    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    await tester.tap(find.text('从文件选择'));
    await tester.pumpAndSettle();
    expect(choices, [null, LibrarySource.files]);
    await tester.tap(find.text('转换'));
    await tester.pumpAndSettle();
    expect(conversions, 1);
  });

  testWidgets('vertical scroll suspends glass and keeps the same button', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.iOS),
        home: Scaffold(
          extendBody: true,
          body: ListView(children: const [SizedBox(height: 2000)]),
          bottomNavigationBar: ColorOsFloatingBottomBar(
            action: ColorOsButton(label: '全部转换', onPressed: () {}),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final action = find.byType(ColorOsButton);
    final state = tester.state(action);
    bool live() =>
        tester.widget<BackdropFilter>(find.byType(BackdropFilter)).enabled;
    expect(live(), isTrue);
    final finger = await tester.startGesture(
      tester.getCenter(find.byType(ListView)),
    );
    await finger.moveBy(const Offset(0, -200));
    await tester.pump();
    expect(live(), isFalse);
    expect(tester.state(action), same(state));
    await finger.up();
    await tester.pumpAndSettle();
    expect(live(), isTrue);
    expect(tester.state(action), same(state));
  });

  testWidgets(
    'high contrast and reduced motion keep menu actions on solid surfaces',
    (tester) async {
      for (final highContrast in [true, false]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: colorOsTheme(
              Brightness.dark,
            ).copyWith(platform: TargetPlatform.iOS),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                highContrast: highContrast,
                disableAnimations: !highContrast,
              ),
              child: child!,
            ),
            home: Builder(
              builder: (context) => Scaffold(
                bottomNavigationBar: ColorOsFloatingBottomBar(
                  action: ColorOsButton(
                    label: '添加',
                    onPressed: () => chooseLibrarySource(context),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('添加'));
        await tester.pumpAndSettle();
        expect(find.byType(FrostedSurface), findsNWidgets(2));
        expect(find.byType(BackdropFilter), findsNothing);
        expect(find.text('从相册选择').hitTestable(), findsOneWidget);
        await tester.tap(find.text('从相册选择'));
        await tester.pumpAndSettle();
        expect(find.text('添加').hitTestable(), findsOneWidget);
      }
    },
  );
}
