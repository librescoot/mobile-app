/// What is on a scooter's license plate: three characters above three.
typedef LicensePlate = ({String top, String bottom});

/// Stands in for the real plate of the scooter with the Bluetooth id [scooterId].
LicensePlate placeholderPlate(String scooterId, {required bool librescoot}) {
  if (librescoot) return (top: 'LBR', bottom: 'SCT');
  final checksum = scooterId.codeUnits.fold(0, (sum, unit) => sum + unit);
  return checksum.isEven ? (top: 'STA', bottom: 'SIS') : (top: 'SCT', bottom: 'ROS');
}

/// The plate with [text] on it, null unless that is three characters and three
/// more, as on a German insurance plate.
LicensePlate? licensePlateFrom(String? text) {
  final characters = (text ?? '').toUpperCase().replaceAll(RegExp(r'[^A-ZÄÖÜ0-9]'), '');
  return characters.length == 6 ? (top: characters.substring(0, 3), bottom: characters.substring(3)) : null;
}
