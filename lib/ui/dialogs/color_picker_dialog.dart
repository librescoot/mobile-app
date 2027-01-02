import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_i18n/flutter_i18n.dart';

import '../../domain/license_plate.dart';
import '../../domain/scooter_colors.dart';
import '../../domain/scooter_state.dart';
import '../widgets/color_mixer.dart';
import '../widgets/scooter_3d/scooter_3d_visual.dart';
import '../widgets/scooter_color_swatch.dart';

/// Picks one of the [colors] or mixes any other, on the 3D scooter itself.
class ColorPickerDialog extends StatefulWidget {
  final ScooterColorSelection initialValue;
  final String scooterName;

  /// The [scooterColors] to choose from. Some names add a limited one.
  final List<int> colors;
  final LicensePlate plate;

  /// How many taps on the scooter add the limited colors too, null for never.
  final int? tapsToUnlock;

  const ColorPickerDialog({
    super.key,
    required this.initialValue,
    required this.scooterName,
    this.colors = const [0, 1, 2, 3, 4, 5, 6],
    this.plate = (top: 'STA', bottom: 'SIS'),
    this.tapsToUnlock,
  });

  @override
  State<ColorPickerDialog> createState() => _ColorPickerDialogState();
}

class _ColorPickerDialogState extends State<ColorPickerDialog> {
  late ScooterColorSelection _selected = widget.initialValue;

  /// The mixed color, kept while looking at others.
  late ScooterPaint? _mixed = widget.initialValue.paint;

  int _taps = 0;

  bool get _unlocked => widget.tapsToUnlock != null && _taps >= widget.tapsToUnlock!;

  Set<int> get _colors => {
    ...widget.colors,
    if (_unlocked || widget.scooterName == magic("Rpyvcfr")) 7,
    if (_unlocked || widget.scooterName == magic("Xbev")) 8,
    if (widget.scooterName == magic("Ubire")) 9,
    if (widget.initialValue.paint == null) widget.initialValue.color,
  };

  void _tap() {
    setState(() => _taps++);
    if (_taps == widget.tapsToUnlock) HapticFeedback.mediumImpact();
  }

  void _mix(ScooterPaint paint) => setState(() {
    _mixed = paint;
    _selected = ScooterColorSelection.custom(paint);
  });

  @override
  Widget build(BuildContext context) {
    final mixing = _selected.paint;
    return Dialog.fullscreen(
      child: Scaffold(
        appBar: AppBar(
          leading: CloseButton(onPressed: () => Navigator.of(context).pop()),
          title: Text(widget.scooterName),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(_selected),
              child: Text(FlutterI18n.translate(context, "stats_rename_save")),
            ),
            const SizedBox(width: 8),
          ],
        ),
        body: SafeArea(
          top: false,
          child: LayoutBuilder(
            builder: (context, space) => Column(
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: GestureDetector(
                      excludeFromSemantics: true,
                      onTap: widget.tapsToUnlock == null ? null : _tap,
                      child: Scooter3DVisual(
                        state: ScooterState.ready,
                        scanning: false,
                        blinkerLeft: false,
                        blinkerRight: false,
                        color: _selected.color,
                        paint: mixing,
                        plate: widget.plate,
                        interactive: true,
                        turntable: true,
                        headlights: false,
                        showcase: true,
                      ),
                    ),
                  ),
                ),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: 480, maxHeight: space.maxHeight * 0.65),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    child: AnimatedSize(
                      duration: const Duration(milliseconds: 250),
                      curve: Curves.easeInOut,
                      alignment: Alignment.topCenter,
                      child: Column(
                        children: [
                          Wrap(
                            alignment: WrapAlignment.center,
                            spacing: 4,
                            runSpacing: 12,
                            children: [for (final color in _colors) _preset(scooterColors[color]!), _custom()],
                          ),
                          if (mixing != null) _mixer(mixing, space.maxHeight * 0.18),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _preset(ScooterColor color) => _option(
    name: color.simpleName,
    paint: color.paint,
    selected: _selected.paint == null && _selected.color == color.value,
    onTap: () => setState(() => _selected = ScooterColorSelection(color.value)),
  );

  Widget _custom() {
    // Mixing starts from the color the scooter has.
    final paint = _mixed ?? scooterColors[_selected.color]!.paint;
    final selected = _selected.paint != null;
    return _option(
      name: "custom",
      paint: paint,
      selected: selected,
      onTap: () => _mix(paint),
      child: Icon(
        Icons.tune,
        color: ThemeData.estimateBrightnessForColor(paint.color) == Brightness.dark ? Colors.white : Colors.black,
      ),
    );
  }

  Widget _option({
    required String name,
    required ScooterPaint paint,
    required bool selected,
    required VoidCallback onTap,
    Widget? child,
  }) => Semantics(
    button: true,
    selected: selected,
    child: InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: SizedBox(
        width: 78,
        child: Column(
          children: [
            ScooterColorSwatch(paint, selected: selected, child: child),
            const SizedBox(height: 4),
            Text(
              FlutterI18n.translate(context, "color_$name"),
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.labelMedium,
            ),
          ],
        ),
      ),
    ),
  );

  Widget _mixer(ScooterPaint paint, double fieldHeight) {
    return Column(
      children: [
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(child: Text(paint.hex.toUpperCase(), style: Theme.of(context).textTheme.titleMedium)),
            SegmentedButton(
              showSelectedIcon: false,
              segments: [
                for (final glossy in [false, true])
                  ButtonSegment(
                    value: glossy,
                    label: Text(FlutterI18n.translate(context, glossy ? "color_glossy" : "color_matte")),
                  ),
              ],
              selected: {paint.glossy},
              onSelectionChanged: (glossy) => _mix(ScooterPaint(paint.color, glossy: glossy.single)),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ColorMixer(
          initialColor: paint.color,
          fieldHeight: fieldHeight,
          onChanged: (color) => _mix(ScooterPaint(color, glossy: _selected.paint!.glossy)),
        ),
      ],
    );
  }

  String magic(String input) {
    return input
        .split('')
        .map((char) {
          if (RegExp(r'[a-z]').hasMatch(char)) {
            return String.fromCharCode(((char.codeUnitAt(0) - 97 + 13) % 26) + 97);
          } else if (RegExp(r'[A-Z]').hasMatch(char)) {
            return String.fromCharCode(((char.codeUnitAt(0) - 65 + 13) % 26) + 65);
          } else {
            return char;
          }
        })
        .join('');
  }
}

Future<ScooterColorSelection?> showColorDialog(
  ScooterColorSelection initialValue,
  String scooterName,
  BuildContext context,
) => showDialog(
  context: context,
  builder: (context) => ColorPickerDialog(initialValue: initialValue, scooterName: scooterName),
);
