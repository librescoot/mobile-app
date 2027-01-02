import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:unustasis/domain/cloud_scooter.dart';
import 'package:unustasis/domain/license_plate.dart';
import 'package:unustasis/domain/scooter_colors.dart';
import 'package:unustasis/domain/scooter_state.dart';

import '../support/cloud_fakes.dart';

void main() {
  CloudScooter scooter({
    String vehicle = 'stand-by',
    String? power = 'running',
    String? alarm,
    Map<String, bool>? can,
    Map<String, dynamic> more = const {},
  }) => CloudScooter.fromJson(
    sunshineScooter(vehicleState: vehicle, powerState: power, alarmState: alarm, controls: can ?? const {}, more: more),
  );

  test('reads what Sunshine reports', () {
    final read = CloudScooter.fromJson(sunshineScooter(blinkers: 'both'));
    expect(read.bluetoothAddress, 'aa:bb:cc:dd:ee:ff');
    expect(read.state, ScooterState.standby);
    expect((read.seatClosed, read.handlebarsLocked, read.blinkers), (true, true, 'both'));
    // An empty slot has no charge, whatever was last in it.
    expect((read.primarySOC, read.secondarySOC, read.cbbSOC, read.auxSOC), (64, 0, 80, 90));
    expect(read.location, const LatLng(52.5, 13.4));
    expect(read.licensePlate, (top: 'ABC', bottom: '123'));
    expect(read.look?.color, 6);
    expect(read.reportedAt, DateTime.utc(2027));
    expect((read.can(CloudCommand.lock), read.can(CloudCommand.reboot)), (true, false));
  });

  test('gets by with next to nothing', () {
    final read = CloudScooter.fromJson({'id': 1, 'name': null, 'capabilities': null, 'telemetry': null});
    expect((read.name, read.online, read.state, read.seatClosed, read.location), ('', false, null, null, null));
    expect((read.primarySOC, read.look, read.licensePlate, read.canNavigate), (null, null, null, false));
    expect(read.can(CloudCommand.unlock), isFalse);
  });

  test('a sleeping computer outweighs the last vehicle state', () {
    const expected = {
      'running': ScooterState.parked,
      'active': ScooterState.parked,
      'suspending-pending': ScooterState.parked,
      'reboot-imminent': ScooterState.booting,
      'hibernating': ScooterState.hibernating,
      'hibernating-timer': ScooterState.hibernating,
      'hibernating-for': ScooterState.hibernating,
      'hibernating-imminent': ScooterState.hibernatingImminent,
      'hibernating-manual-imminent': ScooterState.hibernatingImminent,
      null: ScooterState.parked,
    };
    for (final MapEntry(key: power, value: state) in expected.entries) {
      expect(
        scooter(vehicle: 'parked', power: power).state,
        state,
        reason: '$power',
      );
    }
  });

  test('offers the alarm action that fits its state, if permitted', () {
    const all = {'arm_alarm': true, 'disarm_alarm': true, 'stop_alarm': true};
    const expected = {
      'armed': CloudCommand.disarmAlarm,
      'delay-armed': CloudCommand.disarmAlarm,
      'disarmed': CloudCommand.armAlarm,
      'seatbox-access': CloudCommand.armAlarm,
      'level-1-triggered': CloudCommand.stopAlarm,
      'level-2-triggered': CloudCommand.stopAlarm,
      'disabled': null,
      null: null,
    };
    for (final MapEntry(key: alarm, value: command) in expected.entries) {
      expect(
        scooter(alarm: alarm, can: all).alarmCommand,
        command,
        reason: '$alarm',
      );
    }
    expect(scooter(alarm: 'armed', can: {'stop_alarm': true}).alarmCommand, isNull);
  });

  test('custom colors survive the way to Sunshine and back', () {
    const paint = ScooterPaint(Color(0xFF12AB34), glossy: true);
    final sent = cloudColorAttributes(const ScooterColorSelection.custom(paint));
    expect(sent, {'color': 'custom', 'custom_color': '#12ab34', 'custom_color_matte': false});
    final read = scooter(
      more: {'color': 'custom', 'color_hex': '#12AB34', 'custom_color_matte': false, 'color_id': null},
    );
    expect(read.look?.paint, paint);
  });

  test('only plates of three and three characters are shown', () {
    expect(licensePlateFrom('123-äbc'), (top: '123', bottom: 'ÄBC'));
    for (final other in [null, '', 'B 1234', 'AB-CD 1234']) {
      expect(licensePlateFrom(other), isNull, reason: '$other');
    }
  });
}
