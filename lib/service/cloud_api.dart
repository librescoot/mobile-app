import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../domain/cloud_scooter.dart';
import '../domain/nav_destination.dart';
import 'cloud_auth.dart';

/// An answer from Sunshine other than success.
class CloudApiException implements Exception {
  const CloudApiException(this.status, this.code);

  final int status;

  /// Sunshine's word for the reason.
  final String? code;

  @override
  String toString() => 'CloudApiException($status, $code)';
}

/// How far Sunshine knows a command got. Anything but the first two is open.
enum CloudReceipt {
  accepted,
  rejected,
  open;

  static CloudReceipt fromJson(Map<String, dynamic> json) => switch (json['status']) {
    'accepted' => accepted,
    'rejected' => rejected,
    _ => open,
  };
}

/// Sunshine's API for account holders, see `docs/api/native-app.md` there.
class CloudApi {
  CloudApi(this._auth, {http.Client? client}) : _client = client ?? http.Client();

  // Sunshine itself waits ten seconds for the scooter.
  static const _timeout = Duration(seconds: 20);

  final CloudAuth _auth;
  final http.Client _client;

  Future<List<CloudScooter>> scooters() async {
    final list = await _request('GET', 'scooters') as List<dynamic>;
    return [for (final json in list) CloudScooter.fromJson(json as Map<String, dynamic>)];
  }

  Future<CloudScooter> scooter(int id) async =>
      CloudScooter.fromJson(await _request('GET', 'scooters/$id') as Map<String, dynamic>);

  Future<void> update(int id, Map<String, Object?> attributes) =>
      _request('PATCH', 'scooters/$id', body: {'scooter': attributes});

  /// Sends a command once. The same [key] finds its receipt.
  Future<CloudReceipt> control(int id, CloudCommand command, Map<String, String> arguments, String key) async =>
      _receipt(
        await _request(
          'POST',
          'scooters/$id/control_requests',
          body: {'operation': command.operation, 'arguments': arguments},
          key: key,
        ),
      );

  Future<CloudReceipt> controlReceipt(int id, String key) async =>
      _receipt(await _request('GET', 'scooters/$id/control_requests/$key'));

  /// Where Sunshine last sent the scooter, null if nowhere.
  Future<NavDestination?> destination(int id) async {
    final json = await _request('GET', 'scooters/$id/destination') as Map<String, dynamic>;
    final latitude = double.tryParse('${json['latitude']}');
    final longitude = double.tryParse('${json['longitude']}');
    if (latitude == null || longitude == null) return null;
    return NavDestination(location: LatLng(latitude, longitude), name: json['address'] as String?);
  }

  /// Sends [destination] once, or ends navigation if it is null.
  Future<CloudReceipt> navigate(int id, NavDestination? destination, String key) async {
    final json = destination == null
        ? await _request('DELETE', 'scooters/$id/destination', key: key)
        : await _request(
            'PUT',
            'scooters/$id/destination',
            key: key,
            body: {
              'latitude': destination.location.latitude,
              'longitude': destination.location.longitude,
              if (destination.name?.isNotEmpty == true) 'address': destination.name,
            },
          );
    // A repeated key answers with the receipt itself.
    return _receipt((json as Map<String, dynamic>)['receipt'] ?? json);
  }

  Future<CloudReceipt> navigationReceipt(int id, String key) async =>
      _receipt(await _request('GET', 'scooters/$id/navigation_receipts/$key'));

  CloudReceipt _receipt(Object? json) => CloudReceipt.fromJson(json as Map<String, dynamic>);

  Future<Object?> _request(String method, String path, {Map<String, Object?>? body, String? key}) async {
    final token = await _auth.accessToken();
    var response = await _send(method, path, token, body, key);
    if (response.statusCode == 401) {
      // Refused before anything else happened, so sending it again is safe.
      response = await _send(method, path, await _auth.accessToken(rejected: token), body, key);
      if (response.statusCode == 401) {
        await _auth.forget();
        throw const CloudSignedOutException();
      }
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw CloudApiException(response.statusCode, _errorCode(response.body));
    }
    return response.body.isEmpty ? null : jsonDecode(response.body);
  }

  String? _errorCode(String body) {
    try {
      return ((jsonDecode(body) as Map<String, dynamic>)['error'] as Map<String, dynamic>)['code'] as String?;
    } catch (_) {
      return null; // not from Sunshine itself, for example a proxy's error page
    }
  }

  Future<http.Response> _send(String method, String path, String token, Map<String, Object?>? body, String? key) async {
    final request = http.Request(method, Uri.parse('$cloudOrigin/api/v1/$path'))
      ..followRedirects = false
      ..headers.addAll({
        'Accept': 'application/json',
        'Authorization': 'Bearer $token',
        if (key != null) 'Idempotency-Key': key,
        if (body != null) 'Content-Type': 'application/json',
      });
    if (body != null) request.body = jsonEncode(body);
    return _client.send(request).then(http.Response.fromStream).timeout(_timeout);
  }
}
