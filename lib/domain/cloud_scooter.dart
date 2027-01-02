import 'package:latlong2/latlong.dart';

import 'license_plate.dart';
import 'scooter_colors.dart';
import 'scooter_power_state.dart';
import 'scooter_state.dart';
import 'scooter_vehicle_state.dart';

/// Something the scooter can be asked to do through Sunshine.
enum CloudCommand {
  unlock('unlock', 'controls_unlock'),
  lock('lock', 'controls_lock'),
  openSeat('open_seatbox', 'home_seat_button_closed'),
  blinkers('blinkers', 'controls_blinkers_title', asksFirst: false),
  hibernate('hibernate', 'controls_hibernate'),
  hibernateFor('hibernate_for', 'controls_hibernate'),
  reboot('reboot', 'controls_reboot'),
  locate('locate', 'cloud_command_locate'),
  honk('honk', 'cloud_command_honk'),
  alarm('alarm', 'cloud_command_alarm'),
  armAlarm('arm_alarm', 'cloud_command_alarm_arm', asksFirst: false),
  disarmAlarm('disarm_alarm', 'cloud_command_alarm_disarm'),
  stopAlarm('stop_alarm', 'cloud_command_alarm_stop', asksFirst: false);

  const CloudCommand(this.operation, this.labelKey, {this.asksFirst = true});

  /// Sunshine's name for it.
  final String operation;
  final String labelKey;
  final bool asksFirst;
}

/// A scooter as Sunshine last reported it.
class CloudScooter {
  CloudScooter.fromJson(Map<String, dynamic> json)
    : id = json['id'] as int,
      name = (json['name'] as String?)?.trim() ?? '',
      bluetoothAddress = (json['ble_mac'] as String?)?.toLowerCase(),
      online = json['online'] == true,
      reportedAt = DateTime.tryParse('${_map(json['telemetry'])['timestamp'] ?? json['last_seen_at']}'),
      vehicleState = ScooterVehicleState.fromString(_vehicle(json)['state'] as String?),
      powerState = _powerState(_map(_map(json['telemetry'])['power'])['state'] as String?),
      seatClosed = _equals(_vehicle(json)['seatbox'], 'closed'),
      handlebarsLocked = _equals(_vehicle(json)['handlebar_lock'], 'locked'),
      blinkers = _vehicle(json)['blinkers'] as String?,
      primarySOC = _slotCharge(json, 'battery0'),
      secondarySOC = _slotCharge(json, 'battery1'),
      primaryPresent = _slot(json, 'battery0')['present'] as bool?,
      secondaryPresent = _slot(json, 'battery1')['present'] as bool?,
      cbbSOC = _charge(_map(_map(json['batteries'])['cbb'])['level']),
      auxSOC = _charge(_map(_map(json['batteries'])['aux'])['level']),
      location = _location(_map(json['location'])),
      alarmState = json['alarm_state'] as String?,
      licensePlate = licensePlateFrom(json['license_plate'] as String?),
      look = _look(json),
      canNavigate = _map(json['capabilities'])['navigate'] == true,
      canManage = _map(json['capabilities'])['manage'] == true,
      _controls = _map(json['capabilities'])['controls'] is Map ? _map(_map(json['capabilities'])['controls']) : {};

  final int id;
  final String name;

  /// Lowercase, null where Sunshine does not know it.
  final String? bluetoothAddress;

  /// Whether Sunshine can reach it right now.
  final bool online;
  final DateTime? reportedAt;
  final ScooterVehicleState? vehicleState;
  final ScooterPowerState? powerState;
  final bool? seatClosed;
  final bool? handlebarsLocked;

  /// `off`, `left`, `right` or `both`.
  final String? blinkers;

  /// In percent. An empty slot has zero, as over Bluetooth.
  final int? primarySOC, secondarySOC;
  final bool? primaryPresent, secondaryPresent;
  final int? cbbSOC, auxSOC;

  /// Null without permission to see it.
  final LatLng? location;
  final String? alarmState;
  final LicensePlate? licensePlate;

  /// Null where Sunshine knows no color.
  final ScooterColorSelection? look;
  final bool canNavigate;
  final bool canManage;
  final Map<String, dynamic> _controls;

  /// Whether this account may send [command] and the scooter understands it.
  bool can(CloudCommand command) => _controls[command.operation] == true;

  ScooterState? get state => ScooterState.fromVehicleAndPowerState(vehicleState, powerState);

  /// The one thing to offer for the alarm in its current state.
  CloudCommand? get alarmCommand {
    final command = switch (alarmState) {
      'armed' || 'delay-armed' => CloudCommand.disarmAlarm,
      'disarmed' || 'seatbox-access' => CloudCommand.armAlarm,
      'level-1-triggered' || 'level-2-triggered' => CloudCommand.stopAlarm,
      _ => null,
    };
    return command != null && can(command) ? command : null;
  }
}

/// Sunshine's names for the [scooterColors], by their index.
const cloudColorNames = ['black', 'white', 'pine', 'stone', 'coral', 'red', 'blue', 'eclipse', 'idioteque', 'hover'];

/// [look] as Sunshine takes it for a change.
Map<String, Object?> cloudColorAttributes(ScooterColorSelection look) => switch (look.paint) {
  final paint? => {'color': 'custom', 'custom_color': paint.hex, 'custom_color_matte': !paint.glossy},
  null => {'color': cloudColorNames[look.color]},
};

Map<String, dynamic> _map(Object? value) => value is Map<String, dynamic> ? value : const {};

Map<String, dynamic> _vehicle(Map<String, dynamic> json) => _map(_map(json['telemetry'])['vehicle_state']);

bool? _equals(Object? value, String expected) => value is String && value.isNotEmpty ? value == expected : null;

int? _charge(Object? level) => level is num ? level.toInt() : null;

Map<String, dynamic> _slot(Map<String, dynamic> json, String slot) => _map(_map(json['telemetry'])[slot]);

int? _slotCharge(Map<String, dynamic> json, String slot) {
  final battery = _slot(json, slot);
  return battery['present'] == false ? 0 : _charge(battery['level']);
}

LatLng? _location(Map<String, dynamic> json) => switch ((_number(json['lat']), _number(json['lng']))) {
  (final lat?, final lng?) => LatLng(lat, lng),
  _ => null,
};

double? _number(Object? value) => double.tryParse('$value');

ScooterColorSelection? _look(Map<String, dynamic> json) {
  final hex = json['color_hex'];
  if (json['color'] == 'custom' && hex is String) {
    return ScooterColorSelection.custom(ScooterPaint.fromHex(hex, glossy: json['custom_color_matte'] == false));
  }
  final color = json['color_id'];
  return color is int && scooterColors.containsKey(color) ? ScooterColorSelection(color) : null;
}

/// Sunshine also tells what scheduled a hibernation, which Bluetooth does not.
ScooterPowerState? _powerState(String? state) => switch (state) {
  null => null,
  'active' => ScooterPowerState.running,
  'suspending-pending' => ScooterPowerState.suspending,
  // Like booting, a reboot leaves the scooter's computer unusable.
  'reboot' || 'reboot-imminent' => ScooterPowerState.booting,
  _ when state.startsWith('hibernating-') && state.endsWith('-imminent') => ScooterPowerState.hibernatingImminent,
  'hibernating-imminent' => ScooterPowerState.hibernatingImminent,
  _ when state.startsWith('hibernating-') => ScooterPowerState.hibernating,
  _ => ScooterPowerState.fromString(state),
};
