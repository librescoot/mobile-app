import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

const cloudOrigin = 'https://sunshine.rescoot.org';

/// There is no usable sign-in any more, the rider has to sign in again.
class CloudSignedOutException implements Exception {
  const CloudSignedOutException();
}

class CloudSession {
  const CloudSession({required this.accessToken, required this.refreshToken, required this.expiresAt});

  CloudSession.fromJson(Map<String, dynamic> json)
    : accessToken = json['accessToken'] as String,
      refreshToken = json['refreshToken'] as String,
      expiresAt = DateTime.parse(json['expiresAt'] as String);

  CloudSession.fromTokenResponse(Map<String, dynamic> json, DateTime now)
    : accessToken = json['access_token'] as String,
      refreshToken = json['refresh_token'] as String,
      expiresAt = now.add(Duration(seconds: json['expires_in'] as int));

  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;

  Map<String, dynamic> toJson() => {
    'accessToken': accessToken,
    'refreshToken': refreshToken,
    'expiresAt': expiresAt.toIso8601String(),
  };
}

/// Where the [CloudSession] is kept between app starts.
class CloudSessionStore {
  const CloudSessionStore();

  static const _key = 'cloudSession';
  static const _storage = FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
  );

  Future<String?> read() => _storage.read(key: _key);
  Future<void> write(String value) => _storage.write(key: _key, value: value);
  Future<void> delete() => _storage.delete(key: _key);
}

/// Opens [url] in the browser and returns where it was sent back to.
typedef OpenSignInPage = Future<String> Function(String url, String callbackScheme);

/// Signs in to Sunshine with OAuth and PKCE, and keeps the tokens valid.
class CloudAuth {
  CloudAuth({CloudSessionStore store = const CloudSessionStore(), http.Client? client, OpenSignInPage? openSignInPage})
    : _store = store,
      _client = client ?? http.Client(),
      _openSignInPage =
          openSignInPage ?? ((url, scheme) => FlutterWebAuth2.authenticate(url: url, callbackUrlScheme: scheme));

  // Registered in Sunshine as a public client: there is no secret.
  static const _clientId = 'uiYsNbLumPoWGdln-97VRf9i1GILPkWTKsZkfyXTfMo';
  static const _callbackScheme = 'unustasis';
  static const _redirectUri = '$_callbackScheme://oauth/callback';
  static const _timeout = Duration(seconds: 20);

  final log = Logger('CloudAuth');
  final CloudSessionStore _store;
  final http.Client _client;
  final OpenSignInPage _openSignInPage;
  CloudSession? _session;
  Future<CloudSession>? _refreshing;

  bool get signedIn => _session != null;

  Future<void> restore() async {
    try {
      final stored = await _store.read();
      if (stored != null) _session = CloudSession.fromJson(jsonDecode(stored) as Map<String, dynamic>);
    } catch (e, stack) {
      log.warning('Could not read the stored sign-in', e, stack);
    }
  }

  /// False if the rider closed the page or declined.
  Future<bool> signIn() async {
    final state = randomUrlToken();
    final verifier = randomUrlToken();
    final page = Uri.parse('$cloudOrigin/oauth/authorize').replace(
      queryParameters: {
        'client_id': _clientId,
        'redirect_uri': _redirectUri,
        'response_type': 'code',
        'scope': 'read write scooter_control',
        'state': state,
        'code_challenge': base64UrlEncode(sha256.convert(ascii.encode(verifier)).bytes).replaceAll('=', ''),
        'code_challenge_method': 'S256',
      },
    );
    final Uri answer;
    try {
      answer = Uri.parse(await _openSignInPage('$page', _callbackScheme));
    } on PlatformException catch (e) {
      if (e.code == 'CANCELED') return false;
      rethrow;
    }
    if (answer.queryParameters['state'] != state) throw StateError('The sign-in answer belongs to another request');
    final code = answer.queryParameters['code'];
    if (code == null) return false;
    await _keep(
      await _requestTokens({
        'grant_type': 'authorization_code',
        'code': code,
        'redirect_uri': _redirectUri,
        'code_verifier': verifier,
      }),
    );
    return true;
  }

  Future<void> signOut() async {
    final session = _session;
    await forget();
    if (session == null) return;
    try {
      await _post('revoke', {'token': session.refreshToken});
    } catch (e, stack) {
      log.info('Could not revoke the sign-in', e, stack);
    }
  }

  /// Drops the tokens without telling Sunshine.
  Future<void> forget() async {
    _session = null;
    await _store.delete();
  }

  /// A token to send with a request. [rejected] is one Sunshine no longer took.
  Future<String> accessToken({String? rejected}) async {
    final session = _session;
    if (session == null) throw const CloudSignedOutException();
    final expiresSoon = DateTime.now().isAfter(session.expiresAt.subtract(const Duration(minutes: 1)));
    if (!expiresSoon && session.accessToken != rejected) return session.accessToken;
    // A refresh token works once, so everyone waits for the same refresh.
    return (await (_refreshing ??= _refresh(session).whenComplete(() => _refreshing = null))).accessToken;
  }

  Future<CloudSession> _refresh(CloudSession session) async {
    final refreshed = await _requestTokens({'grant_type': 'refresh_token', 'refresh_token': session.refreshToken});
    // Signed out in the meantime.
    if (!identical(_session, session)) throw const CloudSignedOutException();
    await _keep(refreshed);
    return refreshed;
  }

  Future<void> _keep(CloudSession session) async {
    _session = session;
    await _store.write(jsonEncode(session.toJson()));
  }

  Future<CloudSession> _requestTokens(Map<String, String> grant) async {
    final response = await _post('token', grant);
    if (response.statusCode == 400 || response.statusCode == 401) {
      log.warning('Sunshine refused the sign-in (${response.statusCode})');
      await forget();
      throw const CloudSignedOutException();
    }
    if (response.statusCode != 200) throw http.ClientException('Unexpected answer ${response.statusCode}');
    return CloudSession.fromTokenResponse(jsonDecode(response.body) as Map<String, dynamic>, DateTime.now());
  }

  Future<http.Response> _post(String endpoint, Map<String, String> body) => _client
      .post(
        Uri.parse('$cloudOrigin/oauth/$endpoint'),
        headers: {'Accept': 'application/json'},
        body: {'client_id': _clientId, ...body},
      )
      .timeout(_timeout);
}

final _random = Random.secure();

/// 32 random bytes, made of letters, digits, `-` and `_`.
String randomUrlToken() => base64UrlEncode(List.generate(32, (_) => _random.nextInt(256))).replaceAll('=', '');
