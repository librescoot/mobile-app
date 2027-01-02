import 'package:scooter_core/scooter_core.dart';
// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:home_widget/home_widget.dart';
import 'package:latlong2/latlong.dart';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import '../background/background_i18n.dart';
import '../background/tasker_bridge.dart';
import '../background/translate_static.dart';
import '../domain/widget_range.dart';

// value cache
bool _connected = false;
bool _widgetIsScanning = false;
DateTime? _lastPing;
String? _lastPingDifference;
String? _iOSlastPingText;
ScooterState? _scooterState;
String? _stateName;
int? _primarySOC;
int? _secondarySOC;
String? _scooterName;
int? _scooterColor;
String? _scooterPaint;
LatLng? _lastLocation;
bool? _seatClosed;
bool? _scooterLocked = true;
String _lockStateName = "";

/// Pre-populates in-memory caches from existing HomeWidget data.
/// Prevents passToWidget() from overwriting good widget data with
/// null/default values from a freshly initialized ScooterService.
Future<void> seedCachesFromWidget() async {
  _connected = await HomeWidget.getWidgetData<bool>('connected') ?? false;
  _primarySOC = await HomeWidget.getWidgetData<int?>('soc1');
  _secondarySOC = await HomeWidget.getWidgetData<int?>('soc2');
  _scooterName = await HomeWidget.getWidgetData<String?>('scooterName');
  _scooterColor = await HomeWidget.getWidgetData<int?>('scooterColor');
  _scooterPaint = await HomeWidget.getWidgetData<String?>('scooterPaint');
  _stateName = await HomeWidget.getWidgetData<String?>('stateName');
  _lockStateName = await HomeWidget.getWidgetData<String?>('lockStateName') ?? '';
  _seatClosed = await HomeWidget.getWidgetData<bool?>('seatClosed');
  _scooterLocked = await HomeWidget.getWidgetData<bool?>('scooterLocked');
  _widgetIsScanning = await HomeWidget.getWidgetData<bool>('scanning') ?? false;
  _lastConnectedScooterId = await HomeWidget.getWidgetData<String?>('lastConnectedScooterId');
  int? lastPingInt = await HomeWidget.getWidgetData<int?>('lastPing');
  if (lastPingInt != null) {
    _lastPing = DateTime.fromMillisecondsSinceEpoch(lastPingInt);
    _lastPingDifference = _lastPing?.calculateTimeDifferenceInShort();
    _iOSlastPingText = getLocalizedTimeDiff(_lastPing);
  }
}

void setupWidget() {
  HomeWidget.setAppGroupId('group.org.librescoot.mobile.unu');
  HomeWidget.registerInteractivityCallback(backgroundCallback);
  setupWidgetTasks();
}

String widgetTaskID = "org.librescoot.mobile.unu.widget_refresh";

/// A widget or notification tap expires shortly after it was made, so a request
/// that failed out of range cannot actuate on a later reconnect.
const Duration pendingWidgetActionTtl = Duration(seconds: 60);
const String pendingWidgetActionIssuedAtKey = "pendingWidgetActionIssuedAt";

/// Name first: a consumer reading between writes must never see an old name
/// with a fresh timestamp.
Future<bool> persistPendingWidgetAction(SharedPreferences prefs, String action) async =>
    await prefs.setString("pendingWidgetActionName", action) &&
    await prefs.setInt(pendingWidgetActionIssuedAtKey, clock.now().millisecondsSinceEpoch) &&
    await prefs.setBool("pendingWidgetAction", true);

bool pendingWidgetActionFresh(SharedPreferences prefs) {
  final issuedAt = prefs.getInt(pendingWidgetActionIssuedAtKey);
  if (issuedAt == null) return false;
  final age = clock.now().millisecondsSinceEpoch - issuedAt;
  return age >= 0 && age <= pendingWidgetActionTtl.inMilliseconds;
}

Future<void> clearPendingWidgetAction() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setBool("pendingWidgetAction", false);
  await prefs.remove("pendingWidgetActionName");
  await setWidgetScanning(false);
}

Future<void> setupWidgetTasks() async {
  Workmanager().initialize(workmanagerCallback);

  await Workmanager().registerPeriodicTask(
    widgetTaskID,
    widgetTaskID,
    existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
    frequency: Duration(minutes: 20),
    initialDelay: Duration(minutes: 1),
  );
}

Future<void> updateWidgetPing() async {
  setWidgetScanning(false);
  setWidgetUnlocking(false);
  HomeWidget.setAppGroupId('group.org.librescoot.mobile.unu');
  if (_lastPing != null) {
    // just use the cached ping
    _lastPingDifference = _lastPing?.calculateTimeDifferenceInShort();
    _iOSlastPingText = getLocalizedTimeDiff(_lastPing);
  } else {
    // get the last ping from widget data
    int? lastPingInt = await HomeWidget.getWidgetData<int?>("lastPing");
    if (lastPingInt != null) {
      _lastPing = DateTime.fromMillisecondsSinceEpoch(lastPingInt);
      _lastPingDifference = _lastPing?.calculateTimeDifferenceInShort();
      _iOSlastPingText = getLocalizedTimeDiff(_lastPing);
    }
  }
  await HomeWidget.saveWidgetData<String?>(
    "lastPingDifference",
    _lastPingDifference,
  );
  await HomeWidget.saveWidgetData<String>(
    "iOSlastPingText",
    _iOSlastPingText,
  );
  await _refreshWidgets(
    qualifiedAndroidName: 'org.librescoot.mobile.unu.HomeWidgetReceiver',
    iOSName: "ScooterWidget",
  );
  return;
}

// Cache for scooter ID
String? _lastConnectedScooterId;

void passToWidget({
  bool connected = false,
  DateTime? lastPing,
  ScooterState? scooterState,
  int? primarySOC,
  int? secondarySOC,
  String? scooterName,
  int? scooterColor,
  String? scooterPaint,
  LatLng? lastLocation,
  bool? seatClosed,
  bool? scooterLocked,
  String? scooterId,
}) async {
  // Don't overwrite widget state while it's showing the scanning/connecting spinner.
  // backgroundCallback sets scanning=true in its own isolate; the service isolate
  // picks this up via seedCachesFromWidget. Without this guard the scooterService
  // listener would immediately overwrite stateName with "Disconnected".
  if (_widgetIsScanning) return;

  // Set app group ID first on iOS (required before any saveWidgetData calls)
  if (Platform.isIOS) {
    await HomeWidget.setAppGroupId('group.org.librescoot.mobile.unu');
  }

  bool updateiOS = primarySOC != _primarySOC ||
      secondarySOC != _secondarySOC ||
      lastPing != _lastPing ||
      scooterName != _scooterName;

  bool updateAndroid = connected != _connected ||
      (scooterState?.isOn) != (_scooterState?.isOn) ||
      (scooterState?.isReadyForSeatOpen) != (_scooterState?.isReadyForSeatOpen) ||
      lastPing?.calculateTimeDifferenceInShort() != _lastPingDifference ||
      getStateNameForWidget(scooterState) != _stateName || //_scooterState || // th is state is ignored in the widget
      primarySOC != _primarySOC ||
      secondarySOC != _secondarySOC ||
      scooterName != _scooterName ||
      scooterColor != _scooterColor ||
      scooterPaint != _scooterPaint ||
      lastLocation != _lastLocation ||
      seatClosed != _seatClosed ||
      scooterLocked != _scooterLocked;

  // update cached values
  _connected = connected;
  _lastPing = lastPing ?? _lastPing;
  _lastPingDifference = lastPing?.calculateTimeDifferenceInShort() ?? _lastPingDifference;
  _iOSlastPingText = getLocalizedTimeDiff(lastPing) ?? _iOSlastPingText;
  _scooterState = scooterState ?? _scooterState;
  _stateName = getStateNameForWidget(scooterState) ?? _stateName;
  _primarySOC = primarySOC ?? _primarySOC;
  _secondarySOC = secondarySOC ?? _secondarySOC;
  _scooterName = scooterName ?? _scooterName;
  if (scooterColor != null) {
    _scooterColor = scooterColor;
    _scooterPaint = scooterPaint;
  }
  _lastLocation = lastLocation ?? _lastLocation;
  _seatClosed = seatClosed ?? _seatClosed;
  _scooterLocked = scooterLocked ?? _scooterLocked;
  _lockStateName = getLocalizedLockStateName(scooterLocked ?? true);

  // Derived from the same cached SOC snapshot as the existing battery rows.
  // Null stays unavailable; never turn missing telemetry into zero range.
  await HomeWidget.saveWidgetData<int?>(
    'estimatedRangeKm',
    estimatedWidgetRangeKm(_primarySOC, _secondarySOC),
  );

  // update widget data storage
  await HomeWidget.saveWidgetData<bool>("connected", _connected);
  if (_scooterState != null) {
    await HomeWidget.saveWidgetData<bool>("locked", !_scooterState!.isOn);
    await HomeWidget.saveWidgetData<bool>("seatOpenable", _scooterState!.isReadyForSeatOpen);
  }
  await HomeWidget.saveWidgetData<String>("stateName", _stateName);
  await HomeWidget.saveWidgetData<int?>("lastPing", _lastPing?.millisecondsSinceEpoch);
  await HomeWidget.saveWidgetData<String?>("lastPingDifference", _lastPingDifference);
  await HomeWidget.saveWidgetData<String>("iOSlastPingText", _iOSlastPingText);
  await HomeWidget.saveWidgetData<int>("soc1", _primarySOC);
  await HomeWidget.saveWidgetData<int?>("soc2", _secondarySOC);
  await HomeWidget.saveWidgetData<String>("scooterName", _scooterName);
  await HomeWidget.saveWidgetData<int>("scooterColor", _scooterColor);
  await HomeWidget.saveWidgetData<String>("scooterPaint", _scooterPaint);
  await HomeWidget.saveWidgetData<bool>("seatClosed", _seatClosed);
  await HomeWidget.saveWidgetData<bool>("scooterLocked", _scooterLocked ?? true);
  await HomeWidget.saveWidgetData<String>("lockStateName", _lockStateName);
  await HomeWidget.saveWidgetData<String>("lastLat", _lastLocation?.latitude.toString() ?? "0.0");
  await HomeWidget.saveWidgetData<String>("lastLon", _lastLocation?.longitude.toString() ?? "0.0");

  // Save scooter ID for iOS native Bluetooth access (widget lock/unlock)
  if (scooterId != null) {
    _lastConnectedScooterId = scooterId;
  }
  if (_lastConnectedScooterId != null) {
    await HomeWidget.saveWidgetData<String>("lastConnectedScooterId", _lastConnectedScooterId);
  }

  // finally, update if necessary
  if (Platform.isAndroid && updateAndroid) {
    // once everything is set, rebuild the widget
    await _refreshWidgets(
      qualifiedAndroidName: 'org.librescoot.mobile.unu.HomeWidgetReceiver',
    );
  } else if (Platform.isIOS && updateiOS) {
    await HomeWidget.setAppGroupId('group.org.librescoot.mobile.unu');
    await HomeWidget.updateWidget(
      iOSName: "ScooterWidget",
    );
  } else {
    // no relevant changes, no need to update
  }
}

String? getStateNameForWidget(ScooterState? state) {
  if (state == ScooterState.linking) {
    return ScooterState.disconnected.getNameStatic();
  } else {
    return state.getNameStatic();
  }
}

Future<void> setWidgetUnlocking(bool unlocking) async {
  await HomeWidget.saveWidgetData<bool>("scanning", unlocking);
  await _refreshWidgets(
    qualifiedAndroidName: 'org.librescoot.mobile.unu.HomeWidgetReceiver',
    iOSName: "ScooterWidget",
  );
}

Future<void> setWidgetScanning(bool scanning) async {
  _widgetIsScanning = scanning;
  await HomeWidget.saveWidgetData<bool>("scanning", scanning);
  if (scanning) {
    // Show "Connecting…" while scanning.
    final stateName = ScooterState.linking.getNameStatic();
    await HomeWidget.saveWidgetData<String>("stateName", stateName);
    _stateName = stateName;
  }
  // When turning scanning OFF, don't touch stateName.
  // The next passToWidget() call from the scooterService listener
  // will write the correct state. This avoids a brief flash of
  // "Disconnected" between the scan ending and the real state arriving.
  await _refreshWidgets(
    qualifiedAndroidName: 'org.librescoot.mobile.unu.HomeWidgetReceiver',
    iOSName: "ScooterWidget",
  );
}

@pragma("vm:entry-point")
FutureOr<void> backgroundCallback(Uri? data) async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  await BackgroundI18n.instance.init();
  await HomeWidget.setAppGroupId('group.org.librescoot.mobile.unu');

  // Determine the action to perform
  String? action;
  // Set only for the Tasker plugin, which is blocking on the result. Widget taps
  // leave it null and nothing is reported back.
  final String? requestId = data?.queryParameters["requestId"];
  // Read from SharedPreferences since this callback runs in a separate isolate
  // where the module-level backgroundScanEnabled variable is not shared.
  final bgScanEnabled = await SharedPreferencesAsync().getBool("backgroundScan") ?? false;

  switch (data?.host) {
    case "scan":
      action = bgScanEnabled ? null : "connect";
    case "lock":
      action = "lock";
    case "unlock":
      action = "unlock";
    case "openseat":
      action = "openseat";
    default:
      print("Unknown command: ${data?.host}");
  }

  if (action == null && requestId != null) {
    // Nothing will run, so answer now rather than let Tasker sit out its timeout.
    await publishActionResult(requestId, taskerResultUnsupportedAction);
    return;
  }

  // Show scanning feedback immediately so the user sees a spinner
  // while the service spins up and connects.
  if (action != null) {
    setWidgetScanning(true);
  }

  try {
    // Always persist the action so the service can pick it up as a
    // fallback.  When Android suspends the service's Dart isolate,
    // invoke() may silently fail; SharedPreferences ensures the action
    // is not lost.
    if (action != null) {
      if (requestId != null) {
        if (!await persistTaskerAction(requestId, action)) {
          throw StateError("Tasker action was not persisted");
        }
      } else {
        final prefs = await SharedPreferences.getInstance();
        // Widget actions retain their compatibility slot; Tasker requests use
        // independent single-key entries and cannot replace this payload.
        await persistPendingWidgetAction(prefs, action);
      }
    }

    final running = await FlutterBackgroundService().isRunning();
    if (!running) {
      final service = FlutterBackgroundService();
      await service.startService();
      // The action will be picked up and executed by onStart() itself.
    } else {
      // Fast path: invoke directly.  _executeAction() will clear the
      // persisted pending action so it won't run twice.
      if (action != null) {
        FlutterBackgroundService().invoke(action, requestId == null ? null : {"requestId": requestId});
      }
    }
  } catch (e) {
    print("Error starting background service: $e");
    // Nothing is going to run this one, so dropping it beats leaving the slot
    // armed: the next service start, hours later with the phone nowhere near
    // the scooter, would replay it long after Tasker stopped waiting. A widget
    // tap is left alone, since anything else there may still be picked up.
    if (requestId != null) {
      final blocked = e.toString().contains("startForegroundService() not allowed");
      await dropAndReport(requestId, blocked ? taskerResultServiceBlocked : taskerResultForError(e));
    }
  }
  await _refreshWidgets(
    qualifiedAndroidName: 'org.librescoot.mobile.unu.HomeWidgetReceiver',
    iOSName: "ScooterWidget",
  );
}

@pragma('vm:entry-point')
void workmanagerCallback() {
  Workmanager().executeTask((task, inputData) async {
    print("Workmanager task executing: $task");
    WidgetsFlutterBinding.ensureInitialized();
    DartPluginRegistrant.ensureInitialized();
    await BackgroundI18n.instance.init();
    if (task == widgetTaskID) {
      await updateWidgetPing();
    } else {
      print("Unknown task: $task");
    }
    // Return true to indicate success to Workmanager.
    return Future.value(true);
  });
}

extension DateTimeExtension on DateTime {
  String? calculateTimeDifferenceInShort() {
    final originalDate = DateTime.now();
    final difference = originalDate.difference(this);

    if (difference.inDays >= 1) {
      return '${difference.inDays}d';
    } else if (difference.inHours >= 1) {
      return '${difference.inHours}h';
    } else {
      return null;
    }
  }
}

Future<void> _refreshWidgets({required String qualifiedAndroidName, String? iOSName}) async {
  await HomeWidget.updateWidget(qualifiedAndroidName: qualifiedAndroidName, iOSName: iOSName);
  if (Platform.isAndroid) {
    await HomeWidget.updateWidget(qualifiedAndroidName: 'org.librescoot.mobile.unu.RangeWidgetReceiver');
  }
}
