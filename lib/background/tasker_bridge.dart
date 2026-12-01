import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

const MethodChannel _taskerSettingsChannel = MethodChannel('org.librescoot.mobile.unu/tasker_settings');

Future<void> syncTaskerBackgroundScanSetting(bool enabled) async {
  if (!Platform.isAndroid) return;
  try {
    await _taskerSettingsChannel.invokeMethod<void>('setBackgroundScan', {'enabled': enabled});
  } on MissingPluginException {
    // Tests and background Flutter engines do not own the activity channel.
  }
}

/// Each Tasker request owns one preference entry. A single-key write is atomic,
/// and separate request IDs cannot overwrite notification/widget actions or one
/// another when Flutter isolates publish concurrently.
const String pendingTaskerActionPrefix = "pendingTaskerAction.";

String pendingTaskerActionKey(String requestId) => "$pendingTaskerActionPrefix$requestId";

class PendingTaskerAction {
  const PendingTaskerAction(this.requestId, this.action);

  final String requestId;
  final String action;
}

/// Matches TaskerActionRunner.DEFAULT_TIMEOUT_MS. Tasker has reported a timeout
/// by then, so an older request must never actuate.
const Duration taskerActionTtl = Duration(seconds: 120);

/// Entries are `<epochMillis>:<action>`, so the issue time lands in the same
/// atomic write as the action.
Future<bool> persistTaskerAction(String requestId, String action) async {
  final prefs = await SharedPreferences.getInstance();
  final entry = "${clock.now().millisecondsSinceEpoch}:$action";
  return prefs.setString(pendingTaskerActionKey(requestId), entry);
}

/// The action of an entry issued within [taskerActionTtl]; null when it is
/// expired, future-dated or has no issue time.
String? freshTaskerAction(String? entry) {
  final separator = entry?.indexOf(':') ?? -1;
  final issuedAt = separator < 0 ? null : int.tryParse(entry!.substring(0, separator));
  if (issuedAt == null) return null;
  final age = clock.now().millisecondsSinceEpoch - issuedAt;
  if (age < 0 || age > taskerActionTtl.inMilliseconds) return null;
  return entry!.substring(separator + 1);
}

Future<List<PendingTaskerAction>> pendingTaskerActions(SharedPreferences prefs) async {
  await prefs.reload();
  final actions = <PendingTaskerAction>[];
  for (final key in prefs.getKeys()) {
    if (!key.startsWith(pendingTaskerActionPrefix)) continue;
    final action = freshTaskerAction(prefs.getString(key));
    if (action == null) {
      // Restoring an unissued request keeps its issue time, so removal cannot
      // race a request that is still live.
      await prefs.remove(key);
      continue;
    }
    actions.add(PendingTaskerAction(key.substring(pendingTaskerActionPrefix.length), action));
  }
  actions.sort((a, b) => a.requestId.compareTo(b.requestId));
  return actions;
}

/// Results are stored as `actionResult.<requestId>` -> `<epochMillis>:<result>`.
const String taskerResultPrefix = "actionResult.";

const String taskerResultOk = "ok";
const String taskerResultNotConnected = "not_connected";
const String taskerResultNoScooterSaved = "no_scooter_saved";
const String taskerResultServiceBlocked = "service_blocked";
const String taskerResultUnsupportedAction = "unsupported_action";
const String taskerResultFailedPrefix = "failed:";

/// How long an uncollected result stays before it is swept.
const Duration _resultRetention = Duration(minutes: 10);

/// Describes a thrown failure in the plugin's vocabulary. The transport throws
/// plain strings when the link isn't there, which is worth telling apart from a
/// command that went out and then went wrong.
String taskerResultForError(Object error) {
  final message = error.toString();
  final missingLink = message.contains("Scooter not found") ||
      message.contains("Scooter not connected") ||
      message.contains("Scooter disconnected") ||
      message.contains("Could not send command");
  return missingLink ? taskerResultNotConnected : "$taskerResultFailedPrefix$error";
}

/// Clears the armed slot if it still belongs to [requestId], then answers it.
/// Used when nothing will run the request, so a later service start cannot
/// replay it.
Future<void> dropAndReport(String requestId, String result) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.remove(pendingTaskerActionKey(requestId));
  await publishActionResult(requestId, result);
}

/// Records [result] for the waiting Tasker receiver. Results are stored as
/// `<epochMillis>:<result>` so stale entries age out.
Future<void> publishActionResult(String requestId, String result) async {
  final prefs = await SharedPreferences.getInstance();
  // Other isolates may have added result keys since this one last looked.
  await prefs.reload();
  final now = DateTime.now().millisecondsSinceEpoch;
  final key = "$taskerResultPrefix$requestId";
  await prefs.setString(key, "$now:$result");

  for (final stale in prefs.getKeys().toList()) {
    if (stale == key || !stale.startsWith(taskerResultPrefix)) continue;
    final written = int.tryParse(prefs.getString(stale)?.split(":").first ?? "");
    if (written == null || now - written > _resultRetention.inMilliseconds) {
      await prefs.remove(stale);
    }
  }
}
