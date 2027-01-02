import 'package:scooter_flutter/scooter_flutter.dart' as shared;

import '../domain/saved_scooter.dart';

class ScooterStorage extends shared.ScooterStorage<SavedScooter> {
  /// With [bluetoothOnly] nothing but [scooters] itself knows of scooters that
  /// only the cloud reaches.
  ScooterStorage({this.bluetoothOnly = false})
      : super(
          decode: SavedScooter.fromJson,
          create: SavedScooter.new,
          defaultName: 'Scooter Pro',
        );

  final bool bluetoothOnly;

  /// Counts as the most recent one for as long as it is saved.
  String? preferredId;

  @override
  Map<String, SavedScooter> filterAutoConnect(Map<String, SavedScooter> input) {
    final filtered = super.filterAutoConnect(input);
    if (bluetoothOnly) filtered.removeWhere((_, scooter) => scooter.cloudOnly);
    return filtered;
  }

  @override
  SavedScooter? getMostRecent() {
    final recent = scooters[preferredId] ?? super.getMostRecent();
    return bluetoothOnly && recent?.cloudOnly == true ? null : recent;
  }

  /// The ids are Bluetooth addresses, which a scooter in the cloud alone has not.
  @override
  Future<List<String>> getIds({bool onlyAutoConnect = false}) async =>
      (await super.getIds(onlyAutoConnect: onlyAutoConnect)).where((id) => !SavedScooter.isCloudOnly(id)).toList();
}
