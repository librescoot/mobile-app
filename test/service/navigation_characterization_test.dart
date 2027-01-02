import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:shared_preferences_platform_interface/types.dart';
import 'package:unustasis/app_variant.dart';
import 'package:unustasis/domain/nav_destination.dart';
import 'package:unustasis/domain/saved_scooter.dart';
import 'package:unustasis/geo_helper.dart';
import 'package:unustasis/infrastructure/characteristic_repository.dart';
import 'package:unustasis/service/ble_commands.dart';
import 'package:unustasis/service/online_places.dart';

import '../support/command_transport_fakes.dart';

final class _Preferences extends SharedPreferencesAsyncPlatform {
  final names = <String, String>{};
  final reads = <String>[];
  bool? consent;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('${invocation.memberName}');

  @override
  Future<String?> getString(String key, SharedPreferencesOptions options) async {
    reads.add(key);
    return names[key];
  }

  @override
  Future<bool?> getBool(String key, SharedPreferencesOptions options) async {
    reads.add(key);
    return consent;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Preferences prefs;
  setUp(() {
    prefs = _Preferences();
    SharedPreferencesAsyncPlatform.instance = prefs;
  });

  test('cached name precedes consent and uses six-decimal key', () async {
    prefs.consent = false;
    prefs.names['address_1.123457_2.000000'] = 'My Home';
    final destination = NavDestination(location: const LatLng(1.1234567, 2));
    expect(await destination.ensureNamed(), same(destination));
    expect(destination.name, 'My Home');
    expect(destination.type, SpecialDestinationType.home);
    expect(prefs.reads, ['address_1.123457_2.000000']);
  });

  test('denied consent uses coordinates without reverse geocoding', () async {
    prefs.consent = false;
    final destination = NavDestination(location: const LatLng(1, 2));
    await destination.ensureNamed();
    expect(destination.name, '1.0, 2.0');
    expect(destination.type, isNull);
    expect(prefs.reads, ['address_1.000000_2.000000', 'osmConsent']);
  });

  for (final variant in [AppVariant.librescoot, AppVariant.stasis]) {
    test('without an answer, ${variant.id} looks places up only if it does so by default', () async {
      AppVariant.debugVariant = variant;
      addTearDown(() => AppVariant.debugVariant = null);
      expect(await onlinePlacesAllowed(), variant == AppVariant.stasis);
      expect(await onlineSearchAllowed(), variant == AppVariant.stasis);
      prefs.consent = false;
      expect(await onlinePlacesAllowed(), isFalse);
      prefs.consent = true;
      expect(await onlinePlacesAllowed(), isTrue);
      expect(await onlineSearchAllowed(), isTrue);
    });
  }

  test('denied consent does not send saved scooter coordinates to Nominatim', () async {
    prefs.consent = false;
    final scooter = SavedScooter(id: 'A', lastLocation: const LatLng(1, 2));
    expect(await GeoHelper.getScooterAddress(scooter), isNull);
    expect(prefs.reads, ['osmConsent']);
  });

  test('sanitization and name inference', () {
    expect(GeoHelper.sanitizeName('Büro: Äß é 東京'), 'Buero Aess e ');
    expect(NavDestination(location: const LatLng(1, 2), name: 'home office').type,
        SpecialDestinationType.home);
    expect(NavDestination(location: const LatLng(1, 2), name: '').type, isNull);
    expect(() => NavDestination.fromJson({'latitude': 1, 'longitude': 2, 'type': 'unknown'}), throwsStateError);
  });

  test('favorite wire decoding retains permissive parsing and app inference', () async {
    final device = TransportTestDevice();
    final wire = TransportTestCharacteristic();
    final repo = CharacteristicRepository(device)
      ..extendedCommandCharacteristic = wire
      ..extendedResponseCharacteristic = wire;
    wire.onWrite = (_) async {
      wire.reply('nav:fav:count:3');
      wire.reply('nav:fav:bad:no,coordinates');
      wire.reply('nav:fav:7:1,2,My Home');
      wire.reply('nav:fav:8:3,4,Office, rear');
      wire.reply('nav:fav:9:5,6,');

    };
    final favorites = await listFavDestinationsCommand(device, repo);
    expect(favorites.map((d) => d.name), ['My Home', 'Office, rear', null]);
    expect(favorites.map((d) => d.type), [SpecialDestinationType.home, SpecialDestinationType.work, null]);
    expect(wire.writes.single.command, 'nav:fav:list');
    expect(wire.listeners, 0);
  });

}
