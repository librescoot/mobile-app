import 'package:easy_dynamic_theme/easy_dynamic_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_i18n/flutter_i18n.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unustasis/domain/scooter_colors.dart';
import 'package:unustasis/ui/scooter_look.dart';
import 'package:unustasis/ui/widgets/scooter_3d/scooter_3d_visual.dart';

import '../support/inline_asset_bundle.dart';

void main() {
  ScooterColorSelection? picked;
  setUp(() => picked = null);

  Future<void> open(
    WidgetTester tester, {
    ScooterColorSelection look = const ScooterColorSelection(0),
    String name = 'Scooter Pro',
  }) async {
    tester.view.physicalSize = const Size(412, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      EasyDynamicThemeWidget(
        key: UniqueKey(),
        initialThemeMode: ThemeMode.light,
        child: MaterialApp(
          localizationsDelegates: [
            FlutterI18nDelegate(
              translationLoader: InlineFileTranslationLoader(
                basePath: 'assets/i18n',
                fallbackFile: 'en',
                forcedLocale: const Locale('en'),
              ),
            ),
          ],
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => picked = await pickScooterColor(context, look, name),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  Scooter3DVisual scooter(WidgetTester tester) => tester.widget(find.byType(Scooter3DVisual));

  testWidgets('offers the factory colors and shows them on the scooter', (tester) async {
    await open(tester, look: const ScooterColorSelection(2));
    for (final name in ['Matte Black', 'Matte Pine', 'Matte Stone', 'Matte Coral', 'Glossy Red', 'Glossy Blue']) {
      expect(find.text(name), findsOneWidget);
    }
    expect(find.text('Silver Eclipse'), findsNothing);
    expect(scooter(tester).color, 2);
    expect(scooter(tester).plate, librescootPlate);

    await tester.tap(find.text('Glossy Blue'));
    await tester.pump();
    expect(scooter(tester).color, 6);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(picked, const ScooterColorSelection(6));
  });

  testWidgets('mixes any color, matte or glossy', (tester) async {
    await open(tester, look: const ScooterColorSelection(6));
    await tester.tap(find.text('Custom'));
    await tester.pumpAndSettle();
    expect(scooter(tester).paint, scooterColors[6]!.paint);

    await tester.tap(find.text('Matte'));
    await tester.drag(find.byType(Slider), const Offset(-120, 0));
    await tester.pumpAndSettle();
    final paint = scooter(tester).paint!;
    expect(paint.glossy, isFalse);
    expect(paint.hex, isNot(scooterColors[6]!.paint.hex));
    expect(find.text(paint.hex.toUpperCase()), findsOneWidget);

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(picked, ScooterColorSelection.custom(paint));
  });

  testWidgets('limited colors come with a name or many taps on the scooter', (tester) async {
    await open(tester, name: 'Eclipse');
    expect(find.text('Silver Eclipse'), findsOneWidget);
    expect(find.text('Idioteque'), findsNothing);

    await open(tester);
    for (var tap = 0; tap < 22; tap++) {
      await tester.tap(find.byType(Scooter3DVisual));
    }
    await tester.pump();
    expect(find.text('Silver Eclipse'), findsNothing);
    await tester.tap(find.byType(Scooter3DVisual));
    await tester.pump();
    expect(find.text('Silver Eclipse'), findsOneWidget);
    expect(find.text('Idioteque'), findsOneWidget);
    expect(find.text('Hover'), findsNothing);
  });
}
