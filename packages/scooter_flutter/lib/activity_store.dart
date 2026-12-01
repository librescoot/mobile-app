import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:scooter_core/activity.dart';
export 'package:scooter_core/activity.dart';

/// Persists the activity log. Appends and clears run in one FIFO queue, so a
/// clear also removes appends that were in flight when it was requested.
/// [logEvent] completes once the event is queued. Platform location is
/// supplied.
class ActivityStore {
  ActivityStore(
      {required this.checkLocationPermission,
      required this.readLocation,
      required this.locationFailed,
      SharedPreferencesAsync? preferences})
      : prefs = preferences ?? SharedPreferencesAsync();
  final Future<bool> Function() checkLocationPermission;
  final Future<LatLng?> Function() readLocation;
  final void Function(Object) locationFailed;
  Future<void> get pendingWrites => _writeQueue;

  SharedPreferencesAsync prefs;
  bool? locationPermission;

  static const String _eventLogsKey = "eventLogs";
  static const String _eventLoggingEnabledKey = "eventLoggingEnabled";

  /// Oldest entries are dropped beyond this, since every append rewrites the
  /// whole list.
  static const int maxEventLogs = 1000;

  static final Logger _log = Logger('ActivityStore');

  Future<void> _writeQueue = Future.value();

  /// Runs [task] after every earlier one. A failed task is logged and does not
  /// stop later ones; the returned future still reports its failure.
  Future<void> _enqueue(Future<void> Function() task) {
    final result = _writeQueue.then((_) => task());
    _writeQueue = result.catchError((Object e, StackTrace stack) {
      _log.warning('Activity log write failed', e, stack);
    });
    return result;
  }

  Future<bool> isEventLoggingEnabled() async {
    return await prefs.getBool(_eventLoggingEnabledKey) ?? true;
  }

  Future<void> setEventLoggingEnabled(bool enabled) async {
    await prefs.setBool(_eventLoggingEnabledKey, enabled);
  }

  Future<void> logEvent({
    required EventType eventType,
    String scooterId = "unknown",
    EventSource? source,
    DateTime? timestamp,
    int? soc1,
    int? soc2,
    LatLng? location,
  }) async {
    _enqueue(() async {
      if (!await isEventLoggingEnabled()) return;
      locationPermission ??= await checkLocationPermission();
      if (locationPermission == true && location == null) {
        try {
          location = await readLocation();
        } catch (e) {
          locationFailed(e);
        }
      }
      // inferring optional parameters
      List<String> logs = await prefs.getStringList(_eventLogsKey) ?? [];
      LogEntry entry = LogEntry(
        timestamp: timestamp ?? DateTime.now(),
        eventType: eventType,
        source: source ?? EventSource.unknown,
        scooterId: scooterId,
        soc1: soc1,
        soc2: soc2,
        location: location,
      );
      logs.add(entry.toJsonString());
      if (logs.length > maxEventLogs) {
        logs.removeRange(0, logs.length - maxEventLogs);
      }
      await prefs.setStringList(_eventLogsKey, logs);
    });
  }

  Future<List<LogEntry>> getEventLogs() async {
    List<String> logs = await prefs.getStringList(_eventLogsKey) ?? [];
    return logs.map((log) => LogEntry.fromJsonString(log)).toList();
  }

  // for debugging only
  Future<void> printEventLogs() async {
    List<String> logs = await prefs.getStringList(_eventLogsKey) ?? [];
    for (var log in logs) {
      LogEntry entry = LogEntry.fromJsonString(log);
      debugPrint(entry.toString());
    }
  }

  Future<void> clearEventLogs() => _enqueue(() => prefs.remove(_eventLogsKey));
}
