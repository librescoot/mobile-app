import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unustasis/domain/scooter_colors.dart';
import 'package:unustasis/ui/widgets/scooter_surprise.dart';

/// Picks the first of everything.
class _First implements Random {
  @override
  bool nextBool() => false;
  @override
  double nextDouble() => 0;
  @override
  int nextInt(int max) => 0;
}

void main() {
  late ScooterColorSelection shown;
  late List<int?> changes;
  setUp(() => changes = []);

  Future<void> mount(
    WidgetTester tester, {
    ScooterColorSelection look = const ScooterColorSelection(3),
    bool enabled = true,
    int threshold = 42,
  }) =>
      tester.pumpWidget(
        MaterialApp(
          home: ScooterSurprise(
            look: look,
            enabled: enabled,
            random: _First(),
            thresholds: [threshold],
            duration: const Duration(seconds: 2),
            onChanged: changes.add,
            builder: (context, look) {
              shown = look;
              return const ColoredBox(color: Colors.black, child: SizedBox.expand());
            },
          ),
        ),
      );

  double shake(WidgetTester tester) =>
      tester.widget<Transform>(find.byKey(const ValueKey('scooter-shake'))).transform.storage[12];

  Future<void> tap(WidgetTester tester, int times) async {
    for (var i = 0; i < times; i++) {
      await tester.tap(find.byType(ScooterSurprise));
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
  }

  testWidgets('shakes on the way, then wears a limited color for a while', (tester) async {
    await mount(tester);
    await tap(tester, 22);
    expect(shake(tester), 0);
    await tap(tester, 1);
    expect(shake(tester), isNot(0));
    expect(shown, const ScooterColorSelection(3));

    await tap(tester, 19);
    expect(shown, const ScooterColorSelection(7));
    expect(changes, [7]);

    await tester.pump(const Duration(seconds: 2));
    expect(shown, const ScooterColorSelection(3));
    expect(changes, [7, null]);
  });

  testWidgets('never surprises with the color it already has', (tester) async {
    await mount(tester, look: const ScooterColorSelection(7), threshold: 1);
    await tap(tester, 1);
    expect(shown, const ScooterColorSelection(8));
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('ends with a new color or a lost connection', (tester) async {
    await mount(tester, threshold: 1);
    await tap(tester, 1);
    final paint = ScooterColorSelection.custom(ScooterPaint.fromHex('#123456'));
    await mount(tester, look: paint, threshold: 1);
    await tester.pump();
    expect(shown, paint);
    expect(changes, [7, null]);

    await tap(tester, 1);
    await mount(tester, look: paint, enabled: false, threshold: 1);
    await tester.pump();
    expect(shown, paint);
    await tap(tester, 5);
    expect(changes, [7, null, 7, null]);
  });
}
