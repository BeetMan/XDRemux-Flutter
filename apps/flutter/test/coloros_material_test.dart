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
import 'package:xdremux/ui/theme/coloros_theme.dart';
import 'package:xdremux/widgets/photo_library.dart';

void main() {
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

  testWidgets('only disjoint queue actions share a backdrop', (tester) async {
    var conversions = 0;
    final choices = <LibrarySource?>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: colorOsTheme(Brightness.light),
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
    await tester.pumpAndSettle();
    final menu = find.ancestor(of: find.text('从相册选择'), matching: filters);
    expect(tester.renderObject<RenderBackdropFilter>(menu).backdropKey, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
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

  testWidgets(
    'high contrast and reduced motion keep menu actions on solid surfaces',
    (tester) async {
      for (final highContrast in [true, false]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: colorOsTheme(Brightness.dark),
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
