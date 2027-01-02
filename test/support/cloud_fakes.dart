import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:unustasis/service/cloud_api.dart';
import 'package:unustasis/service/cloud_auth.dart';
import 'package:unustasis/service/cloud_control.dart';

/// A scooter the way Sunshine reports it.
Map<String, dynamic> sunshineScooter({
  int id = 7,
  String name = 'Waltraud',
  bool online = true,
  String vehicleState = 'stand-by',
  String? powerState = 'running',
  String seatbox = 'closed',
  String blinkers = 'off',
  String? alarmState = 'disarmed',
  DateTime? reportedAt,
  Map<String, bool> controls = const {'unlock': true, 'lock': true, 'open_seatbox': true, 'blinkers': true},
  Map<String, dynamic> more = const {},
}) => {
  'id': id,
  'name': name,
  'online': online,
  'color': 'blue',
  'color_id': 6,
  'ble_mac': 'AA:BB:CC:DD:EE:FF',
  'license_plate': 'abc 123',
  'alarm_state': alarmState,
  'location': {'lat': '52.5', 'lng': '13.4'},
  'batteries': {
    'aux': {'level': 90},
    'cbb': {'level': 80},
  },
  'telemetry': {
    'timestamp': (reportedAt ?? DateTime.utc(2027)).toIso8601String(),
    'vehicle_state': {'state': vehicleState, 'seatbox': seatbox, 'handlebar_lock': 'locked', 'blinkers': blinkers},
    'battery0': {'present': true, 'level': 64},
    'battery1': {'present': false, 'level': 12},
    'power': {'state': powerState},
  },
  'capabilities': {'navigate': true, 'manage': true, 'controls': controls},
  ...more,
};

class MemorySessionStore implements CloudSessionStore {
  MemorySessionStore([this.value]);

  /// Signed in with the access token `first`.
  MemorySessionStore.signedIn({Duration validFor = const Duration(hours: 1)})
    : value = jsonEncode(
        CloudSession(accessToken: 'first', refreshToken: 'refresh-1', expiresAt: DateTime.now().add(validFor)).toJson(),
      );

  String? value;

  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String value) async => this.value = value;
  @override
  Future<void> delete() async => value = null;
}

/// Sunshine as far as the app needs it. [answer] takes the place of everything
/// but the token endpoint, which hands out `second`, `third` and so on.
class FakeSunshine {
  FakeSunshine(this.answer);

  http.Response Function(http.Request request) answer;
  final requests = <http.Request>[];
  final tokenRequests = <http.Request>[];
  http.Response? tokenAnswer;

  late final client = MockClient((request) async {
    if (request.url.path == '/oauth/token') {
      tokenRequests.add(request);
      return tokenAnswer ??
          sunshineAnswer({
            'access_token': ['second', 'third', 'fourth'][tokenRequests.length - 1],
            'refresh_token': 'refresh-${tokenRequests.length + 1}',
            'expires_in': 7200,
          });
    }
    requests.add(request);
    return answer(request);
  });

  CloudControl control(CloudAuth auth) => CloudControl(
    auth: auth,
    api: CloudApi(auth, client: client),
    delay: (_) async {},
  );
}

http.Response sunshineAnswer(Object? json, {int status = 200}) =>
    http.Response(jsonEncode(json), status, headers: {'content-type': 'application/json; charset=utf-8'});

http.Response sunshineError(String code, {int status = 422}) => sunshineAnswer({
  'error': {'code': code, 'message': 'x'},
}, status: status);
