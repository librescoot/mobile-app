import 'package:flutter_background_service_platform_interface/flutter_background_service_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:unustasis/app_variant.dart';
import 'package:unustasis/domain/saved_scooter.dart';
import 'package:unustasis/flutter/blue_plus_mockable.dart';
import 'package:unustasis/scooter_service.dart';

import '../support/persistence_fakes.dart';

class _Ble extends Fake implements FlutterBluePlusMockable {
  @override
  Stream<bool> get isScanning => const Stream.empty();
}

void main() {
  late MemoryPreferences prefs;
  final laterMicros = DateTime.now().add(const Duration(hours: 1)).microsecondsSinceEpoch;

  setUp(() {
    prefs = MemoryPreferences();
    SharedPreferencesAsyncPlatform.instance = prefs;
    FlutterBackgroundServicePlatform.instance = RecordingBackgroundService();
  });

  test('keyless flags round-trip per scooter and default to off', () {
    final untouched = SavedScooter.fromJson('A', {'name': 'Alpha'});
    expect(untouched.autoUnlock, isFalse);
    expect(untouched.hazardLocking, isFalse);
    expect(untouched.openSeatOnUnlock, isFalse);
    expect(untouched.keylessPaused, isFalse);

    final stored = SavedScooter.fromJson('B', {
      'name': 'Beta',
      'autoUnlock': true,
      'hazardLocking': true,
      'openSeatOnUnlock': true,
      'keylessPaused': true,
    });
    expect(stored.autoUnlock, isTrue);
    expect(stored.toJson()['autoUnlock'], isTrue);
    expect(stored.toJson()['hazardLocking'], isTrue);
    expect(stored.toJson()['openSeatOnUnlock'], isTrue);
    expect(stored.keylessPaused, isTrue);
    expect(stored.toJson()['keylessPaused'], isTrue);
  });

  test('pausing keyless targets one scooter and persists through the setter', () async {
    prefs.values['savedScooters'] = '{"A":{"name":"Alpha","autoUnlock":true,"lastPing":1},'
        '"B":{"name":"Beta","autoUnlock":true,"lastPing":$laterMicros}}';
    final service = ScooterService(_Ble(), initializeRuntime: false);
    addTearDown(service.dispose);
    await service.settings.restore();
    await service.store.load();
    expect(service.settingsTargetScooter?.name, 'Beta');

    service.setKeylessPaused(true);
    expect(service.keylessPaused, isTrue);
    expect(service.savedScooters['B']!.keylessPaused, isTrue);
    expect(service.savedScooters['A']!.keylessPaused, isFalse);

    await drainPreferenceWrites();
    expect(prefs.saved['B']['keylessPaused'], isTrue);
    expect(prefs.saved['A'].containsKey('keylessPaused'), isFalse);

    service.setKeylessPaused(false);
    expect(service.keylessPaused, isFalse);
    expect(service.savedScooters['B']!.keylessPaused, isFalse);
  });

  test('migration copies the phone-wide choice onto every scooter once', () async {
    prefs.values['savedScooters'] = '{"A":{"name":"Alpha"},"B":{"name":"Beta"}}';
    prefs.bools['autoUnlock'] = true;
    prefs.bools['openSeatOnUnlock'] = true;
    prefs.bools['hazardLocking'] = false;
    final service = ScooterService(_Ble(), initializeRuntime: false);
    addTearDown(service.dispose);
    await service.settings.restore();
    await service.store.load();

    await service.migrateKeylessSettings();
    expect(service.savedScooters['A']!.autoUnlock, isTrue);
    expect(service.savedScooters['A']!.openSeatOnUnlock, isTrue);
    expect(service.savedScooters['B']!.autoUnlock, isTrue);
    expect(prefs.bools['scooterSettingsMigrated'], isTrue);

    // A later change to the legacy keys must not reach the scooters again.
    service.savedScooters['A']!.autoUnlock = false;
    prefs.bools['autoUnlock'] = true;
    await service.migrateKeylessSettings();
    expect(service.savedScooters['A']!.autoUnlock, isFalse);
  });

  test('settings target the connected scooter, else the most recent one', () async {
    final later = DateTime.now().add(const Duration(hours: 1)).microsecondsSinceEpoch;
    prefs.values['savedScooters'] =
        '{"A":{"name":"Alpha","autoUnlock":true,"lastPing":1},"B":{"name":"Beta","lastPing":$later}}';
    final service = ScooterService(_Ble(), initializeRuntime: false);
    addTearDown(service.dispose);
    await service.settings.restore();
    await service.store.load();

    expect(service.settingsTargetScooter?.name, 'Beta');
    expect(service.autoUnlock, isFalse);
    service.savedScooters['B']!.autoUnlock = true;
    expect(service.autoUnlock, isTrue);
    service.setOpenSeatOnUnlock(true);
    expect(service.savedScooters['B']!.openSeatOnUnlock, isTrue);
    expect(service.savedScooters['A']!.openSeatOnUnlock, isFalse);
  });

  test('with one switch for the app, scooters keep their own settings untouched', () async {
    AppVariant.debugVariant = AppVariant.stasis;
    addTearDown(() => AppVariant.debugVariant = null);
    prefs.values['savedScooters'] = '{"A":{"name":"Alpha","lastPing":1},"B":{"name":"Beta","lastPing":$laterMicros}}';
    prefs.bools['autoUnlock'] = true;
    final service = ScooterService(_Ble(), initializeRuntime: false);
    addTearDown(service.dispose);
    await service.settings.restore();
    await service.store.load();

    await service.migrateKeylessSettings();
    expect(prefs.bools, isNot(contains('scooterSettingsMigrated')));
    expect(service.autoUnlock, isTrue);

    service.setAutoUnlock(false);
    service.setOpenSeatOnUnlock(true);
    service.setHazardLocking(true);
    await drainPreferenceWrites();
    expect(service.autoUnlock, isFalse);
    expect(prefs.bools['autoUnlock'], isFalse);
    expect(prefs.bools['openSeatOnUnlock'], isTrue);
    expect(prefs.bools['hazardLocking'], isTrue);
    for (final scooter in service.savedScooters.values) {
      expect((scooter.autoUnlock, scooter.openSeatOnUnlock, scooter.hazardLocking), (false, false, false));
    }
  });
}
