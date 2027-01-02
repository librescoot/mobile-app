import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../domain/cloud_scooter.dart';
import '../domain/license_plate.dart';
import '../domain/nav_destination.dart';
import 'cloud_api.dart';
import 'cloud_auth.dart';

/// Which scooter in Sunshine a saved scooter is.
class CloudLink {
  const CloudLink({required this.id, required this.name, this.plate});

  CloudLink.of(CloudScooter scooter) : this(id: scooter.id, name: scooter.name, plate: scooter.licensePlate);

  CloudLink.fromJson(Map<String, dynamic> json)
    : id = json['id'] as int,
      name = json['name'] as String,
      plate = licensePlateFrom(json['plate'] as String?);

  final int id;
  final String name;
  final LicensePlate? plate;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    if (plate case final plate?) 'plate': plate.top + plate.bottom,
  };

  @override
  bool operator ==(Object other) => other is CloudLink && other.id == id && other.name == name && other.plate == plate;

  @override
  int get hashCode => Object.hash(id, name, plate);
}

/// What became of a command.
sealed class CloudResult {
  const CloudResult();
}

/// The scooter confirmed it.
class CloudAccepted extends CloudResult {
  const CloudAccepted();
}

/// It did not reach the scooter.
class CloudRejected extends CloudResult {
  const CloudRejected(this.reason);

  /// Sunshine's code, or one of the two below.
  final String reason;
  static const noConnection = 'no_connection';
  static const signedOut = 'signed_out';
}

/// It may or may not have reached the scooter.
class CloudUncertain extends CloudResult {
  const CloudUncertain();
}

/// Control through Sunshine: the switch, the sign-in, which scooter is which,
/// what Sunshine reports about the selected one, and commands to it.
///
/// Lives in the foreground only. The background isolate has no part in it.
class CloudControl extends ChangeNotifier {
  CloudControl({CloudAuth? auth, CloudApi? api, Future<void> Function(Duration)? delay})
    : this._(auth ?? CloudAuth(), api, delay ?? Future<void>.delayed);

  CloudControl._(this._auth, CloudApi? api, this._delay) : _api = api ?? CloudApi(_auth);

  static const _enabledKey = 'cloudEnabled';
  static const _unaskedKey = 'cloudUnasked';
  static const _linksKey = 'cloudLinks';
  static const _pollInterval = Duration(seconds: 30);
  static const _freshFor = Duration(seconds: 90);

  final log = Logger('CloudControl');
  final CloudAuth _auth;
  final CloudApi _api;
  final Future<void> Function(Duration) _delay;
  final _preferences = SharedPreferencesAsync();

  bool _enabled = false;
  Set<CloudCommand> _unasked = {};
  Map<String, CloudLink> _links = {};
  String? _followedId;
  bool _inForeground = true;
  bool _loading = false;
  Timer? _poll;
  ({CloudScooter scooter, DateTime at})? _report;
  bool _disposed = false;

  bool get enabled => _enabled;
  bool get signedIn => _auth.signedIn;

  /// The commands the rider does not want to be asked about anymore.
  Set<CloudCommand> get unasked => _unasked;
  CloudLink? linkOf(String? scooterId) => _links[scooterId];

  /// The link of the selected scooter, null while the cloud is not in use.
  CloudLink? get link => _enabled && signedIn ? _links[_followedId] : null;

  /// True while the first report about the selected scooter is on its way.
  bool get connecting => _loading && _report == null;

  /// The selected scooter as last reported.
  CloudScooter? get report => link == null ? null : _report?.scooter;

  /// The selected scooter while Sunshine can reach it.
  CloudScooter? get reachable {
    final report = link == null ? null : _report;
    if (report == null || !report.scooter.online || clock.now().difference(report.at) > _freshFor) return null;
    return report.scooter;
  }

  Future<void> initialize() async {
    final (enabled, unasked, links, _) = await (
      _preferences.getBool(_enabledKey),
      _preferences.getStringList(_unaskedKey),
      _preferences.getString(_linksKey),
      _auth.restore(),
    ).wait;
    if (_disposed) return;
    _enabled = enabled ?? false;
    _unasked = {...CloudCommand.values.where((command) => unasked?.contains(command.operation) ?? false)};
    _links = {
      for (final MapEntry(:key, :value) in (jsonDecode(links ?? '{}') as Map<String, dynamic>).entries)
        key: CloudLink.fromJson(value as Map<String, dynamic>),
    };
    _restartPolling();
  }

  Future<void> setEnabled(bool enabled) async {
    _enabled = enabled;
    _restartPolling();
    await _preferences.setBool(_enabledKey, enabled);
  }

  Future<void> setUnasked(Set<CloudCommand> commands) async {
    _unasked = commands;
    _changed();
    await _preferences.setStringList(_unaskedKey, [for (final command in commands) command.operation]);
  }

  /// False if the rider gave up.
  Future<bool> signIn() async {
    final signedIn = await _auth.signIn();
    _restartPolling();
    return signedIn;
  }

  Future<void> signOut() async {
    final done = _auth.signOut();
    _restartPolling();
    await done;
  }

  /// All scooters of the account.
  Future<List<CloudScooter>> scooters() => _guarded(_api.scooters);

  Future<void> update(int cloudId, Map<String, Object?> attributes) => _guarded(() => _api.update(cloudId, attributes));

  Future<void> linkTo(String scooterId, CloudScooter scooter) =>
      _changeLinks({..._links, scooterId: CloudLink.of(scooter)});

  Future<void> unlink(String scooterId) async {
    if (_links.containsKey(scooterId)) await _changeLinks({..._links}..remove(scooterId));
  }

  Future<void> _changeLinks(Map<String, CloudLink> links) async {
    _links = links;
    _restartPolling();
    await _saveLinks();
  }

  Future<void> _saveLinks() => _preferences.setString(_linksKey, jsonEncode(_links));

  /// Selects the scooter to ask Sunshine about.
  void follow(String? scooterId) {
    if (scooterId == _followedId) return;
    _followedId = scooterId;
    _restartPolling();
  }

  void setInForeground(bool inForeground) {
    if (inForeground == _inForeground) return;
    _inForeground = inForeground;
    _startPolling();
  }

  void _restartPolling() {
    _report = null;
    _startPolling();
    _changed();
  }

  void _startPolling() {
    _poll?.cancel();
    _poll = null;
    if (_disposed || link == null || !_inForeground) return;
    _poll = Timer.periodic(_pollInterval, (_) => unawaited(refresh()));
    unawaited(refresh());
  }

  /// Reads what Sunshine knows. This never wakes the scooter.
  Future<void> refresh() async {
    final link = this.link;
    final scooterId = _followedId;
    if (link == null || scooterId == null) return;
    _loading = true;
    try {
      final scooter = await _guarded(() => _api.scooter(link.id));
      if (_disposed || scooterId != _followedId || this.link?.id != link.id) return;
      _report = (scooter: scooter, at: clock.now());
      final current = CloudLink.of(scooter);
      if (current != link) {
        _links = {..._links, scooterId: current};
        unawaited(_saveLinks());
      }
    } catch (e) {
      log.info('Could not read scooter ${link.id}: $e');
    } finally {
      _loading = false;
      _changed();
    }
  }

  Future<CloudResult> send(CloudLink link, CloudCommand command, {Map<String, String> arguments = const {}}) =>
      _deliver((key) => _api.control(link.id, command, arguments, key), (key) => _api.controlReceipt(link.id, key));

  /// Sends the scooter to [destination], or ends navigation if it is null.
  Future<CloudResult> navigate(CloudLink link, NavDestination? destination) =>
      _deliver((key) => _api.navigate(link.id, destination, key), (key) => _api.navigationReceipt(link.id, key));

  Future<NavDestination?> destination(CloudLink link) => _guarded(() => _api.destination(link.id));

  /// Dispatches once. Whatever happens, it is only ever asked about afterwards.
  Future<CloudResult> _deliver(
    Future<CloudReceipt> Function(String key) dispatch,
    Future<CloudReceipt> Function(String key) receipt,
  ) async {
    try {
      await _guarded(_auth.accessToken);
    } on CloudSignedOutException {
      return const CloudRejected(CloudRejected.signedOut);
    } catch (e) {
      log.info('Could not get ready for a command: $e');
      return const CloudRejected(CloudRejected.noConnection);
    }
    final key = randomUrlToken();
    try {
      final result = _result(await _guarded(() => dispatch(key)));
      if (result != null) return result;
    } on CloudSignedOutException {
      return const CloudRejected(CloudRejected.signedOut);
    } on CloudApiException catch (e) {
      if (e.status < 500 && e.code != 'command_uncertain') return CloudRejected(e.code ?? '${e.status}');
    } on SocketException catch (e) {
      // These all mean that there never was a connection to send it over.
      if (const ['Failed host lookup', 'Connection refused', 'Connection failed'].any(e.message.startsWith)) {
        return const CloudRejected(CloudRejected.noConnection);
      }
    } catch (e) {
      log.info('No clear answer to a command: $e');
    }
    return _settle(() => receipt(key));
  }

  Future<CloudResult> _settle(Future<CloudReceipt> Function() receipt) async {
    var unknownToSunshine = false;
    for (var attempt = 0; attempt < 5; attempt++) {
      await _delay(const Duration(seconds: 2));
      try {
        unknownToSunshine = false;
        final result = _result(await receipt());
        if (result != null) return result;
      } on CloudApiException catch (e) {
        unknownToSunshine = e.status == 404;
      } catch (e) {
        log.info('No receipt yet: $e');
      }
    }
    // Sunshine writes the receipt before it sends anything to the scooter.
    return unknownToSunshine ? const CloudRejected(CloudRejected.noConnection) : const CloudUncertain();
  }

  CloudResult? _result(CloudReceipt receipt) => switch (receipt) {
    CloudReceipt.accepted => _accepted(),
    CloudReceipt.rejected => const CloudRejected('command_rejected'),
    CloudReceipt.open => null,
  };

  CloudAccepted _accepted() {
    unawaited(_refreshSoon());
    return const CloudAccepted();
  }

  /// The scooter reports its new state a moment after confirming a command.
  Future<void> _refreshSoon() async {
    for (final wait in const [Duration(seconds: 2), Duration(seconds: 4)]) {
      await _delay(wait);
      if (_disposed || !_inForeground) return;
      await refresh();
    }
  }

  /// Tells the listeners when a request ended the sign-in.
  Future<T> _guarded<T>(Future<T> Function() request) async {
    try {
      return await request();
    } on CloudSignedOutException {
      _restartPolling();
      rethrow;
    }
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    super.dispose();
  }
}
