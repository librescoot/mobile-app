import 'app_variant.dart';
import 'package:scooter_flutter/scooter_runtime.dart';
import 'package:scooter_core/companion.dart';
import 'package:wearable_bridge/wearable_bridge.dart';
import 'domain/widget_range.dart';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import 'package:scooter_flutter/update_controller.dart';
import 'package:scooter_flutter/file_transfer_controller.dart';
import 'service/update_release_provider.dart';
import 'package:scooter_core/scooter_core.dart';
import 'package:scooter_flutter/scooter_session.dart';
import 'package:scooter_flutter/scooter_telemetry.dart';
import 'dart:async';
import 'package:scooter_flutter/navigation_runtime.dart';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:home_widget/home_widget.dart';
import 'package:latlong2/latlong.dart';
import 'package:logging/logging.dart';
import 'package:scooter_flutter/scooter_actions.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../background/widget_handler.dart';
import '../domain/cloud_scooter.dart';
import '../domain/statistics_helper.dart';
import 'package:scooter_core/scooter_battery.dart';
import '../domain/scooter_candidate.dart';
import '../domain/nav_destination.dart';
import '../domain/saved_scooter.dart';
import '../domain/scooter_colors.dart';
import '../flutter/blue_plus_mockable.dart';
import '../infrastructure/characteristic_repository.dart';
import '../service/cloud_control.dart';
import '../service/location_polling.dart' as location;
import '../state/scooter_identity.dart';
import '../service/scooter_storage.dart';
import '../service/ble_commands.dart' as commands;
import '../service/demo_scooter_actions.dart';
import '../service/demo_navigation_runtime.dart';
import '../service/ble_scanner.dart';
import '../service/user_settings.dart';
import '../service/activity_recorder.dart';

export 'package:scooter_flutter/scooter_actions.dart'
    show ActionPollingTimer, keylessCooldownSeconds, handlebarCheckSeconds, wakeAndUnlockTimeout;

typedef WidgetActionDispatch = ExplicitActionDispatch;

const connectionPausedPreferenceKey = 'connectionPaused';

/// The selected scooter as the app shows it, see [ScooterService.shown].
typedef ShownScooter = ({
  bool reachable,
  ScooterState? state,
  ScooterVehicleState? vehicleState,
  ScooterPowerState? powerState,
  bool? seatClosed,
  bool? handlebarsLocked,
  ({bool left, bool right}) blinkers,
});

class ScooterService with ChangeNotifier, WidgetsBindingObserver {
  final log = Logger('ScooterService');
  final _variant = AppVariant.current;
  WearableBridge? _companion;
  bool _companionBusy = false;

  // Composed modules
  final ScooterStorage store;
  final BluetoothDevice Function(String) _deviceFromId;
  late final ScooterSession _session;
  final Future<LatLng?> Function() _readLocation;
  final bool _runtimeInitialized;
  late final ScooterRuntime<SavedScooter> runtime;
  Future<void> get runtimeReady => _runtimeInitialized ? runtime.initialize() : Future.value();
  late final BleScanner scanner;
  late final UserSettings settings;

  // Observable state
  late final ScooterTelemetry _telemetry;
  BatteryState get battery => _telemetry.battery;
  VehicleStatus get vehicle => _telemetry.vehicle;
  final ScooterIdentity identity = ScooterIdentity();

  Map<String, SavedScooter>? _demoScooters;
  Map<String, SavedScooter> get savedScooters => _demoScooters ?? store.scooters;
  set savedScooters(Map<String, SavedScooter> value) {
    if (_demoScooters != null) {
      _demoScooters = value;
    } else {
      store.scooters = value;
    }
  }

  bool get demoMode => _demoScooters != null;
  String? get mostRecentSavedScooterId => store.getMostRecent()?.id;

  // The shared session owns the link; this is a view of it for tests and demo.
  BluetoothDevice? get myScooter => _session.device;
  set myScooter(BluetoothDevice? value) => _session.device = value;
  String? get currentScooterId => _session.device?.remoteId.toString();
  Object? get connectionToken => _session.currentConnection?.isCurrent == true ? _session.currentConnection : null;
  String? get selectedScooterId => _session.manualTargetId ?? currentScooterId ?? mostRecentSavedScooterId;
  void disconnectAndClearDevice() => _session.disconnectAndClearDevice();
  bool get alarmAvailable => demoMode || _telemetry.alarmAvailable;
  bool get otaAvailable => connected && !demoMode && _telemetry.otaAvailable;
  String? get connectingScooterId => _session.connectingScooterId;
  late final UpdateController updateController;
  late final FileTransferController fileTransfers;
  String? updateTargetName;
  late final NavigationRuntime _liveNavigation;
  DemoNavigationRuntime? _demoNavigation;
  NavigationRuntime get navigation => _demoNavigation ?? _liveNavigation;
  late final ScooterActions _liveActions;
  DemoScooterActions? _demoActions;
  ScooterActions get actions => _demoActions ?? _liveActions;
  TripCounterSnapshot? _demoTripCounter;
  TripExpunge? _demoTripExpunge;
  int? _demoAutoUnlockThreshold;
  static const _demoWakeSources = AlarmWakeSources(
    hibernating: false,
    motionWouldWake: true,
    wakeTimerArmed: false,
    brakeWouldWake: true,
    bleWouldWake: true,
    lowCbbWouldWake: true,
    wakeTimerDuration: null,
  );
  final _actionWarnings = StreamController<HandlebarWarning>.broadcast(sync: true);
  Stream<HandlebarWarning> get actionWarnings => _actionWarnings.stream;
  bool get autoUnlockCoolingDown => actions.coolingDown;

  /// In-range scooters with auto-unlock enabled, the connected one included.
  /// Refreshed from a throttled scan on the keyless poll cycle; null until a
  /// scan has answered, which counts as ambiguous.
  int? _autoUnlockScootersInRange;
  Set<String> _scootersInRange = const {};
  bool _scooterPresenceKnown = false;
  String? _autoConnectPriorityId;
  bool _presenceScanRunning = false;
  Set<String> get scootersInRange => _scootersInRange;
  bool get scooterPresenceKnown => _scooterPresenceKnown;
  String? get autoConnectPriorityId => _autoConnectPriorityId;
  DateTime? _autoUnlockAmbiguityDueAt;
  bool _ambiguityScanRunning = false;
  static const int _autoUnlockAmbiguityTtlSeconds = 60;
  static const int _autoUnlockAmbiguityRetrySeconds = 10;
  static const _keylessSettingsMigratedKey = 'scooterSettingsMigrated';
  Future<Map<String, String?>> readInstalledVersions() => actions.readInstalledVersions();

  late ActionPollingTimer rssiTimer;
  late bool isInBackgroundService;
  final FlutterBluePlusMockable flutterBluePlus;
  bool _automaticActionsAllowed;
  bool _connectionsPaused;
  bool get connectionsPaused => _connectionsPaused;

  /// Set while the proximity countdown runs. The button fills for that window.
  DateTime? _keylessPendingSince;

  // True once biometrics passed or when they are disabled; set by home_screen.
  bool get optionalAuth => settings.optionalAuth;
  set optionalAuth(bool value) => settings.optionalAuth = value;

  void _telemetryChanged() => notifyListeners();
  void _sessionTargetChanged() => notifyListeners();

  void ping() => _pingScooter(myScooter?.remoteId.toString());

  void _pingScooter(String? scooterId) {
    try {
      savedScooters[scooterId]!.lastPing = DateTime.now();
      lastPing = DateTime.now();
      notifyListeners();
    } catch (e, stack) {
      log.severe("Couldn't save ping", e, stack);
    }
  }

  // On initialization...
  /// Set [initializeRuntime] to false for manually driven tests: settings and
  /// scanner remain available, but cache restore, observers and timers do not run.
  /// In that mode [rssiTimer] is not initialized.
  ScooterService(
    this.flutterBluePlus, {
    this.isInBackgroundService = false,
    ScooterStorage? storage,
    BluetoothDevice Function(String)? deviceFromId,
    CharacteristicRepository Function(BluetoothDevice)? repositoryFactory,
    Future<LatLng?> Function()? pollLocation,
    bool initializeRuntime = true,
    bool allowAutomaticActions = true,
    bool connectionsPaused = false,
    Duration Function()? manualTargetElapsed,
  })  : store = storage ?? ScooterStorage(bluetoothOnly: isInBackgroundService),
        _deviceFromId = deviceFromId ?? BluetoothDevice.fromId,
        _readLocation = pollLocation ?? location.pollLocation,
        _runtimeInitialized = initializeRuntime,
        _automaticActionsAllowed = allowAutomaticActions,
        _connectionsPaused = connectionsPaused {
    settings = UserSettings(isInBackgroundService: isInBackgroundService);
    scanner = BleScanner(flutterBluePlus);
    _telemetry = ScooterTelemetry(effects: _ServiceTelemetryEffects(this), identity: identity);
    _session = ScooterSession(
      flutterBluePlus: flutterBluePlus,
      deviceFromId: _deviceFromId,
      repositoryFactory: repositoryFactory,
      effects: _ServiceSessionEffects(this),
      onChanged: notifyListeners,
      findEligibleScooter: () => findEligibleScooter(),
      isScanning: () => scanning,
      onStart: _removeSplashScreen,
    );
    updateController = UpdateController(
        session: _session,
        provider: AppUpdateReleaseProvider(),
        channel: 'stable',
        supportsFirmware: () => identity.supportsFirmwareUpdates != false,
        supportsStagedUploads: () => identity.supportsStagedUpdates == true,
        cacheDirectory: () async => Directory('${(await getApplicationSupportDirectory()).path}/ota'),
        onTargetCaptured: (id) => updateTargetName = savedScooters[id]?.name ?? id);
    fileTransfers = FileTransferController(
      cacheDirectory: () async => Directory('${(await getApplicationCacheDirectory()).path}/ble-files'),
      supportsFirmware: () => identity.supportsFileTransfer == true,
      supportsDataBrowser: () => identity.supportsDataBrowser == true,
    )..addListener(notifyListeners);
    _liveActions = ScooterActions(
        session: _session,
        telemetry: _telemetry,
        settings: () => ActionSettings(
            openSeatOnUnlock: openSeatOnUnlock,
            hazardLocking: hazardLocking,
            warnOfUnlockedHandlebars: settings.warnOfUnlockedHandlebars,
            autoUnlock: _automaticActionsAllowed && autoUnlock,
            autoUnlockPaused: keylessPaused,
            autoUnlockThreshold: settings.autoUnlockThreshold,
            optionalAuth: settings.optionalAuth,
            autoUnlockAmbiguous: _autoUnlockAmbiguous),
        location: () => lastLocation == null ? null : ActionLocation(lastLocation!.latitude, lastLocation!.longitude),
        effects: _ServiceActionEffects(this));
    final navigationPreferences = SharedPreferencesAsync();
    _liveNavigation = NavigationRuntime(
      loadPending: () => navigationPreferences.getString('pendingNavigation'),
      savePending: (json) async {
        if (json == null) {
          await navigationPreferences.remove('pendingNavigation');
        } else {
          await navigationPreferences.setString('pendingNavigation', json);
        }
      },
      decodeDestination: NavDestination.fromJson,
      changed: notifyListeners,
      failed: (error, stack) => log.warning('Pending navigation dispatch failed', error, stack),
      dispatched: (scooterId, destination, via) => logNavigationEvent(scooterId, destination, via,
          favorites: savedScooters[scooterId]?.cachedDestinations ?? const <NavDestination>[]),
    );
    runtime = ScooterRuntime<SavedScooter>(
        session: _session,
        telemetry: _telemetry,
        actions: _liveActions,
        navigation: _liveNavigation,
        settings: settings,
        store: store,
        idOf: (scooter) => scooter.id,
        cacheOf: _cachedTelemetry,
        presentCache: _presentCachedScooter,
        changed: notifyListeners,
        savedChanged: () => updateBackgroundService({"updateSavedScooters": true}),
        manualTargetHeartbeat: (target) => updateBackgroundService({"manualConnectionTarget": target}),
        scanningChanged: (value) => scanning = value,
        isScanning: () => scanning,
        readLocation: _readLocation,
        saveLocation: (id, position) => savedScooters[id]?.lastLocation = position,
        publishDisconnected: () => state = ScooterState.disconnected,
        automaticConnectionAllowed: () => _connectsByItself,
        manualTargetElapsed: manualTargetElapsed,
        deviceFromId: _deviceFromId);
    if (!_runtimeInitialized) return;
    runtime.initialize().then((_) => unawaited(migrateKeylessSettings()));
    if (!isInBackgroundService) WidgetsBinding.instance.addObserver(this);
    rssiTimer = _liveActions.rssiTimer;
    if (_variant.watchCompanion && (Platform.isAndroid || Platform.isIOS)) {
      _companion = WearableBridge(_executeCompanion);
      addListener(_scheduleCompanionSnapshot);
      _scheduleCompanionSnapshot();
    }
  }

  Future<String> _executeCompanion(Map<String, dynamic> json) async {
    if (_companionBusy) return 'busy';
    _companionBusy = true;
    try {
      final request = CompanionRequest.fromJson(json);
      if (!request.validAt(DateTime.now().millisecondsSinceEpoch)) return 'expired';
      if (demoMode || !connected || currentScooterId != request.scooterId) return 'unavailable';
      if (!optionalAuth && request.action != 'refresh') return 'phoneAuthRequired';
      return await _liveActions.executeCompanion(request);
    } on FormatException {
      return 'invalid';
    } catch (_) {
      return 'unavailable';
    } finally {
      _companionBusy = false;
      _scheduleCompanionSnapshot();
    }
  }

  void _scheduleCompanionSnapshot() {
    _companion?.scheduleSnapshot(() {
      if (demoMode) return null;
      final id = currentScooterId ?? selectedScooterId;
      if (id == null) return null;
      final wireState = switch (vehicle.vehicleState) {
        ScooterVehicleState.standby => 'stand-by',
        ScooterVehicleState.parked => 'parked',
        ScooterVehicleState.ready => 'ready-to-drive',
        ScooterVehicleState.off => 'off',
        ScooterVehicleState.shuttingDown => 'shutting-down',
        ScooterVehicleState.updating => 'updating',
        _ => 'unknown',
      };
      return {
        'version': 1,
        'scooterId': id,
        'name': identity.name ?? 'Scooter',
        'state': wireState,
        'connected': connected,
        'battery1': battery.primarySOC,
        'battery2': battery.secondarySOC,
        'rangeKm': estimatedWidgetRangeKm(battery.primarySOC, battery.secondarySOC),
        'seatClosed': vehicle.seatClosed,
        'updatedAt': identity.lastPing?.millisecondsSinceEpoch,
        'latitude': identity.lastLocation?.latitude,
        'longitude': identity.lastLocation?.longitude,
      };
    });
  }

  void _removeSplashScreen() => Future.delayed(const Duration(milliseconds: 1500), FlutterNativeSplash.remove);

  Future<SavedScooter?> getMostRecentScooter() => runtime.getMostRecentScooter();

  // --- Activity log readings ------------------------------------------------

  /// Scooter readings logged with a lock or unlock, for the yearly recap.
  /// Reading starts right away so the values belong to the event. Null for
  /// other events, once the phone is on another scooter, or while activity
  /// logging is off (then nothing is read at all).
  Future<EventReadings?>? _readingsFor(EventType kind, String scooterId) {
    if (kind != EventType.lock && kind != EventType.unlock) return null;
    if (currentScooterId != scooterId) return null;
    final firmware = _telemetry.identity;
    final cycles1 = _telemetry.battery.primaryCycles;
    final cycles2 = _telemetry.battery.secondaryCycles;
    final nrf = kind == EventType.unlock ? firmware.nrfVersion : null;
    final system = kind == EventType.unlock ? firmware.imxVersion : null;
    // The trip counter is only worth an extended command at the end of a ride.
    final wantsTrip = kind == EventType.lock && firmware.supportsTripCounter == true;
    // The caches below are shared across connections; only fall back to them
    // while the connection this event happened on is still the current one.
    final sameConnection = _telemetry.connectionGuard();
    bool same() => currentScooterId == scooterId && sameConnection();
    return () async {
      if (!await StatisticsHelper().isEventLoggingEnabled()) return null;
      // Both reads run at once; handlers are attached now so a failure while
      // the other is still pending is never an unhandled error.
      final odometer =
          _telemetry.readOdometer().timeout(const Duration(seconds: 3), onTimeout: () => null).catchError((Object e) {
        log.fine('Odometer not logged: $e');
        return null;
      });
      final trip = wantsTrip
          ? refreshTripCounter().timeout(const Duration(seconds: 5), onTimeout: () => null).catchError((Object e) {
              log.fine('Trip counter not logged: $e');
              return null;
            })
          : Future<TripCounterSnapshot?>.value();
      var meters = await odometer;
      var counter = await trip;
      if (same()) {
        meters ??= firmware.odometerMeters;
        if (wantsTrip) counter ??= _telemetry.tripCounter;
      }
      return EventReadings(
        odometerMeters: meters != null && meters > 0 ? meters : null,
        cycles1: cycles1,
        cycles2: cycles2,
        nrfVersion: nrf,
        systemVersion: system,
        trip: counter == null
            ? null
            : LoggedTrip(
                meters: counter.distanceMeters, seconds: counter.ridingSeconds, resetAt: counter.lastReset?.dateTime),
      );
    }();
  }

  void updateScooterPing(String id) async {
    if (demoMode) {
      savedScooters[id]?.lastPing = DateTime.now();
      notifyListeners();
      return;
    }
    store.updatePing(id);
    updateBackgroundService({"updateSavedScooters": true});
  }

  void _presentCachedScooter(SavedScooter? scooter, {bool initial = false}) {
    if (initial) identity.rssi = null;
    identity.lastPing = scooter?.lastPing;
    identity.name = scooter?.name;
    identity.color = scooter?.color;
    identity.lastLocation = scooter?.lastLocation;
  }

  void _showCachedScooter(SavedScooter? scooter) {
    _presentCachedScooter(scooter);
    identity.rssi = null;
    _telemetry.seed(_cachedTelemetry(scooter));
    notifyListeners();
  }

  void addDemoData() {
    if (connected || demoMode) return;
    stopAutoRestart(clearManualTarget: false);
    _session.foundScooter = true;
    flutterBluePlus.stopScan();
    const capabilityGroups = <String, int?>{
      'pm': 2,
      'config': 2,
      'ble': 2,
      'alarm': 2,
      'service-mode': 1,
      'nav': 2,
      'time': 1,
      'usb': 1,
      'keycard': 2,
      'trip': 2,
    };
    _demoScooters = {
      "12345": SavedScooter(
        name: "Demo Scooter",
        id: "12345",
        color: 0,
        lastPing: DateTime.now(),
        lastLocation: const LatLng(0, 0),
        lastPrimarySOC: 53,
        lastSecondarySOC: 100,
        lastCbbSOC: 98,
        lastAuxSOC: 100,
        isLibrescoot: true,
        supportsHibernateFor: true,
        supportsScheduledHibernation: true,
        supportsApnConfig: true,
        supportsBatteryKeepActive: true,
        supportsAlarmControl: true,
        supportsTripCounter: true,
        supportsTripExpunge: true,
        capabilityGroups: capabilityGroups,
      ),
      "678910": SavedScooter(
        name: "Demo Scooter 2",
        id: "678910",
        color: 2,
        lastPing: DateTime.now(),
        lastLocation: const LatLng(0, 0),
        lastPrimarySOC: 53,
        lastSecondarySOC: 100,
        lastCbbSOC: 98,
        lastAuxSOC: 100,
        isLibrescoot: true,
        supportsHibernateFor: true,
        supportsScheduledHibernation: true,
        supportsApnConfig: true,
        supportsBatteryKeepActive: true,
        supportsAlarmControl: true,
        supportsTripCounter: true,
        supportsTripExpunge: true,
        capabilityGroups: capabilityGroups,
      ),
    };
    _telemetry.seed(_cachedTelemetry(_demoScooters!['12345']));
    _demoNavigation = DemoNavigationRuntime(
      changed: notifyListeners,
      onActiveChanged: (active) {
        vehicle.navigationActive = active;
        notifyListeners();
      },
    );
    _demoActions = DemoScooterActions(
      session: _session,
      telemetry: _telemetry,
      settings: () => const ActionSettings(),
      effects: _ServiceActionEffects(this),
      changeState: (state) {
        vehicle.alarmStatus = _demoActions?.alarmEnabled == false
            ? AlarmStatus.disabled
            : state == ScooterState.standby
                ? AlarmStatus.armed
                : AlarmStatus.disarmed;
        this.state = state;
      },
      changeAlarmStatus: (status) {
        vehicle.alarmStatus = status;
        notifyListeners();
      },
      openDemoSeat: () {
        vehicle.seatClosed = false;
        notifyListeners();
      },
      changeUsbMode: (mode) {
        vehicle.usbMode = mode;
        notifyListeners();
      },
    );
    _demoTripCounter = const TripCounterSnapshot(
      distanceMeters: 12500,
      ridingSeconds: 2700,
      averageSpeedKph: 16,
      resetPolicy: TripResetPolicy.manual,
      lastReset: null,
      lastResetReason: TripResetReason.initial,
      generation: 1,
      status: TripCounterStatus.idle,
    );
    _demoTripExpunge = const TripExpunge.never();
    _demoAutoUnlockThreshold = settings.autoUnlockThreshold;

    myScooter = BluetoothDevice(remoteId: const DeviceIdentifier("12345"));

    battery.primarySOC = 53;
    battery.secondarySOC = 100;
    battery.cbbSOC = 98;
    battery.cbbVoltage = 3700;
    battery.cbbCapacity = 3000;
    battery.cbbCharging = false;
    battery.auxSOC = 100;
    battery.auxVoltage = 15000;
    battery.auxCharging = AUXChargingState.absorptionCharge;
    battery.primaryCycles = 190;
    battery.secondaryCycles = 75;
    _session.setConnected(true, notify: false);
    _state = ScooterState.parked;
    vehicle.seatClosed = true;
    vehicle.alarmStatus = AlarmStatus.disarmed;
    vehicle.alarmWakeSources = _demoWakeSources;
    vehicle.handlebarsLocked = false;
    vehicle.navigationActive = false;
    identity.lastPing = DateTime.now();
    identity.name = "Demo Scooter";
    identity.color = 0;
    identity.lastLocation = const LatLng(0, 0);
    identity.nrfVersion = "demo-ls";
    identity.imxVersion = "demo";
    identity.isLibrescoot = true;
    identity.odometerMeters = 109500;
    vehicle.usbMode = UsbMode.normal;
    notifyListeners();
  }

  String addDemoKeycard() {
    final demo = _demoActions;
    if (demo == null) throw StateError('Demo mode is not active');
    return demo.addSampleKeycard();
  }

  void removeDemoData() {
    if (!demoMode) return;
    stopAutoRestart(clearManualTarget: false);
    _session.foundScooter = false;
    _session.setConnected(false, notify: false);
    _demoActions?.dispose();
    _demoActions = null;
    _demoNavigation?.dispose();
    _demoNavigation = null;
    _demoTripCounter = null;
    _demoTripExpunge = null;
    _demoAutoUnlockThreshold = null;
    myScooter = null;
    _demoScooters = null;
    _telemetry.invalidate();
    identity.odometerMeters = null;
    final recentId = mostRecentSavedScooterId;
    _showCachedScooter(recentId == null ? null : store.scooters[recentId]);
    _state = ScooterState.disconnected;
    notifyListeners();
    if (store.scooters.isNotEmpty) startAutoRestart();
  }

  // Compatibility presentation views; state and execution belong to shared navigation.
  NavDestination? get pendingNavigation =>
      navigation.pending == null ? null : NavDestination.fromDestination(navigation.pending!);
  NavDestination? get activeNavigation =>
      navigation.active == null ? null : NavDestination.fromDestination(navigation.active!);
  void setActiveNavigation(NavDestination? destination) => navigation.setActive(destination);
  Future<void> setPendingNavigation(NavDestination? destination) => navigation.setPending(destination);

  // Multi-hop route plan. The runtime owns the state; the app presents it.
  List<NavDestination> get routePlanStops {
    final stops = navigation.plan?.stops;
    if (stops == null) return const [];
    return stops.map(NavDestination.fromDestination).toList();
  }

  int get routePlanStep => navigation.plan?.currentStep ?? 0;
  bool get hasRoutePlan => navigation.plan?.isNotEmpty ?? false;

  Future<void> refreshRoutePlan() => navigation.refreshPlan();
  Future<List<NavDestination>> routePlanFavorites() async =>
      (await navigation.listFavorites()).map(NavDestination.fromDestination).toList();
  Future<void> addRouteStop(NavDestination stop) => navigation.addStop(stop);
  Future<void> removeRouteStop(int index) => navigation.removeStopAt(index);
  Future<void> skipRouteStop() => navigation.skipStop();
  Future<void> clearRoutePlan() => navigation.clearPlan();
  Future<void> reorderRoutePlan(List<NavDestination> ordered) => navigation.reorderPlan(ordered);

  // STATUS STREAMS
  bool get connected => _session.connected;
  set connected(bool connected) => _session.connected = connected;

  ScooterState? get _state => _telemetry.state;
  set _state(ScooterState? value) => _telemetry.state = value;
  ScooterState? get state => _state;
  set state(ScooterState? state) {
    _state = state;
    notifyListeners();
    actions.telemetryChanged();
  }

  // Passthrough getters for vehicle status
  ScooterVehicleState? get vehicleState => vehicle.vehicleState;
  ScooterPowerState? get powerState => vehicle.powerState;
  bool? get seatClosed => vehicle.seatClosed;
  bool? get handlebarsLocked => vehicle.handlebarsLocked;

  bool? get navigationActive => vehicle.navigationActive;

  // CLOUD

  /// Control through Sunshine. Null in the background isolate, which has no
  /// part in it: [state] and [connected] always speak of Bluetooth alone.
  CloudControl? get cloud => _cloud;
  CloudControl? _cloud;

  void attachCloud(CloudControl cloud) {
    _cloud = cloud..addListener(_cloudChanged);
    cloud.follow(demoMode ? null : selectedScooterId);
    unawaited(cloud.initialize());
  }

  /// The selected scooter as Sunshine reaches it, whether or not Bluetooth is
  /// connected too.
  CloudScooter? get cloudScooter => _cloud?.reachable;

  /// The same, but only while it is the one way to reach the scooter.
  CloudScooter? get remote => connected ? null : cloudScooter;

  /// True if Bluetooth has no part in the selected scooter.
  bool get cloudOnly => SavedScooter.isCloudOnly(selectedScooterId ?? '');

  /// Whether the rider has chosen such a scooter, which then stays selected.
  bool _cloudOnlyChosen = false;

  void _chooseCloudOnly(String? id) {
    if (id == null && !_cloudOnlyChosen) return;
    _cloudOnlyChosen = id != null;
    store.preferredId = id;
  }

  List<String> get _bluetoothIds => [...savedScooters.keys.where((id) => !SavedScooter.isCloudOnly(id))];

  bool get _connectsByItself =>
      !_connectionsPaused && !_cloudOnlyChosen && (savedScooters.isEmpty || _bluetoothIds.isNotEmpty);

  /// Saves and selects [scooter], to be controlled without Bluetooth.
  Future<void> addFromCloud(CloudScooter scooter) async {
    final saved = SavedScooter.fromCloud(scooter);
    store.scooters[saved.id] = saved;
    await store.save();
    await _cloud?.linkTo(saved.id, scooter);
    await _cloud?.setEnabled(true);
    _selectCloudOnly(saved.id);
    updateBackgroundService({"updateSavedScooters": true});
  }

  void _selectCloudOnly(String id) {
    _session.release();
    state = ScooterState.disconnected;
    _chooseCloudOnly(id);
    _showCachedScooter(savedScooters[id]);
  }

  /// The selected scooter over Bluetooth, or else as Sunshine reports it.
  ShownScooter get shown {
    final remote = this.remote;
    if (remote == null) {
      return (
        reachable: connected,
        state: !cloudOnly
            ? state
            : _cloud?.connecting == true
                ? null
                : ScooterState.disconnected,
        vehicleState: vehicleState,
        powerState: powerState,
        seatClosed: seatClosed,
        handlebarsLocked: handlebarsLocked,
        blinkers: blinkers,
      );
    }
    return (
      reachable: true,
      state: remote.state ?? ScooterState.unknown,
      vehicleState: remote.vehicleState,
      powerState: remote.powerState,
      seatClosed: remote.seatClosed,
      handlebarsLocked: remote.handlebarsLocked,
      blinkers: (
        left: remote.blinkers == 'left' || remote.blinkers == 'both',
        right: remote.blinkers == 'right' || remote.blinkers == 'both',
      ),
    );
  }

  /// Which slots have a battery in them, drained or not.
  ({bool primary, bool secondary}) get batteriesInstalled {
    final remote = this.remote;
    final (primary, secondary) = remote == null
        ? (battery.primaryPresent, battery.secondaryPresent)
        : (remote.primaryPresent, remote.secondaryPresent);
    return (
      primary: primary == true || (battery.primarySOC ?? 0) > 0,
      secondary: secondary == true || (battery.secondarySOC ?? 0) > 0,
    );
  }

  void _cloudChanged() {
    _keepCloudReport();
    notifyListeners();
  }

  /// Saves what Sunshine has heard since Bluetooth was last connected.
  void _keepCloudReport() {
    final report = _cloud?.report;
    final scooter = savedScooters[selectedScooterId];
    final reportedAt = report?.reportedAt;
    if (report == null || reportedAt == null || scooter == null) return;
    if (demoMode || connected || _session.hasPendingConnectionAttempt) return;
    final now = DateTime.now();
    final at = reportedAt.isAfter(now) ? now : reportedAt.toLocal();
    if (!at.isAfter(scooter.lastPing)) return;
    scooter.lastPing = at;
    scooter.lastPrimarySOC = report.primarySOC ?? scooter.lastPrimarySOC;
    scooter.lastSecondarySOC = report.secondarySOC ?? scooter.lastSecondarySOC;
    scooter.lastCbbSOC = report.cbbSOC ?? scooter.lastCbbSOC;
    scooter.lastAuxSOC = report.auxSOC ?? scooter.lastAuxSOC;
    scooter.handlebarsLocked = report.handlebarsLocked ?? scooter.handlebarsLocked;
    if (report.location case final location? when location != scooter.lastLocation) scooter.lastLocation = location;
    _presentCachedScooter(scooter);
    _telemetry.refetchCache(_cachedTelemetry(scooter));
    updateBackgroundService({"updateSavedScooters": true});
  }

  /// The cloud follows whichever scooter is selected.
  @override
  void notifyListeners() {
    _cloud?.follow(demoMode ? null : selectedScooterId);
    super.notifyListeners();
  }

  // Read-only total distance reported by Librescoot, in metres.
  int? get odometerMeters => identity.odometerMeters;
  int? get cachedOdometerMeters => settingsTargetScooter?.cachedOdometerMeters;
  TripCounterSnapshot? get cachedTripCounter => settingsTargetScooter?.cachedTripCounter;

  void refreshOdometer() {
    if (connected && !demoMode) _telemetry.refreshOdometer();
  }

  bool? get tripCounterSupported => identity.supportsTripCounter;
  bool? get phoneKeyManagementSupported => identity.supportsPhoneKeyManagement;
  bool? get keyAliasesSupported => identity.supportsKeyAliases;
  TripCounterSnapshot? get tripCounter => _demoTripCounter ?? _telemetry.tripCounter;
  bool get tripCounterLoading => !demoMode && _telemetry.tripLoading;
  Future<TripCounterSnapshot?> refreshTripCounter() async {
    if (demoMode) return _demoTripCounter;
    final scooterId = currentScooterId;
    final snapshot = await _telemetry.refreshTripCounter();
    _cacheTripCounter(scooterId, snapshot);
    return snapshot;
  }

  Future<void> setTripCounterResetPolicy(TripResetPolicy policy) async {
    if (demoMode) {
      final trip = _demoTripCounter!;
      _demoTripCounter = TripCounterSnapshot(
        distanceMeters: trip.distanceMeters,
        ridingSeconds: trip.ridingSeconds,
        averageSpeedKph: trip.averageSpeedKph,
        resetPolicy: policy,
        lastReset: trip.lastReset,
        lastResetReason: trip.lastResetReason,
        generation: trip.generation + 1,
        status: trip.status,
      );
      notifyListeners();
      return;
    }
    final scooterId = currentScooterId;
    await _telemetry.setTripCounterResetPolicy(policy);
    _cacheTripCounter(scooterId, _telemetry.tripCounter);
  }

  Future<void> resetTripCounter() async {
    if (demoMode) {
      final trip = _demoTripCounter!;
      _demoTripCounter = TripCounterSnapshot(
        distanceMeters: 0,
        ridingSeconds: 0,
        averageSpeedKph: 0,
        resetPolicy: trip.resetPolicy,
        lastReset: TripTimestamp(DateTime.now().millisecondsSinceEpoch ~/ 1000),
        lastResetReason: TripResetReason.manual,
        generation: trip.generation + 1,
        status: TripCounterStatus.idle,
      );
      notifyListeners();
      return;
    }
    final scooterId = currentScooterId;
    await _telemetry.resetTripCounter();
    _cacheTripCounter(scooterId, _telemetry.tripCounter);
  }

  void _cacheTripCounter(String? scooterId, TripCounterSnapshot? snapshot) {
    if (snapshot != null && scooterId != null && currentScooterId == scooterId) {
      savedScooters[scooterId]?.cacheTripCounter(snapshot);
    }
  }

  bool? get tripExpungeSupported => identity.supportsTripExpunge;
  TripExpunge? get tripExpunge => _demoTripExpunge ?? _telemetry.tripExpunge;
  bool get tripExpungeLoading => !demoMode && _telemetry.tripExpungeLoading;
  Future<TripExpunge?> refreshTripExpunge() =>
      demoMode ? Future.value(_demoTripExpunge) : _telemetry.refreshTripExpunge();
  Future<void> setTripExpunge(TripExpunge policy) async {
    if (demoMode) {
      _demoTripExpunge = policy;
      notifyListeners();
      return;
    }
    await _telemetry.setTripExpunge(policy);
  }

  // Passthrough getters for battery state
  int? get primarySOC => battery.primarySOC;
  int? get secondarySOC => battery.secondarySOC;

  // Passthrough getters for identity
  String? get scooterName => identity.name;
  set scooterName(String? value) {
    identity.name = value;
    notifyListeners();
  }

  DateTime? get lastPing => identity.lastPing;
  set lastPing(DateTime? value) {
    identity.lastPing = value;
    notifyListeners();
  }

  int? get scooterColor => identity.color;
  set scooterColor(int? value) {
    identity.color = value;
    notifyListeners();
    updateBackgroundService({"scooterColor": value});
  }

  /// Worn instead of [scooterColor].
  ScooterPaint? get scooterPaint => savedScooters[selectedScooterId]?.paint;

  LatLng? get lastLocation => identity.lastLocation;

  int? get rssi => identity.rssi;
  set rssi(int? value) {
    identity.rssi = value;
    notifyListeners();
  }

  bool _scanning = false;
  bool get scanning => _scanning;
  set scanning(bool scanning) {
    log.info("Scanning: $scanning");
    _scanning = scanning;
    notifyListeners();
  }

  // MAIN FUNCTIONS

  void _publishScooterPresence(Set<String> ids, {String? priorityId}) {
    final next = Set<String>.unmodifiable(ids);
    final changed =
        !setEquals(_scootersInRange, next) || !_scooterPresenceKnown || _autoConnectPriorityId != priorityId;
    _scootersInRange = next;
    _scooterPresenceKnown = true;
    _autoConnectPriorityId = priorityId;
    if (changed) notifyListeners();
  }

  void _recordScooterInRange(String id) {
    if (_scootersInRange.contains(id)) return;
    _publishScooterPresence({..._scootersInRange, id}, priorityId: _autoConnectPriorityId);
  }

  /// Best-effort presence snapshot for the scooter picker. Existing connection
  /// scans also update this state, so opening the screen does not need to own a
  /// continuous BLE scan.
  Future<void> refreshScooterPresence() async {
    if (_presenceScanRunning || scanning || connectingScooterId != null) return;
    final ids = _bluetoothIds;
    if (ids.isEmpty) return;
    _presenceScanRunning = true;
    try {
      final inRange = await scanner.idsInRange(ids, settle: const Duration(seconds: 2));
      final current = currentScooterId;
      if (current != null) inRange.add(current);
      _publishScooterPresence(
        inRange,
        priorityId: inRange.contains(_autoConnectPriorityId) ? _autoConnectPriorityId : null,
      );
    } catch (e, stack) {
      log.warning("Couldn't refresh scooter presence", e, stack);
    } finally {
      _presenceScanRunning = false;
    }
  }

  Future<BluetoothDevice?> findEligibleScooter({
    List<String> excludedScooterIds = const [],
    bool includeSystemScooters = true,
  }) async {
    stopAutoRestart();

    final found = await scanner.findEligibleScooters(
      getIds: getSavedScooterIds,
      excludedScooterIds: excludedScooterIds,
      includeSystemScooters: includeSystemScooters,
    );
    if (found.isEmpty) {
      _publishScooterPresence(const {});
      return null;
    }
    // Everything in range is known before anything is chosen, so the scooter
    // used most recently wins instead of whichever answered the scan first.
    DateTime lastPingOf(BluetoothDevice device) =>
        savedScooters[device.remoteId.toString()]?.lastPing ?? DateTime.fromMillisecondsSinceEpoch(0);
    final autoConnect =
        found.where((device) => savedScooters[device.remoteId.toString()]?.autoConnect == true).toList();
    final pool = autoConnect.isEmpty ? found : autoConnect;
    pool.sort((a, b) => lastPingOf(b).compareTo(lastPingOf(a)));
    final chosen = pool.first;
    _publishScooterPresence(
      found.map((device) => device.remoteId.toString()).toSet(),
      priorityId: chosen.remoteId.toString(),
    );
    return chosen;
  }

  /// Live list of scooters the user could pick from, growing while the scan
  /// runs. Unlike [findEligibleScooter] this reports everything it finds and
  /// leaves the choice to the caller, and it includes scooters this phone has
  /// already bonded, which a scan on its own cannot see.
  Stream<List<ScooterCandidate>> discoverScooters({
    List<String> excludedScooterIds = const [],
    Duration timeout = const Duration(seconds: 30),
    bool androidCheckLocationServices = true,
  }) {
    stopAutoRestart();

    return scanner.discoverScooters(
      getIds: getSavedScooterIds,
      excludedScooterIds: excludedScooterIds,
      timeout: timeout,
      androidCheckLocationServices: androidCheckLocationServices,
    );
  }

  /// A scooter without Bluetooth is only selected.
  Future<void> connectToScooterId(
    String id, {
    bool automatic = false,
    int? expectedIntentGeneration,
  }) async {
    if (SavedScooter.isCloudOnly(id)) return _selectCloudOnly(id);
    if (!automatic) _chooseCloudOnly(null);
    if (!automatic && _connectionsPaused) await setConnectionsPaused(false);
    return _session.connectToScooterId(
      id,
      automatic: automatic,
      expectedIntentGeneration: expectedIntentGeneration,
    );
  }

  Future<void> setConnectionsPaused(bool paused, {bool publish = true}) async {
    _connectionsPaused = paused;
    final persistence = SharedPreferencesAsync().setBool(connectionPausedPreferenceKey, paused);
    if (paused) {
      stopAutoRestart();
      disconnectAndClearDevice();
      _session.setConnected(false, notify: false);
      _telemetry.invalidate();
      state = ScooterState.disconnected;
    }
    await persistence;
    if (paused) {
      try {
        await clearPendingWidgetAction();
      } catch (error, stack) {
        log.warning("Couldn't clear pending widget work while disconnecting", error, stack);
      }
    }
    if (publish) updateBackgroundService({"connectionPaused": paused});
  }

  Future<void> pauseConnections() => setConnectionsPaused(true);

  void start({bool restart = true}) {
    if (cloudOnly) {
      // Bluetooth, which may have nothing to start here, usually does this.
      _removeSplashScreen();
      unawaited(_cloud?.refresh());
    }
    runtime.start(restart: restart);
  }

  void startAutoRestart({String? targetScooterId}) {
    if (_connectsByItself) _session.startAutoRestart(targetScooterId: targetScooterId);
  }

  void stopAutoRestart({bool clearManualTarget = true}) =>
      _session.stopAutoRestart(clearManualTarget: clearManualTarget);

  SavedScooter? get settingsTargetScooter {
    final String? id = currentScooterId ?? mostRecentSavedScooterId;
    return id == null ? null : savedScooters[id];
  }

  /// The keyless flags used to be phone-wide. Copy the stored choice onto the
  /// saved scooters once, so the switch from global to per-scooter does not
  /// silently turn anything off.
  Future<void> migrateKeylessSettings() async {
    if (!_variant.keylessPerScooter) return;
    try {
      await _migrateKeylessSettings();
    } catch (e, stack) {
      log.warning("Couldn't move keyless settings onto the scooters", e, stack);
    }
  }

  Future<void> _migrateKeylessSettings() async {
    final prefs = SharedPreferencesAsync();
    if (await prefs.getBool(_keylessSettingsMigratedKey) == true) return;
    for (final scooter in savedScooters.values) {
      scooter.autoUnlock = settings.legacyAutoUnlock;
      scooter.hazardLocking = settings.legacyHazardLocking;
      scooter.openSeatOnUnlock = settings.legacyOpenSeatOnUnlock;
    }
    await store.save();
    await prefs.setBool(_keylessSettingsMigratedKey, true);
    log.info("Moved keyless settings onto ${savedScooters.length} scooter(s)");
    notifyListeners();
  }

  void setAutoUnlock(bool enabled) {
    if (_variant.keylessPerScooter) {
      final scooter = settingsTargetScooter;
      if (scooter == null) return;
      scooter.autoUnlock = enabled;
    } else {
      unawaited(settings.setAutoUnlock(enabled));
    }
    // The ambiguity guard has to follow the setting that just changed.
    if (!demoMode) unawaited(refreshAutoUnlockAmbiguity(force: true));
    notifyListeners();
  }

  /// Controls automatic proximity actuation for this runtime without changing
  /// the user's persisted keyless preference. Explicit user/widget actions are
  /// unaffected.
  void setAutomaticActionsAllowed(bool allowed) {
    _automaticActionsAllowed = allowed;
  }

  void setAutoUnlockThreshold(int threshold) {
    if (demoMode) {
      _demoAutoUnlockThreshold = threshold;
      notifyListeners();
      return;
    }
    settings.setAutoUnlockThreshold(threshold);
  }

  void setOpenSeatOnUnlock(bool enabled) {
    if (_variant.keylessPerScooter) {
      final scooter = settingsTargetScooter;
      if (scooter == null) return;
      scooter.openSeatOnUnlock = enabled;
    } else {
      unawaited(settings.setOpenSeatOnUnlock(enabled));
    }
    notifyListeners();
  }

  void setHazardLocking(bool enabled) {
    if (_variant.keylessPerScooter) {
      final scooter = settingsTargetScooter;
      if (scooter == null) return;
      scooter.hazardLocking = enabled;
    } else {
      unawaited(settings.setHazardLocking(enabled));
    }
    notifyListeners();
  }

  bool get autoUnlock =>
      _variant.keylessPerScooter ? settingsTargetScooter?.autoUnlock ?? false : settings.autoUnlock;

  /// True while proximity unlocking is suspended for the target scooter. The
  /// keyless setting itself is unchanged.
  bool get keylessPaused => settingsTargetScooter?.keylessPaused ?? false;

  /// Non-null while proximity has been met and the unlock is counting down.
  DateTime? get keylessPendingSince => _keylessPendingSince;

  void _keylessPendingChanged(bool pending) {
    _keylessPendingSince = pending ? DateTime.now() : null;
    notifyListeners();
  }

  void setKeylessPaused(bool paused) {
    final scooter = settingsTargetScooter;
    if (scooter == null) return;
    scooter.keylessPaused = paused;
    // A pause has to reach a countdown that is already running.
    if (paused) actions.cancelAutoUnlock();
    notifyListeners();
  }

  /// Clears the keyless pause; called for manual unlocks and park transitions.
  void rearmKeyless() {
    if (settingsTargetScooter?.keylessPaused == true) setKeylessPaused(false);
  }

  void _rearmKeylessOnPark(ScooterState? previous, ScooterState? next) {
    if (next != ScooterState.parked || previous == ScooterState.parked) return;
    rearmKeyless();
  }

  int get autoUnlockThreshold => _demoAutoUnlockThreshold ?? settings.autoUnlockThreshold;
  bool get openSeatOnUnlock =>
      _variant.keylessPerScooter ? settingsTargetScooter?.openSeatOnUnlock ?? false : settings.openSeatOnUnlock;
  bool get hazardLocking =>
      _variant.keylessPerScooter ? settingsTargetScooter?.hazardLocking ?? false : settings.hazardLocking;

  bool get _autoUnlockAmbiguous {
    final count = _autoUnlockScootersInRange;
    return count == null || count > 1;
  }

  /// How many scooters in range have auto-unlock on. Proximity can only pick a
  /// scooter when there is exactly one, so the caller refuses to unlock beyond
  /// that. A scan that fails or is cut short leaves the count unknown.
  Future<void> refreshAutoUnlockAmbiguity({bool force = false}) async {
    if (demoMode) {
      _autoUnlockScootersInRange = 0;
      return;
    }
    if (!autoUnlock) {
      // Re-enabling must wait for a fresh scan rather than reuse this answer.
      _autoUnlockScootersInRange = null;
      _autoUnlockAmbiguityDueAt = null;
      return;
    }
    final dueAt = _autoUnlockAmbiguityDueAt;
    if (!force && dueAt != null && DateTime.now().isBefore(dueAt)) return;
    if (_ambiguityScanRunning) return;
    _ambiguityScanRunning = true;
    try {
      final watching = _bluetoothIds
          .where((id) => !_variant.keylessPerScooter || savedScooters[id]?.autoUnlock == true)
          .toList();
      // A single auto-unlock scooter cannot be mistaken for another one.
      final inRange = watching.length < 2 ? watching.toSet() : await scanner.idsInRange(watching, requireComplete: true);
      final connected = currentScooterId;
      // The scooter we are connected to is in range by definition, and it does
      // not advertise while connected, so the scan cannot see it.
      final int connectedIncluded =
          connected != null && watching.contains(connected) && !inRange.contains(connected) ? 1 : 0;
      final count = inRange.length + connectedIncluded;
      _autoUnlockScootersInRange = count;
      _autoUnlockAmbiguityDueAt = DateTime.now().add(const Duration(seconds: _autoUnlockAmbiguityTtlSeconds));
      if (count > 1) {
        log.warning("$count scooters in range have auto-unlock on; "
            "proximity will not unlock");
      }
    } catch (e, stack) {
      // The previous answer is stale by now, so proximity waits for a scan that
      // succeeds.
      _autoUnlockScootersInRange = null;
      _autoUnlockAmbiguityDueAt = DateTime.now().add(const Duration(seconds: _autoUnlockAmbiguityRetrySeconds));
      log.warning("Couldn't check which scooters are in range", e, stack);
    } finally {
      _ambiguityScanRunning = false;
    }
  }

  // SCOOTER ACTIONS

  Future<void> unlock({bool checkHandlebars = true, EventSource source = EventSource.app}) {
    rearmKeyless();
    actions.cancelAutoUnlock();
    return actions.unlock(checkHandlebars: checkHandlebars, source: source);
  }

  Future<void> lock({bool checkHandlebars = true, bool confirmOpenSeat = false, EventSource source = EventSource.app}) {
    warnIfLockingWithOpenSeatbox();
    return actions.lock(checkHandlebars: checkHandlebars, confirmOpenSeat: confirmOpenSeat, source: source);
  }

  /// App-only diagnostic; explicit consumers call this only at ready dispatch.
  void warnIfLockingWithOpenSeatbox() {
    if (vehicle.seatClosed == false) log.warning("Locking with open seatbox!");
  }

  Future<void> wakeUpAndUnlock({EventSource? source}) {
    rearmKeyless();
    actions.cancelAutoUnlock();
    return actions.wakeUpAndUnlock(source: source);
  }

  void autoUnlockCooldown() => actions.autoUnlockCooldown();
  Future<void> openSeat({EventSource source = EventSource.app}) => actions.openSeat(source: source);

  /// Disarms without changing the alarm setting. The alarm
  /// service re-arms it as usual once the scooter is parked again.
  Future<void> disarmAlarm() => actions.disarmAlarm();
  Future<void> blink({required bool left, required bool right}) async {
    // Shown right away and taken back if it does not reach the scooter.
    final previous = blinkers;
    final command = _showBlinkers(left, right);
    try {
      await actions.blink(left: left, right: right);
    } catch (_) {
      if (command == _blinkerCommand) _showBlinkers(previous.left, previous.right);
      rethrow;
    }
  }

  // The blinkers as last set from the app. They count only for as long as the
  // connection they were set on lasts.
  ({bool left, bool right}) _blinkers = (left: false, right: false);
  Object? _blinkersConnection;
  int _blinkerCommand = 0;
  ({bool left, bool right}) get blinkers =>
      connected && identical(_blinkersConnection, connectionToken) ? _blinkers : (left: false, right: false);

  int _showBlinkers(bool left, bool right) {
    if (blinkers != (left: left, right: right)) {
      _blinkers = (left: left, right: right);
      _blinkersConnection = connectionToken;
      notifyListeners();
    }
    return ++_blinkerCommand;
  }

  Future<void> hazard({int times = 1}) => actions.hazard(times: times);
  Future<void> wakeUp() => actions.wakeUp();
  Future<void> hibernate() => actions.hibernate();
  Future<void> hibernateFor(Duration wakeAfter) => actions.hibernateFor(wakeAfter);
  Future<String?> getCellularApn() => actions.getSetting(commands.lsKeyCellularApn);
  Future<void> setCellularApn(String apn) => actions.setCellularApn(apn);
  Future<void> clearCellularApn() => actions.clearCellularApn();
  Future<bool?> getBatteryKeepActive() => actions.getBoolSetting(commands.lsKeyBatteryKeepActiveOnSeatboxOpen);
  Future<void> setBatteryKeepActive(bool enabled) =>
      actions.setSetting(commands.lsKeyBatteryKeepActiveOnSeatboxOpen, enabled.toString());
  Future<bool?> getAlarmEnabled() => actions.getBoolSetting(commands.lsKeyAlarmEnabled);
  Future<void> setAlarmEnabled(bool enabled) => actions.setSetting(commands.lsKeyAlarmEnabled, enabled.toString());
  Future<bool?> getAlarmHonk() => actions.getBoolSetting(commands.lsKeyAlarmHonk);
  Future<void> setAlarmHonk(bool enabled) => actions.setSetting(commands.lsKeyAlarmHonk, enabled.toString());
  Future<void> reboot() => actions.reboot();
  Future<void> hardReboot() => actions.hardReboot();

  void _pollLocation() => runtime.pollLocation();

  static Future<void> sendStaticPowerCommand(String id, String command) async {
    await commands.sendStaticPowerCommand(id, command);
  }

  void setManualConnectionTarget(String? id) {
    if (demoMode) {
      final scooter = _demoScooters?[id];
      if (scooter == null) return;
      myScooter = BluetoothDevice(remoteId: DeviceIdentifier(scooter.id));
      _telemetry.seed(_cachedTelemetry(scooter));
      identity.name = scooter.name;
      identity.color = scooter.color;
      identity.lastPing = scooter.lastPing;
      identity.lastLocation = scooter.lastLocation;
      identity.nrfVersion = 'demo-ls';
      identity.imxVersion = 'demo';
      identity.odometerMeters = 109500;
      vehicle.seatClosed = true;
      vehicle.alarmStatus = AlarmStatus.disarmed;
      vehicle.alarmWakeSources = _demoWakeSources;
      vehicle.usbMode = UsbMode.normal;
      state = ScooterState.parked;
      return;
    }
    runtime.setManualConnectionTarget(id);
  }

  void touchManualConnectionTarget() {
    if (!demoMode) runtime.touchManualConnectionTarget();
  }

  Future<WidgetActionDispatch?> prepareWidgetAction(String actionName) => demoMode
      ? Future.value(null)
      : switch (actionName) {
          'lock' => runtime.prepareExplicitAction(EventType.lock),
          'unlock' => runtime.prepareExplicitAction(EventType.unlock),
          'openseat' => runtime.prepareExplicitAction(EventType.openSeat),
          _ => Future.value(null),
        };
  Future<WidgetActionDispatch?> prepareTaskerAction(String actionName) => demoMode
      ? Future.value(null)
      : switch (actionName) {
          'lock' => runtime.prepareExplicitAction(EventType.lock, source: EventSource.tasker),
          'unlock' => runtime.prepareExplicitAction(EventType.unlock, source: EventSource.tasker),
          'openseat' => runtime.prepareExplicitAction(EventType.openSeat, source: EventSource.tasker),
          _ => Future.value(null),
        };
  Future<bool> attemptLatestAutoConnection() => demoMode ? Future.value(false) : runtime.attemptLatestAutoConnection();

  Future<void> refetchSavedScooters() => demoMode ? Future.value() : runtime.refetchSavedScooters();

  Future<List<String>> getSavedScooterIds({
    bool onlyAutoConnect = false,
  }) async {
    if (demoMode) {
      return savedScooters.values
          .where((scooter) => !onlyAutoConnect || scooter.autoConnect)
          .map((scooter) => scooter.id)
          .toList();
    }
    return store.getIds(onlyAutoConnect: onlyAutoConnect);
  }

  Future<void> forgetSavedScooter(String id) async {
    if (demoMode) {
      if (_demoScooters?.remove(id) == null) return;
      if (_demoScooters!.isEmpty) {
        removeDemoData();
      } else if (currentScooterId == id) {
        setManualConnectionTarget(_demoScooters!.keys.first);
      } else {
        notifyListeners();
      }
      return;
    }
    final wasChosen = _cloudOnlyChosen && selectedScooterId == id;
    await runtime.forgetSavedScooter(id, hasBluetooth: !SavedScooter.isCloudOnly(id));
    if (savedScooters.containsKey(id)) return;
    await _cloud?.unlink(id);
    if (wasChosen) _chooseCloudOnly(null);
    if (!_connectsByItself) {
      stopAutoRestart();
    } else if (wasChosen && savedScooters.isNotEmpty) {
      startAutoRestart();
    }
  }

  // Keep the public fire-and-forget API; shared runtime owns mutation/selection.
  void renameSavedScooter({String? id, required String name}) {
    if (demoMode) {
      final scooter = _demoScooters?[id ?? currentScooterId];
      if (scooter == null) return;
      scooter.name = name;
      if (currentScooterId == scooter.id) identity.name = name;
      notifyListeners();
      return;
    }
    runtime.renameSavedScooter(
      id: id,
      name: name,
      missingId: () => log.warning(
        "Attempted to rename scooter, but no ID was given and we're not connected to anything!",
      ),
      publish: (isMostRecent) {
        if (isMostRecent) scooterName = name;
        updateBackgroundService({
          "updateSavedScooters": true,
          if (isMostRecent && !SavedScooter.isCloudOnly(id ?? '')) "scooterName": name,
        });
      },
    );
  }

  void recolorSavedScooter({String? id, required int color}) {
    if (demoMode) {
      final scooter = _demoScooters?[id ?? currentScooterId];
      if (scooter == null) return;
      scooter.color = color;
      if (currentScooterId == scooter.id) identity.color = color;
      notifyListeners();
      return;
    }
    runtime.recolorSavedScooter(
      id: id,
      color: color,
      missingId: () => log.warning(
        "Attempted to recolor scooter, but no ID was given and we're not connected to anything!",
      ),
      publish: (isMostRecent) {
        if (SavedScooter.isCloudOnly(id ?? '')) {
          if (isMostRecent) identity.color = color;
          return updateBackgroundService({"updateSavedScooters": true});
        }
        if (isMostRecent) scooterColor = color;
        updateBackgroundService({
          "updateSavedScooters": true,
          if (isMostRecent) "scooterColor": color,
        });
      },
    );
  }

  void paintSavedScooter(String id, ScooterColorSelection look) {
    recolorSavedScooter(id: id, color: look.color);
    // It has that color by now, which took off any paint it wore before.
    if (look.paint case final paint?) {
      savedScooters[id]?.setCustomColor(paint.hex, matte: !paint.glossy);
      notifyListeners();
    }
  }

  void updateBackgroundService(dynamic data) {
    if (!isInBackgroundService) {
      FlutterBackgroundService().invoke("update", data);
    }
  }

  void addSavedScooter(String id) {
    if (demoMode) return;
    runtime.addSavedScooter(id, () {
      scooterName = "Scooter Pro";
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _cloud?.dispose();
    _companion?.dispose();
    removeListener(_scheduleCompanionSnapshot);
    runtime.dispose();
    updateController.dispose();
    fileTransfers.removeListener(notifyListeners);
    fileTransfers.dispose();
    _demoNavigation?.dispose();
    _liveNavigation.dispose();
    _demoActions?.dispose();
    _liveActions.dispose();
    _actionWarnings.close();
    _session.dispose();
    _telemetry.dispose();

    // Unregister lifecycle observer
    if (_runtimeInitialized && !isInBackgroundService) {
      WidgetsBinding.instance.removeObserver(this);
    }

    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _cloud?.setInForeground(state == AppLifecycleState.resumed || state == AppLifecycleState.inactive);
    if (demoMode) return;
    if (state != AppLifecycleState.resumed) {
      runtime.didChangeAppLifecycleState(state);
      return;
    }
    unawaited(() async {
      _connectionsPaused = await SharedPreferencesAsync().getBool(connectionPausedPreferenceKey) ?? false;
      runtime.didChangeAppLifecycleState(state);
    }());
  }
}

class UnavailableCharacteristicsException {}

class HandlebarLockException {}

/// Only model/publication and application integrations cross this boundary.
class _ServiceSessionEffects implements ScooterSessionEffects {
  _ServiceSessionEffects(this.service);
  final ScooterService service;

  @override
  void manualTargetChanged(String? id, {bool includeMetadata = false}) {
    service._sessionTargetChanged();
    service.updateBackgroundService({
      "manualConnectionTarget": id ?? "",
      if (includeMetadata) "scooterName": service.savedScooters[id]?.name,
      if (includeMetadata) "scooterColor": service.savedScooters[id]?.color,
    });
  }

  @override
  void invalidateTelemetry() {
    service.updateController.invalidate();
    service.fileTransfers.unbind();
    service.navigation.invalidate();
    service.actions.invalidate();
    service._telemetry.invalidate();
  }

  @override
  void linking(SessionConnection connection) {
    service.state = ScooterState.linking;
    if (!connection.isCurrentAttempt) return;
    service._showCachedScooter(service.savedScooters[connection.id]);
  }

  @override
  void transportConnected(SessionConnection connection) {
    service._recordScooterInRange(connection.id);
    service._telemetry.prepare(_cachedTelemetry(service.savedScooters[connection.id]));
    service.addSavedScooter(connection.id);
  }

  @override
  Future<void> prepareIosWidget(SessionConnection connection) async {
    await HomeWidget.setAppGroupId('group.com.librescoot.app');
    if (!connection.isCurrent) return;
    passToWidget(scooterId: connection.id);
    service.log.info("Saved scooter ID to widget: ${connection.id}");
  }

  @override
  void wireTelemetry(SessionConnection connection, CharacteristicRepository repository) {
    service.updateController.bind(connection, repository);
    service.fileTransfers.bind(connection, repository);
    service.navigation.bind(connection, repository);
    service.actions.bind(connection, repository);
    service._telemetry.bind(connection, repository);
  }

  @override
  void readyMetadata(SessionConnection connection) {
    service.scooterName = service.savedScooters[connection.id]?.name;
    if (!connection.isCurrent) return;
    service.scooterColor = service.savedScooters[connection.id]?.color;
  }

  @override
  void ready(SessionConnection connection) {
    service.updateController.sessionReady();
    service._pollLocation();
    service.updateBackgroundService({
      "scooterName": service.savedScooters[connection.id]?.name,
      "scooterColor": service.savedScooters[connection.id]?.color,
      "lastPingInt": DateTime.now().millisecondsSinceEpoch,
    });
  }

  @override
  void disconnected(String? id) {
    service.updateController.invalidate();
    service.fileTransfers.unbind();
    service.navigation.invalidate();
    service.actions.invalidate();
    service._telemetry.invalidate();
    service.state = ScooterState.disconnected;
    if (id != null) service.updateScooterPing(id);
    // Telemetry has stopped, so nothing will carry the coalesced writes out.
    unawaited(SavedScooter.flushPendingWrites());
  }
}

CachedTelemetry _cachedTelemetry(SavedScooter? scooter) => CachedTelemetry(
    primarySOC: scooter?.lastPrimarySOC,
    secondarySOC: scooter?.lastSecondarySOC,
    cbbSOC: scooter?.lastCbbSOC,
    auxSOC: scooter?.lastAuxSOC,
    handlebarsLocked: scooter?.handlebarsLocked,
    isLibrescoot: scooter?.isLibrescoot,
    supportsHibernateFor: scooter?.supportsHibernateFor,
    supportsApnConfig: scooter?.supportsApnConfig,
    supportsAlarmControl: scooter?.supportsAlarmControl,
    supportsTripCounter: scooter?.supportsTripCounter,
    supportsTripExpunge: scooter?.supportsTripExpunge,
    supportsScheduledHibernation: scooter?.supportsScheduledHibernation,
    supportsBatteryKeepActive: scooter?.supportsBatteryKeepActive,
    capabilityGroups: scooter?.capabilityGroups);

bool _sameTripCounter(TripCounterSnapshot? a, TripCounterSnapshot b) =>
    a != null &&
    a.distanceMeters == b.distanceMeters &&
    a.ridingSeconds == b.ridingSeconds &&
    a.averageSpeedKph == b.averageSpeedKph &&
    a.resetPolicy == b.resetPolicy &&
    a.lastReset?.seconds == b.lastReset?.seconds &&
    a.lastResetReason == b.lastResetReason &&
    a.generation == b.generation &&
    a.status == b.status;

class _ServiceTelemetryEffects implements ScooterTelemetryEffects {
  _ServiceTelemetryEffects(this.service);
  final ScooterService service;

  @override
  void cachePatch(String scooterId, TelemetryCachePatch patch) {
    final saved = service.savedScooters[scooterId];
    if (saved == null) return;
    if (patch.primarySOC != null) saved.lastPrimarySOC = patch.primarySOC;
    if (patch.secondarySOC != null) saved.lastSecondarySOC = patch.secondarySOC;
    if (patch.cbbSOC != null) saved.lastCbbSOC = patch.cbbSOC;
    if (patch.auxSOC != null) saved.lastAuxSOC = patch.auxSOC;
    if (patch.handlebarsLocked != null) saved.handlebarsLocked = patch.handlebarsLocked;
    if (patch.isLibrescoot != null) saved.isLibrescoot = patch.isLibrescoot;
    if (patch.supportsHibernateFor != null) saved.supportsHibernateFor = patch.supportsHibernateFor;
    if (patch.supportsApnConfig != null) saved.supportsApnConfig = patch.supportsApnConfig;
    if (patch.supportsAlarmControl != null) saved.supportsAlarmControl = patch.supportsAlarmControl;
    if (patch.supportsTripCounter != null) saved.supportsTripCounter = patch.supportsTripCounter;
    if (patch.supportsTripExpunge != null) saved.supportsTripExpunge = patch.supportsTripExpunge;
    if (patch.supportsScheduledHibernation != null) {
      saved.supportsScheduledHibernation = patch.supportsScheduledHibernation;
    }
    if (patch.supportsBatteryKeepActive != null) {
      saved.supportsBatteryKeepActive = patch.supportsBatteryKeepActive;
    }
    if (patch.capabilityGroups != null) {
      saved.capabilityGroups = patch.capabilityGroups!;
    }
  }

  @override
  void ping(String scooterId) => service._pingScooter(scooterId);

  @override
  void changed(TelemetrySnapshot snapshot) {
    final scooterId = snapshot.scooterId;
    final odometer = snapshot.firmware.odometerMeters;
    final saved = scooterId == null ? null : service.savedScooters[scooterId];
    if (saved != null && odometer != null && saved.cachedOdometerMeters != odometer) {
      saved.cacheOdometer(odometer);
    }
    final trip = service._telemetry.tripCounter;
    if (saved != null && trip != null && !_sameTripCounter(saved.cachedTripCounter, trip)) {
      saved.cacheTripCounter(trip);
    }
    service._telemetryChanged();
    service.actions.telemetryChanged();
  }

  @override
  void firmwareIdentified(SessionConnection connection, FirmwareSnapshot firmware) {
    service.navigation.firmwareIdentified(connection, firmware);
  }

  @override
  void navigationChanged(bool? active) {
    service.navigation.navigationChanged(active);
  }

  @override
  void aggregateTransition(ScooterState? previous, ScooterState? next) {
    // The scooter turns its blinkers off as it goes to stand-by.
    if (next == ScooterState.standby && previous != next) service._showBlinkers(false, false);
    service._rearmKeylessOnPark(previous, next);
    service.actions.aggregateTransition(previous, next);
  }

  @override
  void probeFailed(String message, Object error, StackTrace stack) => service.log.warning(message, error, stack);
}

class _ServiceActionEffects implements ScooterActionEffects {
  _ServiceActionEffects(this.service);
  final ScooterService service;
  @override
  void blinked(bool left, bool right) => service._showBlinkers(left, right);

  @override
  void acknowledged(ActionEvent event) =>
      acknowledgeAppAction(event, readings: service._readingsFor(event.kind, event.scooterId));

  @override
  void handlebarWarning(HandlebarWarning warning) {
    service.log.warning(
        warning.didNotUnlock ? "Handlebars didn't unlock, sending warning" : "Handlebars didn't lock, sending warning");
    final connection = service._session.currentConnection;
    if (connection?.isCurrent != true ||
        connection!.id != warning.action.scooterId ||
        connection.generation != warning.action.generation) {
      return;
    }
    service._actionWarnings.add(warning);
  }

  @override
  void cooldownStarted() {
    // FlutterBackgroundService is the UI-isolate facade, not ServiceInstance.
    // Always retain the local cooldown, but never relay from the service isolate.
    if (!service.isInBackgroundService) {
      try {
        FlutterBackgroundService().invoke("autoUnlockCooldown");
      } catch (_) {}
    }
  }

  @override
  void rssiChanged(int value) {
    service.rssi = value;
    service.log.info('RSSI: $value dBm');
    // Cheap no-op unless a scan is due, and the keyless decision happens right
    // after this on the same poll.
    unawaited(service.refreshAutoUnlockAmbiguity());
  }

  @override
  void autoUnlockPendingChanged(bool pending) => service._keylessPendingChanged(pending);

  @override
  void autoUnlockRefused() => service.log.info(
      "Another scooter with auto-unlock may be in range, or no scan has finished yet, so proximity did not unlock");
  @override
  void failed(Object error, StackTrace stack) => service.log.warning('Action effect failed', error, stack);
}

void acknowledgeAppAction(ActionEvent event, {Future<EventReadings?>? readings}) {
  if (event.kind == EventType.lock || event.kind == EventType.unlock) HapticFeedback.heavyImpact();
  StatisticsHelper().logEvent(
      eventType: event.kind,
      scooterId: event.scooterId,
      source: event.source,
      soc1: event.primarySOC,
      soc2: event.secondarySOC,
      readings: readings,
      location: event.location == null ? null : LatLng(event.location!.latitude, event.location!.longitude));
}
