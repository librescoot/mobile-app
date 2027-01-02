import 'dart:async';
import 'package:scooter_core/actions.dart' as actions;
import 'dart:math' show Random, max;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_i18n/flutter_i18n.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:fluttertoast/fluttertoast.dart';
import 'package:local_auth/local_auth.dart';
import 'package:logging/logging.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:scooter_core/trip_counter.dart';

import 'package:unustasis/ui/dialogs/seat_warning.dart';
import 'package:unustasis/ui/widgets/leaves.dart';
import 'package:unustasis/ui/widgets/scooter_action_button.dart';
import 'package:unustasis/ui/widgets/onboarding_popups.dart';
import 'package:unustasis/ui/dialogs/battery_feature_announcement.dart';
import 'package:unustasis/ui/dialogs/handlebar_warning.dart';
import 'package:unustasis/ui/dialogs/handlebar_lock_guidance.dart';
import 'package:unustasis/ui/widgets/home_action_row.dart';
import 'package:unustasis/ui/theme/icomoon.dart';
import 'package:unustasis/ui/theme/theme_helper.dart';
import 'package:unustasis/ui/screens/onboarding_screen.dart';
import 'package:unustasis/ui/scooter_look.dart';
import 'package:unustasis/scooter_service.dart';
import 'package:unustasis/feature_flags.dart';
import 'package:unustasis/domain/alarm_status.dart';
import 'package:unustasis/domain/saved_scooter.dart';
import 'package:unustasis/domain/scooter_colors.dart';
import 'package:unustasis/domain/scooter_state.dart';
import 'package:unustasis/domain/scooter_vehicle_state.dart';
import 'package:unustasis/domain/scooter_power_state.dart';
import 'package:unustasis/ui/widgets/scooter_3d/scooter_3d_visual.dart';
import 'package:unustasis/ui/widgets/scooter_surprise.dart';
import 'package:unustasis/ui/widgets/state_circle.dart';
import 'package:unustasis/ui/screens/battery_screen.dart';
import 'package:unustasis/ui/screens/scooter_screen.dart';
import 'package:unustasis/ui/screens/settings_screen.dart';
import 'package:unustasis/ui/screens/support_screen.dart';
import 'package:unustasis/ui/sheets/control_sheet.dart';
import 'package:unustasis/ui/widgets/snowfall.dart';
import 'package:unustasis/ui/widgets/clouds.dart';
import 'package:unustasis/ui/widgets/grassscape.dart';
import 'package:unustasis/ui/screens/navigation_screen.dart';
import 'package:unustasis/ui/screens/trip_counter_screen.dart';
import 'package:unustasis/ui/dialogs/librescoot_notice.dart';

class HomeScreen extends StatefulWidget {
  final bool? forceOpen;
  final bool batteryTrackerEnabled;
  const HomeScreen({this.forceOpen, this.batteryTrackerEnabled = sunshineBatteryRegistrationEnabled, super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final log = Logger('HomeScreen');
  bool _hazards = false;
  OverlayEntry? _lockGuidance;
  bool _lockGuidanceBackgrounded = false;
  ScooterService? _warningService;
  StreamSubscription<actions.HandlebarWarning>? _warningSubscription;
  ScooterService? _librescootService;
  bool _librescootNoticeHandled = false;
  bool _librescootNoticeRunning = false;
  bool _connectionNoticesRunning = false;
  bool _batteryNoticeHandled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final service = context.read<ScooterService>();
    if (!identical(service, _librescootService)) {
      _librescootService?.removeListener(_onScooterChanged);
      _librescootService = service;
      service.addListener(_onScooterChanged);
    }
    if (identical(service, _warningService)) return;
    _warningSubscription?.cancel();
    _dismissLockGuidance();
    _warningService = service;
    _warningSubscription = service.actionWarnings.listen((warning) {
      if (!mounted) return;
      if (warning.didNotUnlock) {
        _dismissLockGuidance();
        showHandlebarWarning();
      } else {
        if (_lockGuidanceBackgrounded) return;
        _dismissLockGuidance();
        final entry = OverlayEntry(
            builder: (_) => Positioned(
                  left: 16,
                  right: 16,
                  bottom: 16,
                  child: SafeArea(
                      child: HandlebarLockGuidance(
                    service: service,
                    action: warning.action,
                    onDismiss: _dismissLockGuidance,
                  )),
                ));
        _lockGuidance = entry;
        Overlay.of(context).insert(entry);
      }
    }, onDone: _dismissLockGuidance);
  }

  void _dismissLockGuidance() {
    final entry = _lockGuidance;
    _lockGuidance = null;
    entry?.remove();
    entry?.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Match runtime backgrounding: transient inactive (e.g. biometrics) is not
    // departure. Home owns even inserted entries whose child has not mounted.
    if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused) {
      _lockGuidanceBackgrounded = true;
      _dismissLockGuidance();
      // Telemetry writes are coalesced; leaving the foreground is the moment
      // to make sure the last one is not still waiting on its window.
      unawaited(SavedScooter.flushPendingWrites());
    } else if (state == AppLifecycleState.resumed) {
      _lockGuidanceBackgrounded = false;
      _onScooterChanged();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dismissLockGuidance();
    _warningSubscription?.cancel();
    _librescootService?.removeListener(_onScooterChanged);
    // The tree going away is the last chance to persist coalesced telemetry.
    unawaited(SavedScooter.flushPendingWrites());
    super.dispose();
  }

  double _navigationDragDistance = 0;

  // Seasonal
  bool _snowing = false;
  bool _forceHover = false;
  bool _spring = false;
  bool _fall = false;
  String? _surpriseScooterId;

  @override
  void initState() {
    super.initState();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _lockGuidanceBackgrounded = lifecycle == AppLifecycleState.hidden || lifecycle == AppLifecycleState.paused;
    WidgetsBinding.instance.addObserver(this);
    _startupNoticesReady = widget.forceOpen == true;
    if (widget.forceOpen != true) {
      log.fine("Redirecting or starting");
      redirectOrStart();
    }
  }

  Future<void> _startSeasonal() async {
    SharedPreferencesAsync prefs = SharedPreferencesAsync();
    if (await prefs.getBool("seasonal") ?? true) {
      switch (DateTime.now().month) {
        case 12:
          // December, snow season!
          setState(() => _snowing = true);
        case 4:
          if (DateTime.now().day == 1) {
            // April fools calls for flying scooters!
            setState(() => _forceHover = true);
          } else {
            // Easter season, place some easter eggs!
            setState(() => _spring = true);
          }
        case 10:
          // October, it's fall by day and halloween by night
          setState(() => _fall = true);
        // who knows what else might be in the future?
      }
    }
  }

  bool _notificationFlowRunning = false;
  bool _startupNoticesReady = false;

  Future<void> _showNotifications() async {
    if (_notificationFlowRunning || !mounted) return;
    _notificationFlowRunning = true;
    try {
      await showServerNotifications(context);
    } catch (error, stack) {
      log.warning('Could not show startup announcements', error, stack);
    } finally {
      _notificationFlowRunning = false;
      _startupNoticesReady = true;
      if (mounted) await _maybeShowConnectionNotices();
    }
  }

  void _onScooterChanged() {
    unawaited(_maybeShowConnectionNotices());
  }

  bool get _canShowConnectionNotice =>
      mounted &&
      !_lockGuidanceBackgrounded &&
      (ModalRoute.of(context)?.isCurrent ?? false) &&
      context.read<ScooterService>().connected;

  Future<void> _maybeShowConnectionNotices() async {
    if (!_startupNoticesReady ||
        _notificationFlowRunning ||
        _connectionNoticesRunning ||
        _librescootNoticeRunning ||
        !_canShowConnectionNotice) {
      return;
    }
    _connectionNoticesRunning = true;
    try {
      if (!_batteryNoticeHandled) {
        _batteryNoticeHandled = await showBatteryFeatureAnnouncement(context,
            enabled: widget.batteryTrackerEnabled, canShow: () => _canShowConnectionNotice);
      }
      if (_canShowConnectionNotice) await _maybeShowLibrescootNotice();
    } catch (error, stack) {
      log.warning('Could not show connection announcements', error, stack);
    } finally {
      _connectionNoticesRunning = false;
    }
  }

  Future<void> _maybeShowLibrescootNotice() async {
    if (!_startupNoticesReady ||
        _notificationFlowRunning ||
        _librescootNoticeHandled ||
        _librescootNoticeRunning ||
        !mounted) {
      return;
    }
    _librescootNoticeRunning = true;
    try {
      final service = context.read<ScooterService>();
      final verdict = service.identity.isLibrescoot;
      if (verdict == null) return;
      if (verdict == true) {
        // Already on Librescoot; do not show.
        _librescootNoticeHandled = true;
        await LibrescootNotice.markSeen();
        return;
      }
      final hasLibrescootScooter = service.savedScooters.values.any((s) => s.isLibrescoot == true);
      if (await LibrescootNotice.alreadySeen()) {
        _librescootNoticeHandled = true;
        return;
      }
      if (!LibrescootNotice.shouldShow(
        connected: service.connected,
        isLibrescoot: verdict,
        systemCanAnswer: service.vehicle.systemCanAnswer,
        alreadySeen: false,
        hasLibrescootScooter: hasLibrescootScooter,
      )) {
        if (hasLibrescootScooter) {
          // Already a Librescoot rider; do not show. Mark it so it stays that
          // way if the saved scooter is removed later.
          _librescootNoticeHandled = true;
          await LibrescootNotice.markSeen();
        }
        return;
      }
      if (!mounted) return;
      _librescootNoticeHandled = true;
      await LibrescootNotice.markSeen();
      if (!mounted) return;
      await showLibrescootNotice(context, fromStockScooter: true);
    } finally {
      _librescootNoticeRunning = false;
    }
  }

  void _flashHazards(int times) async {
    setState(() {
      _hazards = true;
    });
    await Future.delayed(Duration(milliseconds: 600 * times));
    setState(() {
      _hazards = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final bool showRideMetrics = context.select<ScooterService, bool>(_showsRideMetrics);
    final blinkers = context.select<ScooterService, ({bool left, bool right})>((service) {
      try {
        return (left: service.blinkerLeft, right: service.blinkerRight);
      } on NoSuchMethodError {
        return (left: false, right: false);
      }
    });
    final navigationAvailable = context.select<ScooterService, bool>(
      (service) => service.identity.supportsNavigation == true,
    );
    final largeScreen = MediaQuery.sizeOf(context).shortestSide >= 600;
    final cornerInset = largeScreen ? 24.0 : 8.0;
    final cornerTop = largeScreen ? 16.0 : 0.0;
    final selectedScooterId = context.select<ScooterService, String?>((service) {
      try {
        return service.selectedScooterId ?? service.currentScooterId;
      } on NoSuchMethodError {
        return service.currentScooterId;
      }
    });
    final look = context.select(
      (ScooterService service) =>
          service.savedScooters[selectedScooterId]?.colorSelection ??
          ScooterColorSelection(service.identity.color ?? 1),
    );
    // Resolved once per build: provider forbids select() from nested builders.
    final ({AlarmStatus? status, bool unsupported, bool temporaryDisarm}) alarm =
        context.select<ScooterService, ({AlarmStatus? status, bool unsupported, bool temporaryDisarm})>((service) => (
              status: service.vehicle.alarmStatus,
              unsupported: service.identity.supportsAlarmControl == false,
              temporaryDisarm: service.identity.supportsTemporaryAlarmDisarm,
            ));
    final triggeredAlarm = alarm.status != null && alarm.status!.isTriggered ? alarm.status : null;
    final eclipseBackdrop = triggeredAlarm == null &&
        ((look.paint == null && look.color == 7) ||
            (selectedScooterId != null && _surpriseScooterId == selectedScooterId));
    // Firmware that reports no alarm command category cannot be commanded, so
    // the button must not pretend. Unknown counts as available: the alarm is
    // sounding now, and a rejected command reports itself on the button.
    final stoppableAlarm = alarm.unsupported ? null : triggeredAlarm;
    final alarmActionLabel = FlutterI18n.translate(context, alarm.temporaryDisarm ? 'alarm_disarm' : 'alarm_stop');
    return Scaffold(
      extendBodyBehindAppBar: true,
      body: AnnotatedRegion<SystemUiOverlayStyle>(
        value:
            (Theme.of(context).brightness == Brightness.dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
                .copyWith(
          statusBarColor: Colors.transparent,
          systemNavigationBarColor: Colors.transparent,
        ),
        child: Container(
          decoration: BoxDecoration(
            color: Theme.of(context).scaffoldBackgroundColor,
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              if (_fall && !context.isDarkMode)
                LeavesBackground(
                  backgroundColor: Colors.transparent,
                  leafColors: const [
                    Color(0xFF8B4000), // brown
                    Color(0xFFFF8C00), // dark orange
                    Color(0xFFFFC107), // amber
                    Color(0xFFB7410E), // russet
                  ],
                  leafCount: 15,
                ),
              if (_snowing)
                SnowfallBackground(
                  backgroundColor: Colors.transparent,
                  snowflakeColor:
                      context.isDarkMode ? Colors.white.withValues(alpha: 0.15) : Colors.black.withValues(alpha: 0.05),
                ),
              // Selector, not watch: a watch here subscribes the whole home
              // tree to every telemetry notification for a decoration's fade.
              if (_fall && context.isDarkMode)
                Selector<ScooterService, bool>(
                  selector: (context, service) => service.connected,
                  builder: (context, connected, child) => AnimatedOpacity(
                    opacity: connected ? 1.0 : 0.5,
                    duration: Duration(milliseconds: 500),
                    child: child,
                  ),
                  child: Clouds(),
                ),
              if (_spring)
                Selector<ScooterService, bool>(
                  selector: (context, service) => service.connected,
                  builder: (context, connected, child) => AnimatedOpacity(
                    opacity: connected ? 1.0 : 0.0,
                    duration: Duration(milliseconds: 500),
                    child: child,
                  ),
                  child: GrassScape(),
                ),
              GestureDetector(
                behavior: HitTestBehavior.translucent,
                onVerticalDragStart: navigationAvailable ? (_) => _navigationDragDistance = 0 : null,
                onVerticalDragUpdate: navigationAvailable
                    ? (details) {
                        _navigationDragDistance =
                            (_navigationDragDistance - details.delta.dy).clamp(0, double.infinity);
                      }
                    : null,
                onVerticalDragEnd: navigationAvailable
                    ? (details) {
                        final velocity = details.primaryVelocity ?? 0;
                        if (_navigationDragDistance >= 96 || (_navigationDragDistance >= 48 && velocity < -500)) {
                          _openNavigationSheet();
                        }
                        _navigationDragDistance = 0;
                      }
                    : null,
                onVerticalDragCancel: navigationAvailable ? () => _navigationDragDistance = 0 : null,
                child: SafeArea(
                  child: Stack(
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 40, bottom: 20),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.max,
                          children: [
                            Expanded(
                              child: Stack(
                                alignment: Alignment.center,
                                fit: StackFit.expand,
                                children: [
                                  // A sounding alarm needs the circle in either
                                  // theme; otherwise it stays a dark-mode flourish.
                                  if (context.isDarkMode || triggeredAlarm != null || eclipseBackdrop)
                                    IgnorePointer(
                                      child: StateCircle(
                                        connected: context.select((ScooterService service) => service.connected),
                                        scooterState: context.select((ScooterService service) => service.state),
                                        scanning: context.select((ScooterService service) => service.scanning),
                                        halloween: _fall,
                                        fall: false,
                                        alarm: triggeredAlarm != null,
                                        eclipse: eclipseBackdrop,
                                      ),
                                    ),
                                  ScooterSurprise(
                                    key: ValueKey(selectedScooterId),
                                    look: _forceHover ? const ScooterColorSelection(9) : look,
                                    enabled: context.select(
                                      (ScooterService service) => service.state != ScooterState.disconnected,
                                    ),
                                    onChanged: (color) {
                                      if (!mounted) return;
                                      setState(() => _surpriseScooterId = color == 7 ? selectedScooterId : null);
                                    },
                                    builder: (context, look) => Scooter3DVisual(
                                      color: look.color,
                                      paint: look.paint,
                                      state: context.select((ScooterService service) => service.state),
                                      scanning: context.select((ScooterService service) => service.scanning),
                                      blinkerLeft: _hazards || blinkers.left,
                                      blinkerRight: _hazards || blinkers.right,
                                      plate: librescootPlate,
                                      winter: _snowing,
                                      halloween: _fall && context.isDarkMode,
                                      handlebarLocked: context.select(
                                        (ScooterService service) => service.vehicle.handlebarsLocked == true,
                                      ),
                                      seatOpen: context.select(
                                        (ScooterService service) => service.vehicle.seatClosed == false,
                                      ),
                                      primaryBattery: context.select(
                                        (ScooterService service) => service.batteriesInstalled.primary,
                                      ),
                                      secondaryBattery: context.select(
                                        (ScooterService service) => service.batteriesInstalled.secondary,
                                      ),
                                      interactive: true,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
                              child: Material(
                                color: Colors.transparent,
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(8),
                                  onTap: () => Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (context) => const ScooterScreen(),
                                    ),
                                  ),
                                  // // Hidden for stable release, but useful for various debugging
                                  // onLongPress: () {
                                  //   Navigator.push(
                                  //     context,
                                  //     MaterialPageRoute(
                                  //       builder: (context) => const LsKeycardScreen(),
                                  //     ),
                                  //   );
                                  // },
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const SizedBox(width: 34),
                                      ConstrainedBox(
                                        constraints: BoxConstraints(
                                          maxWidth: MediaQuery.sizeOf(context).width - 120,
                                        ),
                                        child: Text(
                                          context.select<ScooterService, String?>(
                                                (service) => service.identity.name,
                                              ) ??
                                              FlutterI18n.translate(context, "stats_no_name"),
                                          style: Theme.of(context).textTheme.headlineLarge?.copyWith(height: 1.1),
                                          textAlign: TextAlign.center,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      SizedBox(
                                        width: 34,
                                        child: Align(
                                          alignment: Alignment.centerRight,
                                          child: Icon(
                                            Icons.swap_horiz_rounded,
                                            size: 24,
                                            color: Theme.of(context).colorScheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            const StatusText(),
                            if (!showRideMetrics &&
                                context.select<ScooterService, String?>((service) => service.identity.name) != null &&
                                context.select<ScooterService, String?>((service) => service.identity.name) !=
                                    FlutterI18n.translate(context, "stats_no_name"))
                              Material(
                                color: Colors.transparent,
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(8),
                                  onTap: () => Navigator.push(
                                    context,
                                    MaterialPageRoute(builder: (_) => const BatteryScreen()),
                                  ),
                                  child: DashboardBatterySummary(
                                    primarySOC: context.select<ScooterService, int?>(
                                      (service) => service.batteriesInstalled.primary ? service.battery.primarySOC : null,
                                    ),
                                    secondarySOC: context.select<ScooterService, int?>(
                                      (service) =>
                                          service.batteriesInstalled.secondary ? service.battery.secondarySOC : null,
                                    ),
                                    dataIsOld: context.select<ScooterService, DateTime?>(
                                              (service) => service.identity.lastPing,
                                            ) ==
                                            null ||
                                        context
                                                .select<ScooterService, DateTime?>(
                                                  (service) => service.identity.lastPing,
                                                )!
                                                .difference(DateTime.now())
                                                .inMinutes
                                                .abs() >
                                            5,
                                  ),
                                ),
                              ),
                            if (showRideMetrics)
                              Selector<ScooterService, _DashboardMetricsData>(
                                selector: (context, service) => (
                                  odometerMeters: service.odometerMeters ?? service.cachedOdometerMeters,
                                  trip: service.tripCounter ?? service.cachedTripCounter,
                                  primarySOC: service.batteriesInstalled.primary ? service.battery.primarySOC : null,
                                  secondarySOC:
                                      service.batteriesInstalled.secondary ? service.battery.secondarySOC : null,
                                  dataIsOld: service.identity.lastPing == null ||
                                      service.identity.lastPing!.difference(DateTime.now()).inMinutes.abs() > 5,
                                ),
                                builder: (context, metrics, _) => DashboardMetricsSummary(
                                  odometerMeters: metrics.odometerMeters,
                                  trip: metrics.trip,
                                  primarySOC: metrics.primarySOC,
                                  secondarySOC: metrics.secondarySOC,
                                  dataIsOld: metrics.dataIsOld,
                                  onRideTap: () => Navigator.push(
                                    context,
                                    MaterialPageRoute(builder: (_) => const TripCounterScreen()),
                                  ),
                                  onRangeTap: () => Navigator.push(
                                    context,
                                    MaterialPageRoute(builder: (_) => const BatteryScreen()),
                                  ),
                                ),
                              ),
                            const SizedBox(height: 8),
                            HomeActionRow(
                              leading: const SeatButton(),
                              primary: Selector<ScooterService,
                                  ({ScooterState? state, bool armed, bool paused, DateTime? pendingSince})>(
                                selector: (context, service) => (
                                  state: service.state,
                                  armed: service.autoUnlock,
                                  paused: service.keylessPaused,
                                  pendingSince: service.keylessPendingSince,
                                ),
                                builder: (context, keyless, _) {
                                  final state = keyless.state;
                                  // Keyless only owns the button while unlocking
                                  // is the action on offer; an unlocked scooter
                                  // reads as a plain Lock button.
                                  final keylessShown = keyless.armed && showsKeylessAction(state);
                                  final alarm = stoppableAlarm;
                                  return ScooterPowerButton(
                                    holdDuration: alarm == null && state != null
                                        ? const Duration(milliseconds: 600)
                                        : const Duration(milliseconds: 800),
                                    action: alarm != null
                                        ? context.read<ScooterService>().disarmAlarm
                                        : state != null && state.isReadyForLockChange
                                            ? (state.isOn
                                                ? () async {
                                                    final service = context.read<ScooterService>();
                                                    try {
                                                      if (!await lockWithSeatConfirmation(context, service)) return;
                                                      if (!context.mounted) return;
                                                      if (service.hazardLocking) {
                                                        _flashHazards(1);
                                                      }
                                                    } catch (e, stack) {
                                                      log.severe(
                                                        "Could not lock scooter",
                                                        e,
                                                        stack,
                                                      );
                                                      if (context.mounted) {
                                                        Fluttertoast.showToast(
                                                          msg: e.toString(),
                                                        );
                                                      }
                                                    }
                                                  }
                                                : (state == ScooterState.standby
                                                    ? () async {
                                                        try {
                                                          await context.read<ScooterService>().unlock();
                                                          if (context.mounted &&
                                                              context.read<ScooterService>().hazardLocking) {
                                                            _flashHazards(2);
                                                          }
                                                        } catch (e, stack) {
                                                          log.warning("Could not unlock scooter", e, stack);
                                                          if (context.mounted) {
                                                            Fluttertoast.showToast(
                                                              msg: FlutterI18n.translate(context, "home_unlock_failed"),
                                                            );
                                                          }
                                                        }
                                                      }
                                                    : () async {
                                                        try {
                                                          await context.read<ScooterService>().wakeUpAndUnlock();
                                                          if (context.mounted &&
                                                              context.read<ScooterService>().hazardLocking) {
                                                            _flashHazards(2);
                                                          }
                                                        } catch (e, stack) {
                                                          log.warning("Could not wake and unlock scooter", e, stack);
                                                          if (context.mounted) {
                                                            Fluttertoast.showToast(
                                                              msg: FlutterI18n.translate(context, "home_unlock_failed"),
                                                            );
                                                          }
                                                        }
                                                      }))
                                            : null,
                                    icon: alarm != null
                                        ? Icons.notifications_active_rounded
                                        : state != null && state.isOn
                                            ? Icons.lock_outline
                                            : Icons.lock_open,
                                    label: alarm != null
                                        ? alarmActionLabel
                                        : state != null && state.isOn
                                            ? FlutterI18n.translate(context, "home_lock_button")
                                            : FlutterI18n.translate(context, "home_unlock_button"),
                                    instruction: alarm != null
                                        ? alarmActionLabel
                                        : state != null && state.isOn
                                            ? FlutterI18n.translate(context, "home_hold_to_lock")
                                            : FlutterI18n.translate(context, "home_hold_to_unlock"),
                                    // Keyless rides on the unlock button: a spinner
                                    // while it watches, and a tap suspends it.
                                    keylessArmed: alarm == null && keylessShown,
                                    keylessPaused: keyless.paused,
                                    keylessPendingSince: alarm == null && keylessShown ? keyless.pendingSince : null,
                                    keylessActiveLabel: FlutterI18n.translate(context, "home_keyless_active"),
                                    keylessCountingLabel: FlutterI18n.translate(context, "home_keyless_tap_to_stop"),
                                    keylessPausedLabel: FlutterI18n.translate(context, "home_keyless_paused"),
                                    onTap: alarm != null
                                        ? () async {
                                            try {
                                              await context.read<ScooterService>().disarmAlarm();
                                            } catch (e, stack) {
                                              log.warning('Could not stop the alarm', e, stack);
                                              if (context.mounted) {
                                                Fluttertoast.showToast(
                                                  msg: FlutterI18n.translate(context, "alarm_stop_failed"),
                                                );
                                              }
                                            }
                                          }
                                        : keylessShown
                                            ? () {
                                                final paused = !keyless.paused;
                                                context.read<ScooterService>().setKeylessPaused(paused);
                                                Fluttertoast.showToast(
                                                  msg: FlutterI18n.translate(
                                                    context,
                                                    paused ? "home_keyless_paused" : "home_keyless_active",
                                                  ),
                                                );
                                              }
                                            : null,
                                  );
                                },
                              ),
                              trailing: Selector<ScooterService, ({bool scanning, bool connected})>(
                                selector: (context, service) => (
                                  scanning: service.scanning,
                                  connected: service.connected,
                                ),
                                builder: (context, state, _) {
                                  return ScooterActionButton(
                                    onPressed: !state.scanning
                                        ? () {
                                            if (!state.connected) {
                                              log.info(
                                                "Manually reconnecting...",
                                              );
                                              try {
                                                context.read<ScooterService>().start();
                                              } catch (e, stack) {
                                                log.severe(
                                                  "Reconnect button failed",
                                                  e,
                                                  stack,
                                                );
                                              }
                                            } else {
                                              showModalBottomSheet<void>(
                                                context: context,
                                                showDragHandle: true,
                                                isScrollControlled: true,
                                                builder: (BuildContext context) {
                                                  return ControlSheet();
                                                },
                                              );
                                            }
                                          }
                                        : null,
                                    icon: !state.connected ? Icons.refresh_rounded : Icons.tune_rounded,
                                    label: !state.connected
                                        ? FlutterI18n.translate(
                                            context,
                                            "home_reconnect_button",
                                          )
                                        : FlutterI18n.translate(
                                            context,
                                            "home_controls_button",
                                          ),
                                  );
                                },
                              ),
                            ),
                            _navigationCue(navigationAvailable),
                          ],
                        ),
                      ),
                      Positioned(
                        top: cornerTop,
                        left: cornerInset,
                        child: _cornerAction(
                          icon: Icons.help_outline,
                          tooltip: FlutterI18n.translate(context, "stats_title_support"),
                          onPressed: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) => const SupportScreen(),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: cornerTop,
                        right: cornerInset,
                        child: _cornerAction(
                          icon: Icons.settings_outlined,
                          tooltip: FlutterI18n.translate(context, "stats_title_settings"),
                          onPressed: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) => const SettingsScreen(),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _cornerAction({required IconData icon, required String tooltip, required VoidCallback onPressed}) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(icon),
    );
  }

  /// Whether this scooter has ride data worth showing.
  ///
  /// Cached values count while the scooter has not denied the capability: an
  /// offline scooter still shows what it last reported. A scooter that reports
  /// no trip counter at all (stock firmware, or a librescoot nRF whose system
  /// went back to stock) drops the row instead of advertising the values its
  /// librescoot past left behind.
  static bool _showsRideMetrics(ScooterService service) {
    if (service.tripCounter != null) return true;
    if (service.tripCounterSupported == false) return false;
    return service.cachedTripCounter != null;
  }

  Widget _navigationCue(bool navigationAvailable) {
    return Visibility(
      key: const ValueKey('home-navigation-cue'),
      visible: navigationAvailable,
      maintainAnimation: true,
      maintainSize: true,
      maintainState: true,
      child: Semantics(
        button: true,
        label: FlutterI18n.translate(context, 'nav_title'),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _openNavigationSheet,
          child: SizedBox(
            width: double.infinity,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.keyboard_arrow_up_rounded,
                    size: 22,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                  Text(
                    FlutterI18n.translate(context, 'home_navigation_hint'),
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _openNavigationSheet() {
    if (context.read<ScooterService>().identity.supportsNavigation != true) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (context) => const FractionallySizedBox(
        heightFactor: 0.9,
        child: NavigationScreen(embedded: true),
      ),
    );
  }

  void showHandlebarWarning() {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const HandlebarWarning(),
    );
  }

  void redirectOrStart() async {
    List<String> ids = await context.read<ScooterService>().getSavedScooterIds();
    log.info("Saved scooters: $ids");
    if (mounted && ids.isEmpty && !kDebugMode) {
      FlutterNativeSplash.remove();
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(builder: (context) => const OnboardingScreen()),
      );
    } else {
      // already onboarded, set up and proceed with home page
      _startSeasonal();
      // start the scooter service if we're not coming from onboarding
      if (mounted && context.read<ScooterService>().currentScooterId == null) {
        context.read<ScooterService>().start();
      }
    }
    if ((await SharedPreferencesAsync().getBool("biometrics") ?? false) && mounted) {
      context.read<ScooterService>().optionalAuth = false;
      final LocalAuthentication auth = LocalAuthentication();
      try {
        final bool didAuthenticate = await auth.authenticate(
          localizedReason: FlutterI18n.translate(context, "biometrics_message"),
        );
        if (!mounted) return;
        if (!didAuthenticate) {
          Fluttertoast.showToast(
            msg: FlutterI18n.translate(context, "biometrics_failed"),
          );
          Navigator.of(context).pop();
          SystemNavigator.pop();
          return;
        } else {
          context.read<ScooterService>().optionalAuth = true;
        }
      } catch (e, stack) {
        log.info("Biometrics failed", e, stack);

        Fluttertoast.showToast(
          msg: FlutterI18n.translate(context, "biometrics_failed"),
        );
        Navigator.of(context).pop();

        SystemNavigator.pop();
        return;
      }
    } else {
      if (mounted) context.read<ScooterService>().optionalAuth = true;
    }
    if (mounted && ids.isNotEmpty) await _showNotifications();
  }
}

class SeatButton extends StatelessWidget {
  const SeatButton({super.key});

  @override
  Widget build(BuildContext context) {
    return Selector<ScooterService, ({bool? seatClosed, ScooterState? state})>(
      selector: (context, service) => (seatClosed: service.vehicle.seatClosed, state: service.state),
      builder: (context, data, _) {
        return ScooterActionButton(
          onPressed: context.select((ScooterService service) => service.connected) &&
                  data.state != null &&
                  data.seatClosed == true &&
                  context.select(
                        (ScooterService service) => service.scanning,
                      ) ==
                      false &&
                  data.state!.isReadyForSeatOpen == true
              ? context.read<ScooterService>().openSeat
              : null,
          label: data.seatClosed == false
              ? FlutterI18n.translate(context, "home_seat_button_open")
              : FlutterI18n.translate(context, "home_seat_button_closed"),
          icon: data.seatClosed == false ? Icomoon.seat_open : Icomoon.seat_closed,
          iconColor: data.seatClosed == false ? Theme.of(context).colorScheme.error : null,
          holdToTrigger: true,
          holdDuration: const Duration(milliseconds: 400),
          holdInstruction: FlutterI18n.translate(context, "home_hold_to_open_seat"),
        );
      },
    );
  }
}

typedef _DashboardMetricsData = ({
  int? odometerMeters,
  TripCounterSnapshot? trip,
  int? primarySOC,
  int? secondarySOC,
  bool dataIsOld,
});

class DashboardMetricsSummary extends StatelessWidget {
  const DashboardMetricsSummary({
    required this.odometerMeters,
    required this.trip,
    required this.primarySOC,
    required this.secondarySOC,
    required this.dataIsOld,
    required this.onRideTap,
    required this.onRangeTap,
    super.key,
  });

  final int? odometerMeters;
  final TripCounterSnapshot? trip;

  /// In percent, null for an empty slot.
  final int? primarySOC, secondarySOC;
  final bool dataIsOld;
  final VoidCallback onRideTap;
  final VoidCallback onRangeTap;

  IconData _batteryIcon(int soc) {
    if (soc <= 0) return Icons.battery_0_bar_rounded;
    if (soc < 30) return Icons.battery_2_bar_rounded;
    if (soc < 55) return Icons.battery_4_bar_rounded;
    if (soc < 80) return Icons.battery_5_bar_rounded;
    return Icons.battery_full_rounded;
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final accent = dataIsOld ? colors.onSurfaceVariant : colors.primary;
    final socs = [primarySOC, secondarySOC].nonNulls;
    final range = socs.isEmpty ? null : (socs.fold<int>(0, (total, soc) => total + soc) * 0.45).round();
    final tripValue = trip == null ? '—' : (trip!.distanceMeters / 1000).toStringAsFixed(1);
    final odometerValue = odometerMeters == null ? '—' : (odometerMeters! / 1000).toStringAsFixed(1);
    final ridingTime = trip == null
        ? '—'
        : trip!.ridingSeconds < 3600
            ? '${trip!.ridingSeconds ~/ 60}m'
            : '${trip!.ridingSeconds ~/ 3600}h ${(trip!.ridingSeconds % 3600) ~/ 60}m';
    final tripDistance = tripValue == '—' ? tripValue : '$tripValue km';
    final odometer = odometerValue == '—' ? odometerValue : '$odometerValue km';
    final numberStyle = Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold);
    final unitStyle = Theme.of(context).textTheme.labelMedium?.copyWith(color: colors.onSurfaceVariant);
    // Glyph and number sizes share one baseline, so the optical centre of a
    // glyph is matched to the optical centre of the digits beside it. Digits
    // sit centred on roughly 0.36 em above the baseline in the app's fonts.
    final numberSize = numberStyle?.fontSize ?? 16;
    const iconSize = 18.0;
    double glyphBaseline(double size) => size / 2 + numberSize * 0.3635;

    // Material icon glyphs are drawn in a square whose bottom is the baseline,
    // so an icon font reports no usable baseline. State one that matches the
    // digits it sits next to and baseline-aligned rows line everything up.
    Widget glyph(IconData icon, {double size = iconSize}) => _GlyphBaseline(
          baseline: glyphBaseline(size),
          child: Icon(icon, size: size, color: accent),
        );

    // Google's Material Symbols artwork for the ride metrics lives in
    // assets/icons/material-symbols.
    Widget symbol(String name, {double size = iconSize}) => _GlyphBaseline(
          baseline: glyphBaseline(size),
          child: SvgPicture.asset(
            'assets/icons/material-symbols/$name.svg',
            width: size,
            height: size,
            colorFilter: ColorFilter.mode(accent, BlendMode.srcIn),
          ),
        );

    Widget chevron() => _GlyphBaseline(
          baseline: glyphBaseline(20),
          child: Icon(Icons.chevron_right_rounded, size: 20, color: colors.onSurfaceVariant),
        );

    // The chevron hangs off the right edge, so the same width is reserved on the
    // left and the readouts centre like the scooter name above them.
    const chevronInset = 22.0;

    List<Widget> readout(String value, {String? unit}) => [
          Text(value, style: numberStyle),
          if (unit != null && value != '—') ...[
            const SizedBox(width: 3),
            Text(unit, style: unitStyle),
          ],
        ];

    List<Widget> duration() {
      if (trip == null) return readout('—');
      final hours = trip!.ridingSeconds ~/ 3600;
      final minutes = (trip!.ridingSeconds % 3600) ~/ 60;
      return [
        if (hours > 0) ...[
          Text('$hours', style: numberStyle),
          Text('h', style: unitStyle),
          const SizedBox(width: 5),
        ],
        Text('$minutes', style: numberStyle),
        Text('m', style: unitStyle),
      ];
    }

    List<Widget> battery(int? soc) => [
          glyph(soc == null ? Icons.battery_unknown_outlined : _batteryIcon(soc)),
          const SizedBox(width: 3),
          Text(soc == null ? '—' : '$soc', style: numberStyle),
          if (soc != null) Text('%', style: unitStyle),
        ];

    Widget metricRow({
      required String semanticsLabel,
      required VoidCallback onTap,
      required Widget child,
    }) =>
        Semantics(
          button: true,
          label: semanticsLabel,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: onTap,
              child: SizedBox(width: double.infinity, height: 38, child: child),
            ),
          ),
        );

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          metricRow(
            semanticsLabel:
                '${FlutterI18n.translate(context, 'ride.current_trip')}: $tripDistance, ${FlutterI18n.translate(context, 'trip_riding_time')}: $ridingTime, ${FlutterI18n.translate(context, 'ride.odometer')}: $odometer',
            onTap: onRideTap,
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    const SizedBox(width: chevronInset),
                    symbol('pin_road_2'),
                    const SizedBox(width: 5),
                    ...readout(tripValue, unit: 'km'),
                    const SizedBox(width: 14),
                    symbol('pace'),
                    const SizedBox(width: 5),
                    ...duration(),
                    const SizedBox(width: 14),
                    symbol('distance'),
                    const SizedBox(width: 5),
                    ...readout(odometerValue, unit: 'km'),
                    const SizedBox(width: 2),
                    chevron(),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          metricRow(
            semanticsLabel:
                '${socs.map((soc) => '$soc%').join(', ')}; ${FlutterI18n.translate(context, 'stats_estimated_range')}: ${range == null ? '—' : '$range km'}',
            onTap: onRangeTap,
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    const SizedBox(width: chevronInset),
                    ...battery(primarySOC),
                    if (secondarySOC != null) ...[
                      const SizedBox(width: 12),
                      ...battery(secondarySOC),
                    ],
                    const SizedBox(width: 28),
                    symbol('route'),
                    const SizedBox(width: 5),
                    ...readout(range == null ? '—' : '≈$range', unit: 'km'),
                    const SizedBox(width: 2),
                    chevron(),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Gives a glyph a baseline, so it can sit in a baseline-aligned row next to
/// text. Icon fonts and SVGs have no text baseline of their own.
class _GlyphBaseline extends SingleChildRenderObjectWidget {
  const _GlyphBaseline({required this.baseline, required super.child});

  final double baseline;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderGlyphBaseline(baseline);

  @override
  void updateRenderObject(BuildContext context, _RenderGlyphBaseline renderObject) {
    renderObject.baseline = baseline;
  }
}

class _RenderGlyphBaseline extends RenderShiftedBox {
  _RenderGlyphBaseline(this._baseline) : super(null);

  double _baseline;

  set baseline(double value) {
    if (_baseline == value) return;
    _baseline = value;
    markNeedsLayout();
  }

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) => _baseline;

  @override
  double? computeDryBaseline(BoxConstraints constraints, TextBaseline baseline) => _baseline;

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(constraints.loosen(), parentUsesSize: true);
    size = constraints.constrain(child.size);
  }
}

class DashboardBatterySummary extends StatelessWidget {
  const DashboardBatterySummary({
    required this.primarySOC,
    required this.secondarySOC,
    required this.dataIsOld,
    super.key,
  });

  /// In percent, null for an empty slot.
  final int? primarySOC, secondarySOC;
  final bool dataIsOld;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final valueColor = dataIsOld ? colors.onSurfaceVariant : colors.onSurface;
    final accentColor = dataIsOld ? colors.onSurfaceVariant : colors.primary;
    // No reading is not a reading of zero: an absent or unread battery must not
    // turn into a 0 km range claim.
    final bool anySOC = primarySOC != null || secondarySOC != null;
    final int? totalRange = anySOC ? ((primarySOC ?? 0) * 0.45 + (secondarySOC ?? 0) * 0.45).round() : null;

    Widget value(IconData icon, String text) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 17, color: accentColor),
            const SizedBox(width: 4),
            Text(text, style: Theme.of(context).textTheme.labelLarge?.copyWith(color: valueColor)),
          ],
        );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              value(Icons.radar_rounded, totalRange == null ? '—' : '$totalRange km'),
              const SizedBox(width: 16),
              value(
                primarySOC != null ? Icons.battery_5_bar_rounded : Icons.battery_unknown_outlined,
                primarySOC != null ? '$primarySOC%' : '—',
              ),
              if (secondarySOC != null) ...[
                const SizedBox(width: 12),
                value(Icons.battery_5_bar_rounded, '$secondarySOC%'),
              ],
            ],
          ),
          Positioned(
            right: -24,
            child: Icon(Icons.chevron_right, size: 18, color: colors.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class BatteryBars extends StatelessWidget {
  const BatteryBars({
    required this.primarySOC,
    required this.secondarySOC,
    required this.dataIsOld,
    this.compact = false,
    this.alignment = WrapAlignment.center,
    super.key,
  });

  final int? primarySOC;
  final int? secondarySOC;
  final bool? dataIsOld;
  final bool compact;
  final WrapAlignment alignment;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      alignment: alignment,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (primarySOC != null) ...[
          SizedBox(
            width: compact ? 40 : MediaQuery.of(context).size.width / 6,
            child: LinearProgressIndicator(
              backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
              minHeight: compact ? 6 : 8,
              borderRadius: BorderRadius.circular(8),
              value: primarySOC! / 100.0,
              color: (dataIsOld ?? true) // if null or true, data is old
                  ? Theme.of(
                      context,
                    ).colorScheme.onSurface.withValues(alpha: 0.4)
                  : primarySOC! <= 15
                      ? Theme.of(context).colorScheme.error
                      : Theme.of(context).colorScheme.primary,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            "$primarySOC%",
            style: compact ? Theme.of(context).textTheme.bodySmall : null,
          ),
        ],
        if (primarySOC != null && secondarySOC != null && secondarySOC! > 0) SizedBox(width: compact ? 16 : 28),
        if (secondarySOC != null && secondarySOC! > 0) ...[
          SizedBox(
            width: compact ? 40 : MediaQuery.of(context).size.width / 6,
            child: LinearProgressIndicator(
              backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
              minHeight: compact ? 6 : 8,
              borderRadius: BorderRadius.circular(8),
              value: secondarySOC! / 100.0,
              color: (dataIsOld ?? true) // if null or true, data is old
                  ? Theme.of(
                      context,
                    ).colorScheme.onSurface.withValues(alpha: 0.4)
                  : secondarySOC! <= 15
                      ? Theme.of(context).colorScheme.error
                      : Theme.of(context).colorScheme.primary,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            "$secondarySOC%",
            style: compact ? Theme.of(context).textTheme.bodySmall : null,
          ),
        ],
      ],
    );
  }
}

class HandlebarStatusLine extends StatelessWidget {
  const HandlebarStatusLine({super.key, required this.locked});

  final bool? locked;

  @override
  Widget build(BuildContext context) {
    final lockedText = FlutterI18n.translate(context, "lock_state_locked");
    final unlockedText = FlutterI18n.translate(context, "lock_state_unlocked");
    final text = locked == null ? null : (locked! ? lockedText : unlockedText);
    final style = Theme.of(context).textTheme.bodySmall?.copyWith(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        );
    final slot = Stack(
      key: const ValueKey("handlebar-status-slot"),
      alignment: Alignment.center,
      children: [
        ExcludeSemantics(
            child: Opacity(opacity: 0, child: Text(lockedText, style: style, textAlign: TextAlign.center))),
        ExcludeSemantics(
            child: Opacity(opacity: 0, child: Text(unlockedText, style: style, textAlign: TextAlign.center))),
        if (text != null) Text(text, style: style, textAlign: TextAlign.center),
      ],
    );
    if (text == null) return ExcludeSemantics(child: slot);
    return Semantics(label: text, excludeSemantics: true, child: slot);
  }
}

class StatusText extends StatelessWidget {
  const StatusText({super.key});

  @override
  Widget build(BuildContext context) {
    return Selector<
        ScooterService,
        ({
          bool connected,
          bool scanning,
          ScooterState? state,
          ScooterVehicleState? vehicleState,
          ScooterPowerState? powerState,
          bool? handlebarsLocked,
          AlarmStatus? alarm,
        })>(
      selector: (context, service) => (
        state: service.state,
        scanning: service.scanning,
        connected: service.connected,
        vehicleState: service.vehicleState,
        powerState: service.powerState,
        handlebarsLocked: service.vehicle.handlebarsLocked,
        alarm: service.vehicle.alarmStatus,
      ),
      builder: (context, data, _) {
        String stateText;

        if (data.alarm?.isTriggered == true) {
          stateText = data.alarm!.name(context);
        } else if (data.scanning && (data.state == null || data.state == ScooterState.disconnected)) {
          stateText = context.read<ScooterService>().savedScooters.isNotEmpty
              ? FlutterI18n.translate(context, "home_scanning_known")
              : FlutterI18n.translate(context, "home_scanning");
        } else if (data.connected && data.vehicleState != null && data.powerState != null) {
          // Show vehicle state and power state separately (if power state is not running)
          stateText = data.vehicleState!.name(context);
          if (data.powerState != ScooterPowerState.running && data.powerState != ScooterPowerState.unknown) {
            // don't show unknown power states
            stateText += " · ${data.powerState!.name(context)}";
          }
        } else {
          stateText =
              data.state != null ? data.state!.name(context) : FlutterI18n.translate(context, "home_loading_state");
        }

        final alarming = data.alarm?.isTriggered == true;
        final handlebarText = data.connected ? data.handlebarsLocked : null;

        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    stateText,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          color: alarming ? Theme.of(context).colorScheme.error : null,
                          fontWeight: alarming ? FontWeight.bold : null,
                        ),
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            HandlebarStatusLine(locked: handlebarText),
          ],
        );
      },
    );
  }
}

/// Keyless takes over the power button only while unlocking is what the button
/// can do: a disconnected scooter is still keyless-armed, an unlocked one is
/// not waiting for proximity.
bool showsKeylessAction(ScooterState? state) => state == null || !state.isOn;

class ScooterPowerButton extends StatefulWidget {
  const ScooterPowerButton({
    super.key,
    required Future<void> Function()? action,
    Widget? child,
    required IconData icon,
    required String label,
    required String instruction,
    this.holdDuration = const Duration(milliseconds: 800),
    bool? easterEgg,
    bool keylessArmed = false,
    bool keylessPaused = false,
    DateTime? keylessPendingSince,
    String? keylessActiveLabel,
    String? keylessCountingLabel,
    String? keylessPausedLabel,
    VoidCallback? onTap,
  })  : _action = action,
        _icon = icon,
        _label = label,
        _instruction = instruction,
        _easterEgg = easterEgg,
        _keylessArmed = keylessArmed,
        _keylessPaused = keylessPaused,
        _keylessPendingSince = keylessPendingSince,
        _keylessActiveLabel = keylessActiveLabel,
        _keylessCountingLabel = keylessCountingLabel,
        _keylessPausedLabel = keylessPausedLabel,
        _onTap = onTap;

  final Future<void> Function()? _action;
  final Duration holdDuration;
  final String _label;
  final String _instruction;
  final IconData _icon;
  final bool? _easterEgg;

  /// Keyless go is on for this scooter and it is not unlocked yet: the button
  /// shows a spinner in place of the lock icon, a tap suspends it, and the
  /// subline says which state it is in.
  final bool _keylessArmed;
  final bool _keylessPaused;

  /// Non-null once proximity is met and the unlock is counting down.
  final DateTime? _keylessPendingSince;
  final String? _keylessActiveLabel;
  final String? _keylessCountingLabel;
  final String? _keylessPausedLabel;
  final VoidCallback? _onTap;

  @override
  State<ScooterPowerButton> createState() => _ScooterPowerButtonState();
}

class _ScooterPowerButtonState extends State<ScooterPowerButton> with TickerProviderStateMixin {
  bool loading = false;
  final int randomEgg = Random().nextInt(8);
  double scale = 1.0;
  bool _holdActivated = false;
  late final AnimationController _holdProgress;
  late final AnimationController _countdown;

  @override
  void initState() {
    super.initState();
    _holdProgress = AnimationController(vsync: this, duration: widget.holdDuration)
      ..addStatusListener(_onHoldStatusChanged);
    _countdown = AnimationController(vsync: this, duration: actions.keylessApproachCountdown);
    _syncCountdown(null);
  }

  @override
  void didUpdateWidget(covariant ScooterPowerButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.holdDuration != widget.holdDuration) {
      _holdProgress.reset();
      _holdActivated = true;
      _holdProgress.duration = widget.holdDuration;
    }
    _syncCountdown(oldWidget._keylessPendingSince);
  }

  /// The countdown is the service's, not the animation's: only start filling on
  /// the transition, and start part-way through if the button appeared late.
  void _syncCountdown(DateTime? previous) {
    final since = widget._keylessPendingSince;
    if (since == null) {
      if (previous != null) _countdown.stop();
      _countdown.value = 0;
      return;
    }
    if (previous != null) return;
    final remaining = actions.keylessApproachCountdown - DateTime.now().difference(since);
    _countdown.duration = remaining.isNegative ? Duration.zero : remaining;
    _countdown.forward(from: 0);
  }

  void _onHoldStatusChanged(AnimationStatus status) async {
    final action = widget._action;
    if (status != AnimationStatus.completed || _holdActivated || loading || action == null) return;
    _holdActivated = true;
    setState(() => loading = true);
    try {
      await action();
    } catch (error, stack) {
      // Home actions present their own errors; do not silently lose unexpected ones.
      FlutterError.reportError(FlutterErrorDetails(
        exception: error,
        stack: stack,
        library: 'ScooterPowerButton',
        context: ErrorDescription('while performing a power action'),
      ));
    } finally {
      if (mounted) {
        _holdProgress.reset();
        setState(() {
          loading = false;
          scale = 1;
        });
      }
    }
  }

  @override
  void dispose() {
    _holdProgress.dispose();
    _countdown.dispose();
    super.dispose();
  }

  void _restoreScale() {
    _holdProgress.value = 0;
    if (!mounted || scale == 1) return;
    setState(() => scale = 1);
  }

  void _finishPress() {
    if (!_holdActivated && !loading) {
      final onTap = widget._onTap;
      // A tap is the button's quick action; only a hold runs the main one.
      if (onTap != null) {
        onTap();
      } else if (widget._action != null) {
        Fluttertoast.showToast(msg: widget._instruction);
      }
    }
    _restoreScale();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final disabled = widget._action == null;
    final counting = widget._keylessPendingSince != null;
    // Keyless watching shows as a spinner instead of the lock icon; the label
    // stays the button's own, and the subline says what keyless is doing.
    final watching = widget._keylessArmed && !widget._keylessPaused;
    final mainColor = disabled ? colors.onSurface.withValues(alpha: 0.28) : colors.primary;
    final buttonColor = loading
        ? colors.surface
        : widget._easterEgg == true
            ? disabled
                ? colors.surfaceContainerHighest
                : Colors.white
            : disabled
                ? Colors.transparent
                : colors.primary;
    final foregroundColor = disabled
        ? mainColor
        : widget._easterEgg == true && !context.isDarkMode
            ? Colors.black87
            : colors.onPrimary;

    final String? subline = widget._keylessPaused
        ? widget._keylessPausedLabel
        : counting
            ? widget._keylessCountingLabel
            : watching
                ? widget._keylessActiveLabel
                : null;

    return Semantics(
      button: true,
      enabled: !disabled && !loading,
      label: subline == null ? widget._label : '${widget._label} · $subline',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) {
              if (loading) return;
              if (disabled) {
                // The main action is unavailable; a tap action may still work.
                if (widget._onTap != null) setState(() => scale = 0.96);
                return;
              }
              _holdActivated = false;
              _holdProgress.forward(from: 0);
              setState(() => scale = 0.96);
            },
            onTapUp: (_) {
              if (disabled) {
                widget._onTap?.call();
                _restoreScale();
                return;
              }
              _finishPress();
            },
            onTapCancel: _restoreScale,
            child: AnimatedScale(
              scale: scale,
              duration: const Duration(milliseconds: 120),
              curve: Curves.easeOut,
              child: SizedBox(
                width: 136,
                height: 72,
                child: IgnorePointer(
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      elevation: 0,
                      padding: EdgeInsets.zero,
                      backgroundColor: buttonColor,
                      disabledBackgroundColor: buttonColor,
                      side: BorderSide(color: mainColor),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                    ),
                    onPressed: disabled || loading ? null : () {},
                    child: Ink(
                      width: 136,
                      height: 72,
                      decoration: widget._easterEgg == true
                          ? BoxDecoration(
                              image: DecorationImage(
                                image: AssetImage("images/decoration/egg_$randomEgg.webp"),
                                fit: BoxFit.cover,
                                opacity: disabled ? 0.3 : 1,
                              ),
                            )
                          : null,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (!disabled && widget._easterEgg != true)
                            AnimatedBuilder(
                              animation: Listenable.merge([_holdProgress, _countdown]),
                              builder: (context, child) => Align(
                                alignment: Alignment.centerLeft,
                                child: FractionallySizedBox(
                                  widthFactor: max(_holdProgress.value, _countdown.value),
                                  heightFactor: 1,
                                  child: ColoredBox(
                                    color: colors.onPrimary.withValues(alpha: 0.42),
                                  ),
                                ),
                              ),
                            ),
                          Center(
                            child: loading
                                ? SizedBox(
                                    height: 24,
                                    width: 24,
                                    child: CircularProgressIndicator(color: mainColor, strokeWidth: 2),
                                  )
                                : Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (watching)
                                        SizedBox(
                                          width: 24,
                                          height: 24,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            color: foregroundColor,
                                          ),
                                        )
                                      else
                                        Icon(widget._icon, color: foregroundColor, size: 26),
                                      const SizedBox(width: 10),
                                      Flexible(
                                        child: Text(
                                          widget._label,
                                          textAlign: TextAlign.center,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style:
                                              Theme.of(context).textTheme.titleSmall?.copyWith(color: foregroundColor),
                                        ),
                                      ),
                                    ],
                                  ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          // Width-pinned to the button, so a long subline ellipsises instead of
          // widening the column it sits in.
          SizedBox(
            width: 136,
            child: ExcludeSemantics(
              child: Text(
                subline ?? ' ',
                key: const ValueKey('power-label-spacer'),
                maxLines: 1,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelLarge,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
