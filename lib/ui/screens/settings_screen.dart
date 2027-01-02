import 'dart:async';
import 'dart:io';

import 'package:easy_dynamic_theme/easy_dynamic_theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_i18n/flutter_i18n.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:fluttertoast/fluttertoast.dart';
import 'package:geolocator/geolocator.dart';
import 'package:local_auth/local_auth.dart';
import 'package:logging/logging.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:scooter_core/actions.dart';
import 'package:scooter_core/trip_counter.dart';
import 'package:scooter_flutter/trip_commands.dart';
import 'package:scooter_core/trip_expunge.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:unustasis/service/tasker_settings_mirror.dart';
import 'package:unustasis/domain/alarm_status.dart';
import 'package:unustasis/feature_flags.dart';
import 'package:unustasis/ui/theme/theme_helper.dart';
import 'package:unustasis/domain/scooter_keyless_distance.dart';
import 'package:unustasis/ui/widgets/header.dart';
import 'package:unustasis/ui/widgets/settings_help_row_theme.dart';
import 'package:unustasis/ui/widgets/settings_dropdown_tile.dart';
import 'package:unustasis/ui/presentation/librescoot_firmware_requirements.dart';
import 'package:unustasis/ui/presentation/settings_duration.dart';
import 'package:unustasis/scooter_service.dart';
import 'package:unustasis/service/battery_optimization.dart';
import 'package:unustasis/ui/screens/ls_keycard_screen.dart';
import 'package:unustasis/ui/screens/ls_ota_screen.dart';
import 'package:unustasis/ui/screens/system_information_screen.dart';
import 'package:unustasis/ui/screens/sms_inbox_screen.dart';
import 'package:unustasis/ui/screens/cloud_pairing_screen.dart';
import 'package:unustasis/ui/screens/ls_scheduled_hibernation_screen.dart';
import 'package:unustasis/state/vehicle_status.dart';
import 'package:unustasis/ui/screens/log_screen.dart';
import '../wide_layout.dart';
import 'battery_tracker_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({this.focusOnlineLocationServices = false, super.key});

  final bool focusOnlineLocationServices;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> with WidgetsBindingObserver {
  final log = Logger('SettingsScreen');
  bool backgroundScan = false;
  bool batteryOptimizationOff = false;
  bool biometrics = false;
  bool seasonal = true;
  ScooterKeylessDistance autoUnlockDistance = ScooterKeylessDistance.regular;
  bool osmConsent = false;
  bool _lsDataLoadStarted = false;
  static const _phoneKeyChannel = MethodChannel('org.librescoot.mobile/phone_key');
  bool? _phoneKeyServiceEnabled;
  bool _changingPhoneKeyService = false;
  String? _phoneKeyServiceError;
  int _phoneKeyQueryGeneration = 0;
  bool _isSendingAutoLock = false;
  int? _autoLockDuration;
  bool _timerDurationsLoaded = false;
  bool _isSendingAutoHibernate = false;
  int? _autoHibernateDuration;
  int? _keycardCount;
  bool _keycardCountLoaded = false;
  bool _isSendingApn = false;
  bool _isUpdatingUsbMode = false;
  bool _isSendingTime = false;
  bool _isSendingServiceMode = false;
  bool? _serviceMode;
  bool _serviceModeLoaded = false;
  bool _apnLoaded = false;
  String? _apn;
  bool _isSendingBatteryKeepActive = false;
  bool? _batteryKeepActive;
  bool _batteryKeepActiveLoaded = false;
  bool _isSendingAlarmEnabled = false;
  bool? _alarmEnabled;
  bool _isSendingAlarmDisarm = false;
  bool _isSendingAlarmHonk = false;
  bool? _alarmHonk;
  bool _alarmSettingsLoaded = false;
  final TextEditingController _apnController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final GlobalKey _onlineLocationKey = GlobalKey();
  final SharedPreferencesAsync prefs = SharedPreferencesAsync();

  void getInitialSettings() async {
    ScooterService service = context.read<ScooterService>();
    bool initialBackgroundScan = await prefs.getBool("backgroundScan") ?? false;
    bool initialBiometrics = await prefs.getBool("biometrics") ?? false;
    bool initialOsmConsent = await prefs.getBool("osmConsent") ?? false;
    bool initialSeasonal = await prefs.getBool("seasonal") ?? true;

    setState(() {
      backgroundScan = initialBackgroundScan;
      biometrics = initialBiometrics;
      autoUnlockDistance = ScooterKeylessDistance.fromThreshold(service.autoUnlockThreshold);
      osmConsent = initialOsmConsent;
      seasonal = initialSeasonal;
    });
  }

  @override
  void initState() {
    super.initState();
    getInitialSettings();
    WidgetsBinding.instance.addObserver(this);
    refreshBatteryOptimization();
    _refreshPhoneKeyService();
    if (widget.focusOnlineLocationServices) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients) return;
        _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final target = _onlineLocationKey.currentContext;
          if (target != null) {
            Scrollable.ensureVisible(target, duration: const Duration(milliseconds: 250));
          }
        });
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Granting and revoking both happen in system screens that report nothing back.
    if (state == AppLifecycleState.resumed) {
      refreshBatteryOptimization();
      _refreshPhoneKeyService();
    }
  }

  Future<void> _refreshPhoneKeyService() async {
    if (!phoneKeyFeatureEnabled || _changingPhoneKeyService) return;
    final generation = ++_phoneKeyQueryGeneration;
    try {
      final enabled = await _phoneKeyChannel.invokeMethod<bool>('serviceEnabled');
      if (!mounted || generation != _phoneKeyQueryGeneration) return;
      setState(() {
        _phoneKeyServiceEnabled = enabled;
        _phoneKeyServiceError = null;
      });
    } catch (_) {
      if (!mounted || generation != _phoneKeyQueryGeneration) return;
      setState(() => _phoneKeyServiceError = 'phone_key_error');
    }
  }

  Future<void> _setPhoneKeyService(bool enabled) async {
    _phoneKeyQueryGeneration++;
    setState(() {
      _changingPhoneKeyService = true;
      _phoneKeyServiceError = null;
    });
    try {
      await _phoneKeyChannel.invokeMethod<void>('setServiceEnabled', {'enabled': enabled});
      if (mounted) setState(() => _phoneKeyServiceEnabled = enabled);
    } catch (error) {
      if (mounted) {
        setState(() => _phoneKeyServiceError = error is PlatformException && error.code == 'NFC_UNAVAILABLE'
            ? 'phone_key_nfc_unavailable'
            : 'phone_key_error');
      }
    } finally {
      if (mounted) setState(() => _changingPhoneKeyService = false);
    }
  }

  Future<void> refreshBatteryOptimization() async {
    if (!BatteryOptimization.isSupported) return;
    final ignored = await BatteryOptimization.isIgnored();
    if (!mounted) return;
    setState(() => batteryOptimizationOff = ignored);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _apnController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  bool get _scooterConnected => context.read<ScooterService>().connected;

  // Keep scooter controls discoverable offline without building loading or
  // actionable children. App-local preferences and cached diagnostics stay usable.
  List<Widget> _connectionRequiredItems(List<Widget> items) {
    if (_scooterConnected) return items;
    return items.map((item) {
      Widget? leading;
      Widget? title;
      Widget? subtitle;
      if (item is ListTile) {
        if (!item.enabled) return item;
        leading = item.leading;
        title = item.title;
        subtitle = item.subtitle;
      } else if (item is SettingsDropdownTile<int>) {
        leading = item.leading;
        title = item.title;
        subtitle = item.subtitle;
      } else {
        return item;
      }
      return ListTile(
        enabled: false,
        leading: leading,
        title: title,
        subtitle: subtitle,
        trailing: const Icon(Icons.bluetooth_disabled),
      );
    }).toList();
  }

  Widget _firmwareItem(
    Widget item, {
    required bool supported,
    required String minimumVersion,
    bool showMinimumVersionWhenDisconnected = true,
  }) {
    if (_scooterConnected && supported) return item;
    final Widget? leading;
    final Widget? title;
    final Widget? description;
    if (item is ListTile) {
      leading = item.leading;
      title = item.title;
      description = item.subtitle;
    } else if (item is SettingsDropdownTile<int>) {
      leading = item.leading;
      title = item.title;
      description = item.subtitle;
    } else {
      return item;
    }
    return ListTile(
      enabled: false,
      leading: leading,
      title: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 6,
        runSpacing: 2,
        children: [
          if (title != null) title,
          if (_scooterConnected || showMinimumVersionWhenDisconnected)
            Semantics(
              label: FlutterI18n.translate(context, 'ls_settings_min_version',
                  translationParams: {'version': minimumVersion}),
              child: ExcludeSemantics(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    child: Text(
                      minimumVersion,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(fontSize: 10),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
      subtitle:
          _scooterConnected ? Text(FlutterI18n.translate(context, 'ls_settings_firmware_unavailable')) : description,
      trailing: Icon(_scooterConnected ? Icons.info_outline : Icons.bluetooth_disabled),
    );
  }

  void _ensureLsDataLoaded(bool isLibrescoot) {
    final service = context.read<ScooterService>();
    if (!service.connected) {
      _lsDataLoadStarted = false;
      return;
    }
    if (!isLibrescoot || _lsDataLoadStarted) return;
    _lsDataLoadStarted = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _getKeycardCount();
      _getTimerDurations();
      _getApn();
      _getBatteryKeepActive();
      _getAlarmSettings();
      _getServiceMode();
    });
  }

  Future<void> _getServiceMode() async {
    bool? enabled;
    try {
      enabled = await context.read<ScooterService>().actions.getBoolSetting(lsKeyServiceModeActive);
    } catch (error, stack) {
      log.warning('Could not read service mode', error, stack);
    }
    if (mounted) {
      setState(() {
        _serviceMode = enabled;
        _serviceModeLoaded = true;
      });
    }
  }

  Future<void> _setServiceMode(bool enabled) async {
    setState(() => _isSendingServiceMode = true);
    try {
      await context.read<ScooterService>().actions.setServiceMode(enabled);
      if (!mounted) return;
      setState(() => _serviceMode = enabled);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FlutterI18n.translate(
            context,
            enabled ? 'ls_settings_service_mode_on_success' : 'ls_settings_service_mode_off_success',
          )),
        ),
      );
    } catch (error, stack) {
      log.warning('Could not set service mode', error, stack);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FlutterI18n.translate(
            context,
            'ls_settings_service_mode_error',
          )),
        ),
      );
      unawaited(_getServiceMode());
    } finally {
      if (mounted) setState(() => _isSendingServiceMode = false);
    }
  }

  Future<void> _getKeycardCount() async {
    int? count;
    try {
      count = await context.read<ScooterService>().actions.countKeycards();
    } catch (error, stack) {
      log.warning('Could not read keycard count', error, stack);
    }
    if (mounted) {
      setState(() {
        _keycardCount = count;
        _keycardCountLoaded = true;
      });
    }
  }

  Future<void> _getBatteryKeepActive() async {
    bool? enabled;
    try {
      enabled = await context.read<ScooterService>().getBatteryKeepActive();
    } catch (_) {
      enabled = null;
    }
    if (mounted) {
      setState(() {
        _batteryKeepActive = enabled;
        _batteryKeepActiveLoaded = true;
      });
    }
  }

  Future<void> _setBatteryKeepActive(bool enabled) async {
    setState(() => _isSendingBatteryKeepActive = true);
    try {
      await context.read<ScooterService>().setBatteryKeepActive(enabled);
      if (!mounted) return;
      setState(() => _batteryKeepActive = enabled);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FlutterI18n.translate(context,
              enabled ? "ls_settings_battery_keep_active_on_success" : "ls_settings_battery_keep_active_off_success")),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FlutterI18n.translate(context, "ls_settings_battery_keep_active_error",
              translationParams: {"error": e.toString()})),
        ),
      );
      // The scooter kept its old value, so re-read rather than leaving the
      // switch showing something the scooter never accepted.
      unawaited(_getBatteryKeepActive());
    } finally {
      if (mounted) setState(() => _isSendingBatteryKeepActive = false);
    }
  }

  Future<void> _getAlarmSettings() async {
    if (!mounted) return;
    bool? enabled;
    bool? honk;
    try {
      final service = context.read<ScooterService>();
      enabled = await service.getAlarmEnabled();
      if (enabled != null) honk = await service.getAlarmHonk();
    } catch (e) {
      enabled = null;
      honk = null;
    }
    if (!mounted) return;
    setState(() {
      _alarmEnabled = enabled;
      _alarmHonk = honk;
      _alarmSettingsLoaded = true;
    });
  }

  Future<void> _setAlarmEnabled(bool enabled) async {
    setState(() {
      _isSendingAlarmEnabled = true;
    });
    try {
      await context.read<ScooterService>().setAlarmEnabled(enabled);
      if (!mounted) return;
      setState(() {
        _alarmEnabled = enabled;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FlutterI18n.translate(
              context, enabled ? "ls_settings_alarm_on_success" : "ls_settings_alarm_off_success")),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
              FlutterI18n.translate(context, "ls_settings_alarm_error", translationParams: {"error": e.toString()})),
        ),
      );
      unawaited(_getAlarmSettings());
    } finally {
      if (mounted) {
        setState(() {
          _isSendingAlarmEnabled = false;
        });
      }
    }
  }

  Future<void> _setAlarmHonk(bool enabled) async {
    setState(() {
      _isSendingAlarmHonk = true;
    });
    try {
      await context.read<ScooterService>().setAlarmHonk(enabled);
      if (!mounted) return;
      setState(() {
        _alarmHonk = enabled;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FlutterI18n.translate(
              context, enabled ? "ls_settings_alarm_honk_on_success" : "ls_settings_alarm_honk_off_success")),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FlutterI18n.translate(context, "ls_settings_alarm_honk_error",
              translationParams: {"error": e.toString()})),
        ),
      );
      unawaited(_getAlarmSettings());
    } finally {
      if (mounted) {
        setState(() {
          _isSendingAlarmHonk = false;
        });
      }
    }
  }

  /// Answers "would the scooter notice if someone moved it right now?", plus
  /// the wake timer and last trigger when there are any.
  String _alarmWatchSubtitle(BuildContext context, VehicleStatus vehicle) {
    final sources = vehicle.alarmWakeSources;
    final parts = <String>[];
    if (sources != null) {
      parts.add(FlutterI18n.translate(context,
          sources.motionWouldWake ? "ls_settings_alarm_watch_motion_on" : "ls_settings_alarm_watch_motion_off"));
      if (sources.wakeTimerDuration != null) {
        parts.add(FlutterI18n.translate(context, "ls_settings_alarm_watch_timer",
            translationParams: {"duration": _formatDuration(sources.wakeTimerDuration!)}));
      }
    }
    final trigger = vehicle.alarmLastTrigger;
    if (trigger != null) {
      final source = FlutterI18n.translate(context, "alarm_trigger_${trigger.source}");
      if (trigger.timestamp != null) {
        parts.add(FlutterI18n.translate(context, "ls_settings_alarm_watch_last_trigger",
            translationParams: {"source": source, "when": _formatTimestamp(context, trigger.timestamp!)}));
      } else {
        parts.add(FlutterI18n.translate(context, "ls_settings_alarm_watch_last_trigger_unknown_time",
            translationParams: {"source": source}));
      }
    }
    if (parts.isEmpty) {
      return FlutterI18n.translate(context, "ls_settings_alarm_watch_loading");
    }
    return parts.join(" ");
  }

  String _formatDuration(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes % 60;
    final parts = [
      if (hours > 0) "${hours}h",
      if (minutes > 0) "${minutes}m",
    ];
    return parts.isEmpty ? "${duration.inSeconds}s" : parts.join(" ");
  }

  String _formatTimestamp(BuildContext context, DateTime timestamp) {
    final local = timestamp.toLocal();
    final loc = MaterialLocalizations.of(context);
    final time = loc.formatTimeOfDay(
      TimeOfDay.fromDateTime(local),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    return "${loc.formatMediumDate(local)} $time";
  }

  Future<void> _disarmAlarm() async {
    setState(() => _isSendingAlarmDisarm = true);
    try {
      await context.read<ScooterService>().disarmAlarm();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(FlutterI18n.translate(context, 'alarm_disarm_success'))),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(FlutterI18n.translate(context, 'alarm_stop_failed'))),
      );
    } finally {
      if (mounted) setState(() => _isSendingAlarmDisarm = false);
    }
  }

  List<Widget> alarmItems() {
    // Unknown is not "unsupported": the probe may not have answered yet, and the
    // switches below ride the extended settings channel either way.
    final service = context.watch<ScooterService>();
    // The two switches ride the extended channel; everything else needs the
    // alarm service, which older firmware doesn't have.
    final bool live = service.alarmAvailable;
    final AlarmStatus? status = service.vehicle.alarmStatus;
    return [
      ListTile(
        leading: Icon(Icons.notifications_active_outlined),
        title: Text(FlutterI18n.translate(context, "ls_settings_alarm_title")),
        subtitle: Text(live && status != null
            ? status.name(context)
            : FlutterI18n.translate(context, "ls_settings_alarm_subtitle")),
        trailing: !_alarmSettingsLoaded
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Switch(
                value: _alarmEnabled ?? false,
                onChanged: _alarmEnabled == null || _isSendingAlarmEnabled ? null : _setAlarmEnabled,
              ),
      ),
      ListTile(
        leading: Icon(Icons.campaign_outlined),
        title: Text(FlutterI18n.translate(context, "ls_settings_alarm_honk_title")),
        subtitle: Text(FlutterI18n.translate(context, "ls_settings_alarm_honk_subtitle")),
        trailing: !_alarmSettingsLoaded
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Switch(
                value: _alarmHonk ?? false,
                onChanged: _alarmHonk == null || _isSendingAlarmHonk ? null : _setAlarmHonk,
              ),
      ),
      if (service.identity.supportsTemporaryAlarmDisarm)
        ListTile(
          leading: const Icon(Icons.notifications_off_outlined),
          title: Text(FlutterI18n.translate(context, 'alarm_disarm')),
          subtitle: Text(FlutterI18n.translate(context, 'alarm_disarm_subtitle')),
          trailing: _isSendingAlarmDisarm
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : null,
          onTap: !_isSendingAlarmDisarm &&
                  live &&
                  (status == AlarmStatus.armed || status == AlarmStatus.delayArmed || status?.isTriggered == true)
              ? _disarmAlarm
              : null,
        ),
      ListTile(
        leading: Icon(Icons.visibility_outlined),
        title: Text(FlutterI18n.translate(context, "ls_settings_alarm_watch_title")),
        subtitle: _scooterConnected ? Text(_alarmWatchSubtitle(context, service.vehicle)) : null,
      ),
    ]
        .map((item) => _firmwareItem(
              item,
              supported: service.identity.supportsAlarmControl != false,
              minimumVersion: LibrescootFirmwareRequirements.base,
              showMinimumVersionWhenDisconnected: false,
            ))
        .toList();
  }

  Future<void> _getTimerDurations() async {
    try {
      final service = context.read<ScooterService>();
      final values = await Future.wait([
        service.actions.getSetting(lsKeyAutoStandbySeconds),
        service.actions.getSetting(lsKeyHibernateTimer),
      ]);
      if (!mounted) return;
      setState(() {
        _autoLockDuration = int.tryParse(values[0] ?? "");
        _autoHibernateDuration = int.tryParse(values[1] ?? "");
        _timerDurationsLoaded = true;
      });
    } catch (_) {
      if (mounted) setState(() => _timerDurationsLoaded = true);
    }
  }

  Widget _timerLoadingIndicator() => const SizedBox(
        width: 18,
        height: 18,
        child: CircularProgressIndicator(strokeWidth: 2),
      );

  Future<void> _getApn() async {
    String? apn;
    try {
      apn = await context.read<ScooterService>().getCellularApn();
    } catch (_) {}
    if (mounted) {
      setState(() {
        _apn = apn;
        _apnLoaded = true;
      });
    }
  }

  String _apnSubtitle(BuildContext context) {
    if (!_apnLoaded) return FlutterI18n.translate(context, "ls_settings_apn_loading");
    if (_apn == null) return FlutterI18n.translate(context, "ls_settings_apn_unknown");
    return _apn!.isEmpty ? FlutterI18n.translate(context, "ls_settings_apn_unset") : _apn!;
  }

  String? _apnErrorText(BuildContext context, ApnProblem? problem) {
    switch (problem) {
      case null:
      case ApnProblem.empty:
        return null;
      case ApnProblem.invalidCharacters:
        return FlutterI18n.translate(context, "ls_settings_apn_invalid_chars");
      case ApnProblem.tooLong:
        return FlutterI18n.translate(
          context,
          "ls_settings_apn_invalid_length",
          translationParams: {"max": maxApnLength.toString()},
        );
    }
  }

  Future<void> _editApn() async {
    final controller = _apnController..text = _apn ?? "";
    final picked = await showDialog<({bool clear, String value})>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          final trimmed = controller.text.trim();
          final problem = checkApn(trimmed);
          return AlertDialog(
            title: Text(FlutterI18n.translate(dialogContext, "ls_settings_apn_dialog_title")),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(FlutterI18n.translate(dialogContext, "ls_settings_apn_dialog_body")),
                const SizedBox(height: 16),
                TextField(
                  controller: controller,
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.url,
                  textCapitalization: TextCapitalization.none,
                  maxLength: maxApnLength,
                  decoration: InputDecoration(
                    hintText: FlutterI18n.translate(dialogContext, "ls_settings_apn_hint"),
                    border: const OutlineInputBorder(),
                    errorText: _apnErrorText(dialogContext, problem),
                  ),
                  onChanged: (_) => setDialogState(() {}),
                  onSubmitted: (_) {
                    if (problem == null) Navigator.of(dialogContext).pop((clear: false, value: trimmed));
                  },
                ),
              ],
            ),
            actions: [
              if (_apn != null && _apn!.isNotEmpty)
                TextButton(
                  style: TextButton.styleFrom(foregroundColor: Theme.of(dialogContext).colorScheme.error),
                  onPressed: () => Navigator.of(dialogContext).pop((clear: true, value: "")),
                  child: Text(FlutterI18n.translate(dialogContext, "ls_settings_apn_clear")),
                ),
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text(FlutterI18n.translate(dialogContext, "cancel")),
              ),
              FilledButton(
                onPressed:
                    problem == null ? () => Navigator.of(dialogContext).pop((clear: false, value: trimmed)) : null,
                child: Text(FlutterI18n.translate(dialogContext, "ls_settings_apn_save")),
              ),
            ],
          );
        },
      ),
    );
    if (picked == null || !mounted) return;

    setState(() => _isSendingApn = true);
    try {
      final service = context.read<ScooterService>();
      if (picked.clear) {
        await service.clearCellularApn();
      } else {
        await service.setCellularApn(picked.value);
      }
      if (!mounted) return;
      setState(() => _apn = picked.value);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(FlutterI18n.translate(
          context,
          picked.clear ? "ls_settings_apn_cleared" : "ls_settings_apn_success",
        ))),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(FlutterI18n.translate(
          context,
          "ls_settings_apn_error",
          translationParams: {"error": e.toString()},
        ))),
      );
    } finally {
      if (mounted) setState(() => _isSendingApn = false);
    }
  }

  List<Widget> _librescootAccessSettingsItems() => [
        ListTile(
          leading: const Icon(Icons.vpn_key_outlined),
          title: Text(FlutterI18n.translate(context, "ls_keycard_title")),
          subtitle: !_scooterConnected
              ? null
              : Text(!_keycardCountLoaded
                  ? FlutterI18n.translate(context, "ls_settings_keycards_loading")
                  : _keycardCount != null
                      ? FlutterI18n.translate(context, "ls_settings_keycards_count",
                          translationParams: {"count": _keycardCount.toString()})
                      : FlutterI18n.translate(context, "ls_settings_extended_unavailable")),
          trailing: _keycardCountLoaded && _keycardCount != null ? const Icon(Icons.chevron_right) : null,
          onTap: _keycardCountLoaded && _keycardCount != null
              ? () => Navigator.push(context, MaterialPageRoute(builder: (context) => const LsKeycardScreen()))
              : null,
        ),
      ];

  List<Widget> _librescootPowerSettingsItems({
    required bool supportsScheduledHibernation,
    required bool supportsBatteryKeepActive,
    required bool supportsConfigSettings,
  }) =>
      [
        // Auto-standby and the APN both come from the firmware's `config`
        // group, so one capability covers them.
        _firmwareItem(
          SettingsDropdownTile<int>(
            leading: const Icon(Icons.hourglass_bottom_rounded),
            title: Text(FlutterI18n.translate(context, "ls_settings_auto_lock_title")),
            subtitle: Text(FlutterI18n.translate(context, "ls_settings_auto_lock_subtitle")),
            value: _autoLockDuration,
            unlistedValueLabel: Text(formatSettingsDuration(context, _autoLockDuration ?? 0)),
            hint: _timerDurationsLoaded
                ? Text(FlutterI18n.translate(context, "ls_settings_duration_hint"))
                : _timerLoadingIndicator(),
            items: [
              DropdownMenuItem(value: 0, child: Text(FlutterI18n.translate(context, "ls_settings_duration_never"))),
              DropdownMenuItem(value: 180, child: Text(FlutterI18n.translate(context, "ls_settings_duration_3_min"))),
              DropdownMenuItem(value: 300, child: Text(FlutterI18n.translate(context, "ls_settings_duration_5_min"))),
              DropdownMenuItem(value: 600, child: Text(FlutterI18n.translate(context, "ls_settings_duration_10_min"))),
              DropdownMenuItem(value: 900, child: Text(FlutterI18n.translate(context, "ls_settings_duration_15_min"))),
            ],
            onChanged: !_timerDurationsLoaded || _isSendingAutoLock
                ? null
                : (value) async {
                    if (value == null) return;
                    setState(() => _isSendingAutoLock = true);
                    try {
                      await context.read<ScooterService>().actions.setAutoStandbyTime(
                            Duration(seconds: value),
                          );
                      if (!mounted) return;
                      setState(() => _autoLockDuration = value);
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(FlutterI18n.translate(context, "ls_settings_auto_lock_success"))),
                      );
                    } catch (e) {
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                              content: Text(FlutterI18n.translate(
                            context,
                            "ls_settings_auto_lock_error",
                            translationParams: {"error": e.toString()},
                          ))),
                        );
                      }
                    } finally {
                      if (mounted) setState(() => _isSendingAutoLock = false);
                    }
                  },
          ),
          supported: supportsConfigSettings,
          minimumVersion: LibrescootFirmwareRequirements.base,
        ),
        SettingsDropdownTile<int>(
          leading: const Icon(Icons.bedtime_outlined),
          title: Text(FlutterI18n.translate(context, "ls_settings_auto_hibernate_title")),
          subtitle: Text(FlutterI18n.translate(context, "ls_settings_auto_hibernate_subtitle")),
          value: _autoHibernateDuration,
          unlistedValueLabel: Text(formatSettingsDuration(context, _autoHibernateDuration ?? 0)),
          hint: _timerDurationsLoaded
              ? Text(FlutterI18n.translate(context, "ls_settings_duration_hint"))
              : _timerLoadingIndicator(),
          items: [
            DropdownMenuItem(value: 0, child: Text(FlutterI18n.translate(context, "ls_settings_duration_never"))),
            DropdownMenuItem(value: 3600, child: Text(FlutterI18n.translate(context, "ls_settings_duration_1_hour"))),
            DropdownMenuItem(value: 86400, child: Text(FlutterI18n.translate(context, "ls_settings_duration_1_day"))),
            DropdownMenuItem(value: 259200, child: Text(FlutterI18n.translate(context, "ls_settings_duration_3_days"))),
            DropdownMenuItem(value: 604800, child: Text(FlutterI18n.translate(context, "ls_settings_duration_7_days"))),
            DropdownMenuItem(
                value: 1209600, child: Text(FlutterI18n.translate(context, "ls_settings_duration_14_days"))),
          ],
          onChanged: !_timerDurationsLoaded || _isSendingAutoHibernate
              ? null
              : (value) async {
                  if (value == null) return;
                  setState(() => _isSendingAutoHibernate = true);
                  try {
                    await context.read<ScooterService>().actions.setAutoHibernateTime(
                          Duration(seconds: value),
                        );
                    if (!mounted) return;
                    setState(() => _autoHibernateDuration = value);
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(FlutterI18n.translate(context, "ls_settings_auto_hibernate_success"))),
                    );
                  } catch (e) {
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                            content: Text(FlutterI18n.translate(
                          context,
                          "ls_settings_auto_hibernate_error",
                          translationParams: {"error": e.toString()},
                        ))),
                      );
                    }
                  } finally {
                    if (mounted) setState(() => _isSendingAutoHibernate = false);
                  }
                },
        ),
        _firmwareItem(
          ListTile(
            leading: const SizedBox(
              width: 24,
              height: 24,
              child: Stack(
                children: [
                  Positioned(left: 0, top: 0, child: Icon(Icons.bedtime_outlined, size: 22)),
                  Positioned(right: 0, top: 0, child: Icon(Icons.access_time_filled, size: 12)),
                ],
              ),
            ),
            title: Text(FlutterI18n.translate(context, "ls_scheduled_hibernation_title")),
            subtitle: Text(FlutterI18n.translate(context, "ls_settings_scheduled_hibernation_subtitle")),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (context) => const LsScheduledHibernationScreen()),
            ),
          ),
          supported: supportsScheduledHibernation,
          minimumVersion: LibrescootFirmwareRequirements.scheduledHibernation,
        ),
        _firmwareItem(
          ListTile(
            leading: const Icon(Icons.battery_charging_full_outlined),
            title: Text(FlutterI18n.translate(context, "ls_settings_battery_keep_active_title")),
            subtitle: Text(FlutterI18n.translate(context, "ls_settings_battery_keep_active_subtitle")),
            trailing: !_batteryKeepActiveLoaded
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : Switch(
                    value: _batteryKeepActive ?? false,
                    onChanged: _batteryKeepActive == null || _isSendingBatteryKeepActive ? null : _setBatteryKeepActive,
                  ),
          ),
          supported: supportsBatteryKeepActive,
          minimumVersion: LibrescootFirmwareRequirements.base,
        ),
      ];

  List<Widget> _librescootConnectivitySettingsItems({
    required bool supportsApnConfig,
    required bool demoMode,
  }) =>
      [
        if (!demoMode)
          ListTile(
            leading: const Icon(Icons.cloud_outlined),
            title: Text(FlutterI18n.translate(context, 'connect_pairing_title')),
            subtitle: Text(FlutterI18n.translate(context, 'connect_pairing_subtitle')),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CloudPairingScreen())),
          ),
        ListTile(
          leading: const Icon(Icons.sms_outlined),
          title: Text(FlutterI18n.translate(context, 'sms_title')),
          subtitle: Text(FlutterI18n.translate(context, 'sms_settings_subtitle')),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SmsInboxScreen())),
        ),
        _firmwareItem(
          ListTile(
            leading: const Icon(Icons.cell_tower_outlined),
            title: Text(FlutterI18n.translate(context, "ls_settings_apn_title")),
            subtitle: Text(_scooterConnected
                ? _apnSubtitle(context)
                : FlutterI18n.translate(context, 'ls_settings_apn_dialog_body')),
            trailing: _isSendingApn
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.chevron_right),
            onTap: _isSendingApn ? null : _editApn,
          ),
          supported: supportsApnConfig,
          minimumVersion: LibrescootFirmwareRequirements.base,
        ),
      ];

  Future<void> _syncScooterClock() async {
    setState(() => _isSendingTime = true);
    try {
      final service = context.read<ScooterService>();
      final result = await service.actions.setClock(DateTime.now());
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            FlutterI18n.translate(
              context,
              result == "time:ok" ? "ls_settings_clock_success" : "ls_settings_clock_error",
              translationParams: result == "time:ok" ? null : {"result": result ?? ""},
            ),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _isSendingTime = false);
    }
  }

  List<Widget> _librescootUpdateSettingsItems({
    required UsbMode? usbMode,
    required bool connected,
    required bool otaAvailable,
    required bool? supportsServiceMode,
    required bool? supportsClockSync,
    required bool? supportsUsbMode,
  }) =>
      [
        _firmwareItem(
          ListTile(
            leading: const Icon(Icons.access_time_outlined),
            title: Text(FlutterI18n.translate(context, "ls_settings_clock_title")),
            subtitle: Text(FlutterI18n.translate(context, "ls_settings_clock_subtitle")),
            trailing: _isSendingTime
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.sync_rounded),
            onTap: connected && !_isSendingTime ? _syncScooterClock : null,
          ),
          supported: supportsClockSync == true,
          minimumVersion: LibrescootFirmwareRequirements.base,
        ),
        if (otaAvailable)
          ListTile(
            leading: const Icon(Icons.system_update_alt_outlined),
            title: Text(FlutterI18n.translate(context, "ls_settings_ota_title")),
            subtitle: Text(FlutterI18n.translate(context, "ls_settings_ota_subtitle")),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (context) => const LsOtaScreen())),
          ),
        _firmwareItem(
          ListTile(
            leading: const Icon(Icons.usb_outlined),
            title: Text(FlutterI18n.translate(context, "ls_settings_update_mode_title")),
            subtitle: !connected
                ? Text(FlutterI18n.translate(context, "ls_settings_update_mode_off_subtitle"))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        usbMode == UsbMode.massStorage
                            ? FlutterI18n.translate(context, "ls_settings_update_mode_on_subtitle")
                            : FlutterI18n.translate(context, "ls_settings_update_mode_off_subtitle"),
                      ),
                      const SizedBox(height: 4),
                      TextButton(
                        style: TextButton.styleFrom(
                          alignment: Alignment.centerLeft,
                          minimumSize: Size.zero,
                          padding: EdgeInsets.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: () => launchUrl(Uri.parse("https://librescoot.org/docs/ums.html")),
                        child: Text(FlutterI18n.translate(context, "ls_settings_update_mode_learn_more")),
                      ),
                    ],
                  ),
            trailing: Switch(
              value: usbMode == UsbMode.massStorage,
              onChanged: _isUpdatingUsbMode
                  ? null
                  : (value) async {
                      setState(() => _isUpdatingUsbMode = true);
                      try {
                        final service = context.read<ScooterService>();
                        if (value) {
                          await service.actions.enterUMSMode();
                        } else {
                          await service.actions.enterNormalUsbMode();
                        }
                        if (!mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                              content: Text(FlutterI18n.translate(
                            context,
                            value ? "ls_settings_update_mode_enter_success" : "ls_settings_update_mode_exit_success",
                          ))),
                        );
                      } catch (e) {
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                                content: Text(FlutterI18n.translate(
                              context,
                              "ls_settings_update_mode_error",
                              translationParams: {"error": e.toString()},
                            ))),
                          );
                        }
                      } finally {
                        if (mounted) setState(() => _isUpdatingUsbMode = false);
                      }
                    },
            ),
          ),
          supported: supportsUsbMode == true,
          minimumVersion: LibrescootFirmwareRequirements.base,
        ),
        _firmwareItem(
          ListTile(
            leading: const Icon(Icons.build_circle_outlined),
            title: Text(FlutterI18n.translate(context, 'ls_settings_service_mode_title')),
            subtitle: Text(FlutterI18n.translate(context, 'ls_settings_service_mode_subtitle')),
            trailing: !_serviceModeLoaded
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : Switch(
                    value: _serviceMode ?? false,
                    onChanged: _serviceMode == null || _isSendingServiceMode ? null : _setServiceMode,
                  ),
          ),
          supported: supportsServiceMode == true,
          minimumVersion: LibrescootFirmwareRequirements.serviceMode,
        ),
      ];

  String _keylessSignalLabel(BuildContext context, {required bool connected, String? name, int? rssi}) {
    final named = name?.trim().isNotEmpty == true;
    final state = connected ? (rssi == null ? 'connected_waiting' : 'connected') : 'disconnected';
    final key = 'settings_auto_unlock_signal_$state${named ? '' : '_unnamed'}';
    return FlutterI18n.translate(context, key, translationParams: {
      if (named) 'name': name!.trim(),
      if (rssi != null) 'rssi': '$rssi',
    });
  }

  List<Widget> settingsItems({
    required bool isLibrescoot,
    required bool supportsScheduledHibernation,
    required bool supportsBatteryKeepActive,
    required bool supportsApnConfig,
    required UsbMode? usbMode,
    required bool connected,
    required bool otaAvailable,
    required bool autoUnlock,
    required bool openSeatOnUnlock,
    required bool hazardLocking,
    required bool showTripSettings,
    required bool? supportsServiceMode,
    required bool? supportsClockSync,
    required bool? supportsUsbMode,
    required bool demoMode,
  }) =>
      [
        Header(
          FlutterI18n.translate(context, "settings_section_access_parking"),
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.lock_open),
          title: Text(FlutterI18n.translate(context, "settings_auto_unlock")),
          subtitle: Text(
            FlutterI18n.translate(context, "settings_auto_unlock_description"),
          ),
          value: autoUnlock,
          onChanged: (value) async {
            if (value == true && !context.read<ScooterService>().demoMode) {
              // Check location permission (required for Bluetooth proximity detection)
              bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
              if (!serviceEnabled && mounted) {
                Fluttertoast.showToast(
                  msg: FlutterI18n.translate(context, "location_services_disabled"),
                  toastLength: Toast.LENGTH_LONG,
                );
                return;
              }

              LocationPermission permission = await Geolocator.checkPermission();
              if (permission == LocationPermission.denied) {
                permission = await Geolocator.requestPermission();
                if (permission == LocationPermission.denied && mounted) {
                  Fluttertoast.showToast(
                    msg: FlutterI18n.translate(context, "location_permission_denied"),
                    toastLength: Toast.LENGTH_LONG,
                  );
                  return;
                }
              }

              if (permission == LocationPermission.deniedForever && mounted) {
                Fluttertoast.showToast(
                  msg: FlutterI18n.translate(context, "location_permission_denied_forever"),
                  toastLength: Toast.LENGTH_LONG,
                );
                return;
              }
            }

            if (!mounted) return;

            context.read<ScooterService>().setAutoUnlock(value);
          },
        ),
        if (autoUnlock)
          Selector<ScooterService, ({int? rssi, bool connected, String? name})>(
            selector: (_, service) => (
              rssi: service.rssi,
              connected: service.connected && !service.demoMode,
              name: service.scooterName,
            ),
            builder: (context, signal, _) {
              final min = ScooterKeylessDistance.getMinThresholdDistance().threshold.toDouble();
              final max = ScooterKeylessDistance.getMaxThresholdDistance().threshold.toDouble();
              return ListTile(
                title: Text(
                  "${FlutterI18n.translate(context, "settings_auto_unlock_threshold")}: ${autoUnlockDistance.name(context)}",
                ),
                subtitle: Column(
                  mainAxisAlignment: MainAxisAlignment.start,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        secondaryActiveTrackColor: signal.connected
                            ? SliderTheme.of(context).secondaryActiveTrackColor
                            : Theme.of(context).colorScheme.onSurfaceVariant.withValues(alpha: 0.38),
                      ),
                      child: Slider(
                        value: autoUnlockDistance.threshold.toDouble(),
                        min: min,
                        max: max,
                        secondaryTrackValue: signal.rssi?.toDouble().clamp(min, max),
                        divisions: ScooterKeylessDistance.values.length - 1,
                        label: autoUnlockDistance.getFormattedThreshold(),
                        onChanged: (value) async {
                          final distance = ScooterKeylessDistance.fromThreshold(value.toInt());
                          context.read<ScooterService>().setAutoUnlockThreshold(value.toInt());
                          setState(() => autoUnlockDistance = distance);
                        },
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(left: 20, right: 16, bottom: 4),
                      child: Row(
                        children: [
                          Icon(signal.connected ? Icons.bluetooth_connected : Icons.bluetooth_disabled, size: 16),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              _keylessSignalLabel(context,
                                  connected: signal.connected, name: signal.name, rssi: signal.rssi),
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        SwitchListTile(
          secondary: SvgPicture.asset(
            "assets/icons/librescoot-seatbox-open.svg",
            width: 24,
            height: 24,
            colorFilter: ColorFilter.mode(
              Theme.of(context).colorScheme.primary,
              BlendMode.srcIn,
            ),
          ),
          title: Text(
            FlutterI18n.translate(context, "settings_open_seat_on_unlock"),
          ),
          subtitle: Text(FlutterI18n.translate(context, "settings_open_seat_on_unlock_description")),
          value: openSeatOnUnlock,
          onChanged: (value) => context.read<ScooterService>().setOpenSeatOnUnlock(value),
        ),
        SwitchListTile(
          secondary: const ImageIcon(
            AssetImage("assets/icons/librescoot-blinkers.png"),
            size: 24,
          ),
          title: Text(FlutterI18n.translate(context, "settings_hazard_locking")),
          subtitle: Text(FlutterI18n.translate(context, "settings_hazard_locking_description")),
          value: hazardLocking,
          onChanged: (value) => context.read<ScooterService>().setHazardLocking(value),
        ),
        if (isLibrescoot) ..._connectionRequiredItems(_librescootAccessSettingsItems()),
        if (isLibrescoot) ...[
          Header(FlutterI18n.translate(context, "settings_section_power")),
          ..._connectionRequiredItems(_librescootPowerSettingsItems(
            supportsScheduledHibernation: supportsScheduledHibernation,
            supportsBatteryKeepActive: supportsBatteryKeepActive,
            supportsConfigSettings: supportsApnConfig,
          )),
        ],
        if (isLibrescoot) ...[
          Header(FlutterI18n.translate(context, "ls_settings_section_alarm")),
          ..._connectionRequiredItems(alarmItems()),
        ],
        if (Platform.isAndroid || isLibrescoot) ...[
          Header(FlutterI18n.translate(context, "settings_section_connectivity")),
          if (isLibrescoot)
            ..._connectionRequiredItems(_librescootConnectivitySettingsItems(
              supportsApnConfig: supportsApnConfig,
              demoMode: demoMode,
            )),
        ],
        if (Platform.isAndroid)
          SwitchListTile(
            secondary: const Icon(Icons.find_replace_outlined),
            title: Text(FlutterI18n.translate(context, "settings_background_scan")),
            subtitle: Text(
              FlutterI18n.translate(
                context,
                "settings_background_scan_description",
              ),
            ),
            value: backgroundScan,
            onChanged: (value) async {
              bool? confirmed;
              if (value == true) {
                // Request notification permission first
                final notificationPlugin = FlutterLocalNotificationsPlugin();
                final granted = await notificationPlugin
                    .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
                    ?.requestNotificationsPermission();

                if (granted != true && mounted) {
                  Fluttertoast.showToast(
                    msg: FlutterI18n.translate(context, "notification_permission_denied"),
                    toastLength: Toast.LENGTH_LONG,
                  );
                  return;
                }

                // warn before turning on
                if (mounted) {
                  confirmed = await showBackgroundScanWarning(context);
                }
              } else {
                // no warning for turning off
                confirmed = true;
              }
              if (confirmed == true) {
                await prefs.setBool("backgroundScan", value);
                await mirrorTaskerBackgroundScan(value);
                final backgroundService = FlutterBackgroundService();
                // The service stops itself while scanning is disabled and no
                // scooter is connected. Explicitly restart it before sending
                // the enable event so this toggle also works from that state.
                if (value) await backgroundService.startService();
                backgroundService.invoke("update", {
                  "backgroundScan": value,
                });
                setState(() {
                  backgroundScan = value;
                });
              }
            },
          ),
        if (Platform.isAndroid)
          SwitchListTile(
            secondary: const Icon(Icons.battery_saver_outlined),
            title: Text(FlutterI18n.translate(context, "settings_battery_optimization")),
            subtitle: Text(
              FlutterI18n.translate(context, "settings_battery_optimization_description"),
            ),
            value: batteryOptimizationOff,
            onChanged: (value) async {
              // Android grants the exemption through its own dialog but exposes no
              // way to drop it, so revoking goes through the settings screen.
              if (value) {
                await BatteryOptimization.request();
              } else {
                await BatteryOptimization.openSettings();
              }
              await refreshBatteryOptimization();
            },
          ),
        if (isLibrescoot) ...[
          Header(FlutterI18n.translate(context, "settings_section_updates_service")),
          ..._connectionRequiredItems(_librescootUpdateSettingsItems(
            usbMode: usbMode,
            connected: connected,
            otaAvailable: otaAvailable,
            supportsServiceMode: supportsServiceMode,
            supportsClockSync: supportsClockSync,
            supportsUsbMode: supportsUsbMode,
          )),
          ListTile(
            leading: const Icon(Icons.info_outline),
            title: Text(FlutterI18n.translate(context, 'system_info_title')),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SystemInformationScreen())),
          ),
        ],
        // Ride stats sits last among the scooter sections: it is a diagnostic
        // view, not something riders change often.
        if (showTripSettings) ...[
          Header(FlutterI18n.translate(context, 'trip_title')),
          const RideStatsSettingsSection(),
        ],
        Header(FlutterI18n.translate(context, "stats_settings_section_app")),
        ListTile(
          leading: const Icon(Icons.battery_full),
          title: Text(FlutterI18n.translate(context, 'battery_tracker_title')),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BatteryTrackerScreen())),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.science_outlined),
          title: Text(FlutterI18n.translate(context, 'settings_demo_mode')),
          subtitle: Text(FlutterI18n.translate(
            context,
            connected && !demoMode ? 'settings_demo_mode_disconnect' : 'settings_demo_mode_description',
          )),
          value: demoMode,
          onChanged: connected && !demoMode
              ? null
              : (enabled) {
                  final service = context.read<ScooterService>();
                  if (enabled) {
                    service.addDemoData();
                  } else {
                    service.removeDemoData();
                  }
                },
        ),
        FutureBuilder<List<BiometricType>>(
          future: LocalAuthentication().getAvailableBiometrics(),
          builder: (context, biometricsOptionsSnap) {
            if (biometricsOptionsSnap.hasData && biometricsOptionsSnap.data!.isNotEmpty) {
              return SwitchListTile(
                secondary: const Icon(Icons.fingerprint),
                title: Text(FlutterI18n.translate(context, "settings_biometrics")),
                subtitle: Text(
                  FlutterI18n.translate(context, "settings_biometrics_description"),
                ),
                value: biometrics,
                onChanged: (value) async {
                  final LocalAuthentication auth = LocalAuthentication();
                  try {
                    final bool didAuthenticate = await auth.authenticate(
                      localizedReason: FlutterI18n.translate(
                        context,
                        "biometrics_message",
                      ),
                    );
                    if (didAuthenticate) {
                      await prefs.setBool("biometrics", value);
                      setState(() {
                        biometrics = value;
                      });
                    } else {
                      if (context.mounted) {
                        Fluttertoast.showToast(
                          msg: FlutterI18n.translate(context, "biometrics_failed"),
                        );
                      }
                    }
                  } catch (e, stack) {
                    if (context.mounted) {
                      log.warning("Biometrics error", e, stack);
                      Fluttertoast.showToast(
                        msg: FlutterI18n.translate(context, "biometrics_failed"),
                      );
                    }
                  }
                },
              );
            } else {
              return Container();
            }
          },
        ),
        ListTile(
          leading: const Icon(Icons.wb_sunny_outlined),
          title: Text(FlutterI18n.translate(context, "settings_theme")),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: SegmentedButton<ThemeMode>(
              onSelectionChanged: (newTheme) {
                context.setThemeMode(newTheme.first);
              },
              showSelectedIcon: false,
              selected: {EasyDynamicTheme.of(context).themeMode!},
              style: ButtonStyle(
                iconColor: WidgetStateProperty.resolveWith<Color>((states) {
                  if (states.contains(WidgetState.selected)) {
                    return Theme.of(context).colorScheme.onTertiary;
                  }
                  return Theme.of(context).colorScheme.onSurface;
                }),
                backgroundColor: WidgetStateProperty.resolveWith<Color>((states) {
                  if (states.contains(WidgetState.selected)) {
                    return Theme.of(context).colorScheme.primary;
                  }
                  return Colors.transparent;
                }),
              ),
              segments: [
                ButtonSegment(
                  value: ThemeMode.light,
                  icon: Icon(
                    EasyDynamicTheme.of(context).themeMode! == ThemeMode.light
                        ? Icons.light_mode
                        : Icons.light_mode_outlined,
                  ),
                  tooltip: FlutterI18n.translate(context, "theme_light"),
                ),
                ButtonSegment(
                  value: ThemeMode.dark,
                  icon: Icon(
                    EasyDynamicTheme.of(context).themeMode! == ThemeMode.dark
                        ? Icons.nights_stay
                        : Icons.nights_stay_outlined,
                  ),
                  tooltip: FlutterI18n.translate(context, "theme_dark"),
                ),
                ButtonSegment(
                  value: ThemeMode.system,
                  icon: Icon(
                    EasyDynamicTheme.of(context).themeMode! == ThemeMode.system
                        ? Icons.brightness_auto
                        : Icons.brightness_auto_outlined,
                  ),
                  tooltip: FlutterI18n.translate(context, "theme_system"),
                ),
              ],
            ),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.language_outlined),
          title: Text(FlutterI18n.translate(context, "settings_language")),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: DropdownButtonFormField<Locale>(
              initialValue: FlutterI18n.currentLocale(context)!,
              isExpanded: true,
              decoration: const InputDecoration(
                contentPadding: EdgeInsets.all(16),
                border: OutlineInputBorder(),
              ),
              dropdownColor: Theme.of(context).colorScheme.surfaceContainer,
              items: [
                DropdownMenuItem<Locale>(
                  value: const Locale("en"),
                  child: Text(FlutterI18n.translate(context, "language_en")),
                ),
                DropdownMenuItem<Locale>(
                  value: const Locale("en", "GB"),
                  child: Text(FlutterI18n.translate(context, "language_en_gb")),
                ),
                DropdownMenuItem<Locale>(
                  value: const Locale("de"),
                  child: Text(FlutterI18n.translate(context, "language_de")),
                ),
                DropdownMenuItem<Locale>(
                  value: const Locale("fr"),
                  child: Text(FlutterI18n.translate(context, "language_fr")),
                ),
                DropdownMenuItem<Locale>(
                  value: const Locale("nl"),
                  child: Text(FlutterI18n.translate(context, "language_nl")),
                ),
                DropdownMenuItem<Locale>(
                  value: const Locale("pi"),
                  child: Text(FlutterI18n.translate(context, "language_pi")),
                ),
              ],
              onChanged: (Locale? newLanguage) async {
                await FlutterI18n.refresh(context, newLanguage);
                final tag = newLanguage!.countryCode != null
                    ? '${newLanguage.languageCode}_${newLanguage.countryCode}'
                    : newLanguage.languageCode;
                await prefs.setString("savedLocale", tag);
                setState(() {});
              },
            ),
          ),
        ),
        SwitchListTile(
          key: _onlineLocationKey,
          secondary: const Icon(Icons.pin_drop_outlined),
          title: Text(FlutterI18n.translate(context, "settings_osm_consent")),
          subtitle: Text(
            FlutterI18n.translate(context, "settings_osm_consent_description"),
          ),
          value: osmConsent,
          onChanged: (value) async {
            await prefs.setBool("osmConsent", value);
            setState(() {
              osmConsent = value;
            });
          },
        ),
        ListTile(
          leading: const Icon(Icons.privacy_tip_outlined),
          title: Text(FlutterI18n.translate(context, "settings_privacy_policy")),
          trailing: const Icon(Icons.open_in_new),
          onTap: () {
            final languageCode = FlutterI18n.currentLocale(context)?.languageCode ?? "en";
            final path = languageCode == "de" ? "/privacy/mobile-app/" : "/en/privacy/mobile-app/";
            launchUrl(
              Uri.parse("https://librescoot.org$path"),
              mode: LaunchMode.externalApplication,
            );
          },
        ),
        if (DateTime.now().month == 12 ||
            DateTime.now().month == 4 ||
            DateTime.now().month == 10) // All seasonal months
          SwitchListTile(
            secondary: const Icon(Icons.star),
            title: Text(FlutterI18n.translate(context, "settings_seasonal")),
            subtitle: Text(FlutterI18n.translate(context, "settings_seasonal_description")),
            value: seasonal,
            onChanged: (value) async {
              await prefs.setBool("seasonal", value);
              setState(() {
                seasonal = value;
              });
            },
          ),
        if (kDebugMode)
          ListTile(
            title: Text(FlutterI18n.translate(context, "activity_log_title")),
            onTap: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (context) => const LogScreen(),
                ),
              );
            },
            leading: const Icon(Icons.history_outlined),
            trailing: const Icon(Icons.chevron_right),
          ),
        if (phoneKeyFeatureEnabled)
          SwitchListTile(
            key: const ValueKey('phone-key-service-setting'),
            secondary: const Icon(Icons.nfc),
            title: Text(FlutterI18n.translate(context, 'phone_key_enable')),
            subtitle: Text(FlutterI18n.translate(context, _phoneKeyServiceError ?? 'phone_key_enable_description')),
            value: _phoneKeyServiceEnabled ?? false,
            onChanged: _phoneKeyServiceEnabled == null || _changingPhoneKeyService ? null : _setPhoneKeyService,
          ),
        Container(),
      ];

  @override
  Widget build(BuildContext context) {
    final ls = context.select<
        ScooterService,
        ({
          bool isLibrescoot,
          bool supportsScheduled,
          bool supportsBatteryKeepActive,
          bool supportsApn,
          UsbMode? usbMode,
          bool connected,
          bool otaAvailable,
          bool autoUnlock,
          bool openSeatOnUnlock,
          bool hazardLocking,
          bool showTripSettings,
          bool? supportsServiceMode,
          bool? supportsClockSync,
          bool? supportsUsbMode,
          bool demoMode
        })>(
      (service) => (
        isLibrescoot: service.identity.isLibrescoot == true,
        supportsScheduled: service.identity.supportsScheduledHibernation == true,
        supportsBatteryKeepActive: service.identity.supportsBatteryKeepActive == true,
        supportsApn: service.identity.supportsApnConfig == true,
        usbMode: service.vehicle.usbMode,
        connected: service.connected,
        otaAvailable: service.connected && !service.demoMode && service.otaAvailable,
        autoUnlock: service.autoUnlock,
        openSeatOnUnlock: service.openSeatOnUnlock,
        hazardLocking: service.hazardLocking,
        showTripSettings: service.connected && service.tripCounterSupported == true,
        supportsServiceMode: service.identity.supportsServiceMode,
        supportsClockSync: service.identity.supportsClockSync,
        supportsUsbMode: service.identity.supportsUsbMode,
        demoMode: service.demoMode,
      ),
    );
    _ensureLsDataLoaded(ls.isLibrescoot);
    final items = settingsItems(
      isLibrescoot: ls.isLibrescoot,
      supportsScheduledHibernation: ls.supportsScheduled,
      supportsBatteryKeepActive: ls.supportsBatteryKeepActive,
      supportsApnConfig: ls.supportsApn,
      usbMode: ls.usbMode,
      connected: ls.connected,
      otaAvailable: ls.otaAvailable,
      autoUnlock: ls.autoUnlock,
      openSeatOnUnlock: ls.openSeatOnUnlock,
      hazardLocking: ls.hazardLocking,
      showTripSettings: ls.showTripSettings,
      supportsServiceMode: ls.supportsServiceMode,
      supportsClockSync: ls.supportsClockSync,
      supportsUsbMode: ls.supportsUsbMode,
      demoMode: ls.demoMode,
    );

    return Scaffold(
      appBar: AppBar(
        title: Text(FlutterI18n.translate(context, 'stats_title_settings')),
      ),
      body: SettingsHelpRowTheme(
        child: SafeArea(
          child: ListView.separated(
            controller: _scrollController,
            padding: wideContentPadding(context, base: const EdgeInsets.only(bottom: 24)),
            shrinkWrap: true,
            itemCount: items.length,
            separatorBuilder: (context, index) => items[index] is Header || items[index + 1] is Header
                ? const SizedBox.shrink()
                : Divider(
                    indent: 16,
                    endIndent: 16,
                    height: 24,
                    color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.1),
                  ),
            itemBuilder: (context, index) => items[index],
          ),
        ),
      ),
    );
  }

  Future<bool?> showBackgroundScanWarning(BuildContext context) {
    return showDialog(
      context: context,
      barrierDismissible: true,
      builder: (context) {
        return AlertDialog(
          insetPadding: const EdgeInsets.symmetric(horizontal: 8),
          title: Text(
            FlutterI18n.translate(context, "bgscan_warning_title"),
            textAlign: TextAlign.center,
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                FlutterI18n.translate(context, "bgscan_warning_intro"),
                textAlign: TextAlign.center,
              ),
              Padding(
                padding: const EdgeInsets.only(top: 24),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.battery_alert_outlined, size: 32),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Text(
                        FlutterI18n.translate(context, "bgscan_warning_battery"),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 24),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.power_settings_new_outlined, size: 32),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Text(
                        FlutterI18n.translate(
                          context,
                          "bgscan_warning_accidentalturnon",
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
              },
              child: Text(
                FlutterI18n.translate(context, "forget_alert_cancel"),
              ),
            ),
            TextButton(
              onPressed: () {
                Navigator.of(context).pop(true);
              },
              child: Text(
                FlutterI18n.translate(context, "bgscan_warning_confirm"),
              ),
            ),
          ],
        );
      },
    );
  }
}

class RideStatsSettingsSection extends StatefulWidget {
  const RideStatsSettingsSection({super.key});

  @override
  State<RideStatsSettingsSection> createState() => RideStatsSettingsSectionState();
}

class RideStatsSettingsSectionState extends State<RideStatsSettingsSection> {
  bool _loading = true;
  bool _busy = false;
  // Owned by the state, not the dialog: disposing it when showDialog returns
  // races the route's exit animation, which still rebuilds the field.
  final _retentionValue = TextEditingController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refresh());
  }

  Future<void> _refresh() async {
    final service = context.read<ScooterService>();
    try {
      await service.refreshTripCounter();
      if (service.tripExpungeSupported != false) await service.refreshTripExpunge();
    } catch (error) {
      if (mounted) _showError(error);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// Trip failures are reported the same way the Ride stats screen does, so a
  /// timeout and a dropped connection are not both flattened into one message.
  String _errorText(Object? error) {
    if (error is TimeoutException || error is TripResetException && error.failure == TripResetFailure.timeout) {
      return FlutterI18n.translate(context, 'trip_timeout');
    }
    if (error.toString().toLowerCase().contains('connected')) {
      return FlutterI18n.translate(context, 'trip_disconnected');
    }
    return FlutterI18n.translate(context, 'trip_error');
  }

  void _showError(Object? error) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(_errorText(error))),
    );
  }

  Future<void> _setPolicy(TripResetPolicy policy) async {
    setState(() => _busy = true);
    try {
      await context.read<ScooterService>().setTripCounterResetPolicy(policy);
    } catch (error) {
      if (mounted) _showError(error);
      await _refresh();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _policyLabel(BuildContext context, TripResetPolicy policy) =>
      FlutterI18n.translate(context, 'trip_policy_${policy.wireName}');

  String _retentionLabel(BuildContext context, TripExpunge expunge) {
    final policy = FlutterI18n.translate(context, 'trip_retention_policy_${expunge.policy.name}');
    return expunge.value == null ? policy : '$policy · ${expunge.value}';
  }

  Future<void> _editRetention(TripExpunge current) async {
    var policy = current.policy;
    var value = current.value ?? '';
    String? validationKey;
    _retentionValue.text = value;
    final result = await showDialog<TripExpunge>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: Text(FlutterI18n.translate(dialogContext, 'trip_retention_title')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<TripExpungePolicy>(
                initialValue: policy,
                decoration: InputDecoration(
                  labelText: FlutterI18n.translate(dialogContext, 'trip_retention_policy'),
                ),
                items: TripExpungePolicy.values
                    .map(
                      (item) => DropdownMenuItem(
                        value: item,
                        child: Text(FlutterI18n.translate(
                          dialogContext,
                          'trip_retention_policy_${item.name}',
                        )),
                      ),
                    )
                    .toList(),
                onChanged: (next) {
                  if (next == null) return;
                  setDialogState(() {
                    policy = next;
                    validationKey = null;
                    if (next == TripExpungePolicy.age && value.isEmpty) {
                      value = '365d';
                      _retentionValue.text = value;
                    } else if (next != TripExpungePolicy.never && value.isEmpty) {
                      value = '0';
                      _retentionValue.text = value;
                    }
                  });
                },
              ),
              if (policy != TripExpungePolicy.never) ...[
                const SizedBox(height: 16),
                TextField(
                  controller: _retentionValue,
                  keyboardType: policy == TripExpungePolicy.age ? TextInputType.text : TextInputType.number,
                  onChanged: (next) {
                    value = next;
                    if (validationKey != null) setDialogState(() => validationKey = null);
                  },
                  decoration: InputDecoration(
                    labelText: FlutterI18n.translate(
                      dialogContext,
                      policy == TripExpungePolicy.age
                          ? 'trip_retention_value_age'
                          : policy == TripExpungePolicy.count
                              ? 'trip_retention_value_count'
                              : 'trip_retention_value_size',
                    ),
                    errorText: validationKey == null ? null : FlutterI18n.translate(dialogContext, validationKey!),
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(FlutterI18n.translate(dialogContext, 'trip_cancel')),
            ),
            FilledButton(
              onPressed: () {
                try {
                  Navigator.pop(
                    dialogContext,
                    TripExpunge(policy, policy == TripExpungePolicy.never ? null : _retentionValue.text),
                  );
                } on FormatException {
                  setDialogState(() {
                    validationKey = policy == TripExpungePolicy.age
                        ? 'trip_retention_invalid_age'
                        : 'trip_retention_invalid_number';
                  });
                }
              },
              child: Text(FlutterI18n.translate(dialogContext, 'stats_rename_save')),
            ),
          ],
        ),
      ),
    );
    if (result == null || !mounted) return;
    setState(() => _busy = true);
    try {
      await context.read<ScooterService>().setTripExpunge(result);
    } catch (error) {
      if (mounted) _showError(error);
      await _refresh();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _retentionValue.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final service = context.watch<ScooterService>();
    final snapshot = service.tripCounter;
    final expunge = service.tripExpunge;
    final disabled = _loading || _busy || service.tripCounterLoading;
    final divider = Divider(
      indent: 16,
      endIndent: 16,
      height: 24,
      color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.1),
    );

    if (snapshot == null) {
      return ListTile(
        leading: const Icon(Icons.route_outlined),
        title: Text(FlutterI18n.translate(context, 'ride.current_trip')),
        subtitle: Text(FlutterI18n.translate(context, 'trip_loading')),
        trailing: const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }

    return Column(
      children: [
        SettingsDropdownTile<TripResetPolicy>(
          leading: const Icon(Icons.event_repeat_outlined),
          title: Text(FlutterI18n.translate(context, 'ride.current_trip')),
          subtitle: Text(FlutterI18n.translate(context, 'trip_reset_policy')),
          value: snapshot.resetPolicy,
          hint: const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
          items: TripResetPolicy.values
              .map((policy) => DropdownMenuItem(value: policy, child: Text(_policyLabel(context, policy))))
              .toList(),
          onChanged: disabled
              ? null
              : (policy) {
                  if (policy != null) _setPolicy(policy);
                },
        ),
        if (service.tripExpungeSupported == true) ...[
          divider,
          ListTile(
            leading: const Icon(Icons.auto_delete_outlined),
            title: Text(FlutterI18n.translate(context, 'trip_retention_title')),
            subtitle: expunge == null
                ? Text(FlutterI18n.translate(context, 'trip_loading'))
                : Text(_retentionLabel(context, expunge)),
            trailing: expunge == null
                ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.chevron_right),
            onTap: disabled || expunge == null ? null : () => _editRetention(expunge),
          ),
        ],
      ],
    );
  }
}
