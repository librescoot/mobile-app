import 'package:flutter/material.dart';

import '../domain/license_plate.dart';
import '../domain/scooter_colors.dart';
import 'dialogs/color_picker_dialog.dart';

/// The colors to choose from. White (1) is an old name for stone (3).
const offeredScooterColors = [0, 2, 3, 4, 5, 6];

const LicensePlate librescootPlate = (top: 'LBR', bottom: 'SCT');

Future<ScooterColorSelection?> pickScooterColor(BuildContext context, ScooterColorSelection look, String name) =>
    showDialog(
      context: context,
      builder: (context) => ColorPickerDialog(
        initialValue: look,
        scooterName: name,
        colors: offeredScooterColors,
        plate: librescootPlate,
        tapsToUnlock: 23,
      ),
    );
