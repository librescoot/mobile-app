import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:scooter_core/telemetry.dart';
import 'package:logging/logging.dart';

import '../ble/characteristic_repository.dart';
import '../ble/scooter_reader.dart';

class FirmwareIdentity {
  FirmwareSnapshot get snapshot => FirmwareSnapshot(
        nrfVersion: nrfVersion,
        isLibrescoot: isLibrescoot,
        odometerMeters: odometerMeters,
        supportsHibernateFor: supportsHibernateFor,
        supportsScheduledHibernation: supportsScheduledHibernation,
        supportsApnConfig: supportsApnConfig,
        supportsBondForget: supportsBondForget,
        supportsBatteryKeepActive: supportsBatteryKeepActive,
        supportsAlarmControl: supportsAlarmControl,
        supportsTripCounter: supportsTripCounter,
        supportsTripExpunge: supportsTripExpunge,
      );

  final _log = Logger('ScooterIdentity');

  String? nrfVersion;
  bool? isLibrescoot;
  int? odometerMeters;

  /// Last confirmed system version on this connection. Session seeding clears
  /// it; failed refreshes do not discard a successful read.
  String? imxVersion;

  // librescoot capability flags, probed after each connection.
  // null = unknown / not yet probed.
  bool? supportsHibernateFor;
  bool? supportsScheduledHibernation;
  bool? supportsApnConfig;
  bool? supportsBondForget;
  bool? supportsBatteryKeepActive;
  bool? supportsBatteryIdentity;
  bool? supportsAlarmControl;
  int? alarmCapabilityVersion;
  bool? supportsTripCounter;
  bool? supportsTripExpunge;
  bool? supportsFileTransfer;
  bool? supportsDataBrowser;
  bool? supportsFirmwareUpdates;

  /// Whether the scooter can stage several artifacts and install them on
  /// request (OTA capability version 2). Without it the only route is upload
  /// and install one artifact at a time, so the app must know before it picks
  /// an upload mode.
  bool? supportsStagedUpdates;

  /// Group capabilities come from one complete `cap:ext` answer. The runtime
  /// seeds them from that last confirmed answer until a newer answer replaces
  /// it, so transient connection failures do not hide available features.
  bool? supportsServiceMode;
  bool? supportsNavigation;
  int? navigationCapabilityVersion;
  bool? supportsClockSync;
  bool? supportsUsbMode;
  bool? supportsPhoneKeyManagement;
  bool? supportsKeyAliases;

  /// True when this connection shows a GATT table that cannot be the scooter's
  /// current one, i.e. the phone's cached table predates its firmware.
  bool? bluetoothTableOutOfDate;

  void resetLsCapabilities() {
    supportsHibernateFor = null;
    supportsScheduledHibernation = null;
    supportsApnConfig = null;
    supportsBondForget = null;
    supportsBatteryKeepActive = null;
    supportsBatteryIdentity = null;
    supportsAlarmControl = null;
    alarmCapabilityVersion = null;
    supportsTripCounter = null;
    supportsTripExpunge = null;
    supportsFileTransfer = null;
    supportsDataBrowser = null;
    supportsFirmwareUpdates = null;
    supportsStagedUpdates = null;
    supportsServiceMode = null;
    supportsNavigation = null;
    navigationCapabilityVersion = null;
    supportsClockSync = null;
    supportsUsbMode = null;
    supportsPhoneKeyManagement = null;
    supportsKeyAliases = null;
    bluetoothTableOutOfDate = null;
  }

  bool get supportsTemporaryAlarmDisarm =>
      supportsAlarmControl == true && (alarmCapabilityVersion ?? 0) >= 2;

  bool get supportsRoutePlans =>
      supportsNavigation == true && (navigationCapabilityVersion ?? 0) >= 2;

  void wireOdometer(
    CharacteristicRepository chars, {
    required VoidCallback onUpdate,
    bool Function()? isCurrent,
  }) {
    refreshOdometer(chars, onUpdate: onUpdate, isCurrent: isCurrent);
  }

  void refreshOdometer(
    CharacteristicRepository chars, {
    required VoidCallback onUpdate,
    bool Function()? isCurrent,
  }) {
    unawaited(readOdometerNow(chars, onUpdate: onUpdate, isCurrent: isCurrent));
  }

  /// One odometer read. Completes with the metres read, or null when the read
  /// failed or the connection changed meanwhile.
  Future<int?> readOdometerNow(
    CharacteristicRepository chars, {
    required VoidCallback onUpdate,
    bool Function()? isCurrent,
  }) async {
    final characteristic = chars.odometerCharacteristic;
    if (characteristic == null) return null;

    _log.info('Reading odometer');
    int? result;
    await readOdometer(characteristic, (meters) {
      // A read that starts on one connection can finish after a reconnect;
      // without the guard it would publish stale metres onto the new scooter.
      if (isCurrent?.call() == false) return;
      odometerMeters = meters;
      result = meters;
      onUpdate();
    });
    return result;
  }

  /// Failure or an empty value preserves the last confirmed version.
  Future<void> refreshImxVersion(
    CharacteristicRepository chars, {
    bool Function()? isCurrent,
  }) async {
    if (isCurrent?.call() == false) return;
    final characteristic = chars.imxVersionCharacteristic;
    if (characteristic == null) return;
    await readAnonImxVersion(characteristic, (version) {
      if (isCurrent?.call() == false) return;
      imxVersion = version;
    });
  }

  void wireNrfVersion(
    CharacteristicRepository chars, {
    required VoidCallback onUpdate,
    bool Function()? isCurrent,
  }) {
    final characteristic = chars.nrfVersionCharacteristic;
    if (characteristic == null) return;
    unawaited(_readNrfVersion(
      characteristic,
      onUpdate: onUpdate,
      isCurrent: isCurrent,
    ));
  }

  Future<void> _readNrfVersion(
    BluetoothCharacteristic characteristic, {
    required VoidCallback onUpdate,
    bool Function()? isCurrent,
  }) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      if (isCurrent?.call() == false) return;
      _log.info('Reading nRF version (attempt ${attempt + 1})');
      final answered = await readNrfVersion(characteristic, (version, isLibre) {
        if (isCurrent?.call() == false) return;
        nrfVersion = version;
        isLibrescoot = isLibre;
        onUpdate();
      });
      if (answered || isCurrent?.call() == false) return;
      await Future<void>.delayed(Duration(milliseconds: 250 * (attempt + 1)));
    }
  }
}
