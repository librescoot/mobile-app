import 'package:flutter/material.dart';

import '../../domain/scooter_colors.dart';
import 'eclipse_backdrop.dart';
import 'scooter_picture.dart';

/// A still picture of the 3D scooter in front of a circle.
class ScooterCirclePicture extends StatelessWidget {
  const ScooterCirclePicture(
    this.look, {
    super.key,
    required this.height,
    this.backdropDiameter,
    this.backdropColor,
  });

  final ScooterColorSelection look;
  final double height;
  final double? backdropDiameter;

  /// Without one, there is a circle in the dark theme only.
  final Color? backdropColor;

  @override
  Widget build(BuildContext context) {
    final diameter = backdropDiameter ?? height * 1.65;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return SizedBox(
      height: height,
      child: Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          if (dark || backdropColor != null)
            look.paint == null && look.color == 7
                ? EclipseBackdrop(diameter: diameter)
                : Container(
                    width: diameter,
                    height: diameter,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: backdropColor ?? const Color(0xFF3E4549),
                    ),
                  ),
          Image(image: scooterStill(look), height: height, gaplessPlayback: true),
        ],
      ),
    );
  }
}
